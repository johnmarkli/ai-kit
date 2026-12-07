#!/usr/bin/env bash
# close-workspace — check a herdr worktree workspace (or Rex session) for outstanding
# work; if none, remove the worktree and local branch (kept while the PR is open), then
# close the workspace / end the Rex session. Temp dirs are listed, not deleted.
#
# Usage:
#   close-workspace.sh [--workspace <id>] [--worktree <path>] [--gh-repo <owner/name>] [--execute]
#
# herdr knows each workspace's worktree. Rex doesn't, so start-task-agent records it
# per session; under Rex this refuses sessions without that record, and a --worktree
# that disagrees with it. A task started as a tab in a shared Rex session is recorded
# by its window id: pass that (window:…) as --workspace, and only the tab is closed.
# Without --workspace, Rex uses the current tab if it has a record, else the session.
# Without --execute it only checks and prints the plan (always safe).
# Prints JSON: workspace, worktree, branch, pr, blockers[], actions[], status.
# Exit codes: 0 ok (checked or closed), 3 blocked (nothing changed), 1 error.
set -euo pipefail

die() { echo "close-workspace: $*" >&2; exit 1; }

# Ignored paths that are safe to delete with the worktree. Anything else ignored
# (scratch notes, ...) blocks, and .env files always block.
# Tool-owned dirs/files: disposable wherever they appear.
export CW_TOOL_RE='(^|/)(__pycache__|\.pytest_cache|\.ruff_cache|\.mypy_cache|\.venv|venv|node_modules|\.cache|[^/]+\.egg-info|\.testmondata[^/]*|\.coverage[^/]*|\.DS_Store|[^/]+\.pyc)(/|$)'
# Build output: only at these exact repo paths (a generic `build/` could hold notes).
export CW_BUILD_RE='^(portal/amplify/backend/api/portal/build|lambdas/[^/]+/dist|portal/public/wasm|pydantic_schemas|cdk/cdk\.out|\.playwright-mcp|portal/src/aws-exports\.js|portal/src/amplifyconfiguration\.json)(/|$)'
export CW_ENV_RE='(^|/)\.env([.][^/]*)?$'
# Prints the paths from stdin that must not be deleted.
keepers() {
  awk '{ p = $0 } p == "" { next }
    p ~ ENVIRON["CW_ENV_RE"] || !(p ~ ENVIRON["CW_TOOL_RE"] || p ~ ENVIRON["CW_BUILD_RE"])'
}

WS="" WT_ARG="" GH_REPO="" EXECUTE=0 KIND="" CLOSE_ACTION=""
while [ $# -gt 0 ]; do
  case "$1" in
    --workspace) WS="$2"; shift 2 ;;
    --worktree) WT_ARG="$2"; shift 2 ;;
    --gh-repo) GH_REPO="$2"; shift 2 ;;
    --execute) EXECUTE=1; shift ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MUX="$SCRIPT_DIR/../../_shared/agent-mux.sh"
BACKEND="$(bash "$MUX" backend)" || die "not running inside herdr or Rex"
for c in git gh jq; do command -v "$c" >/dev/null || die "$c not on PATH"; done
if [ -z "$WS" ] && [ "$BACKEND" = rex ]; then
  tab="$(bash "$MUX" tab 2>/dev/null || true)"
  if [ -n "$tab" ] && bash "$MUX" session-record "$tab" >/dev/null 2>&1; then WS="$tab"; fi
fi
[ -n "$WS" ] || WS="$(bash "$MUX" workspace)" || die "no workspace: pass --workspace"
[ -n "$WS" ] || die "no workspace: pass --workspace"
SELF="$(bash "$MUX" self 2>/dev/null || true)"

BLOCKERS=()
block() { BLOCKERS+=("$1"); }
to_json() { if [ $# -eq 0 ]; then echo '[]'; else printf '%s\n' "$@" | jq -R . | jq -sc .; fi; }
report() {
  jq -n --arg status "$1" --arg ws "$WS" --arg label "$LABEL" --arg wt "$WT" \
    --arg branch "$BRANCH" --arg head "$HEAD_SHA" --argjson pr "$PR_JSON" \
    --argjson blockers "$(to_json ${BLOCKERS[@]+"${BLOCKERS[@]}"})" \
    --argjson actions "$(to_json "${ACTIONS[@]}")" \
    --argjson notes "$(to_json ${NOTES[@]+"${NOTES[@]}"})" \
    '{status:$status, workspace_id:$ws, label:$label, worktree:$wt, branch:$branch,
      head:$head, pr:$pr, blockers:$blockers, actions:$actions, notes:$notes}'
}

# Other panes in the workspace that make closing unsafe.
check_panes() {
  panes="$(bash "$MUX" panes "$WS")" || die "listing panes failed"
  if [ "$BACKEND" = rex ]; then
    # Rex can't see what a non-pi pane runs (dev server, other agent, plain shell) or tell
    # an unreadable screen from a safe one, so only pi with an empty editor is safe.
    busy="$(jq -r --arg self "$SELF" '.[]
      | select(.pane_id != $self and .state != "idle")
      | "\(.pane_id) (\(.state // "unknown"): only an idle pi is safe to end; close it by hand)"' <<<"$panes")"
  else
    busy="$(jq -r --arg self "$SELF" '.[]
      | select(.pane_id != $self and (.agent_status == "working" or .agent_status == "blocked"))
      | "\(.pane_id) (\(.agent // "agent"): \(.agent_status))"' <<<"$panes")"
  fi
  while IFS= read -r p; do [ -z "$p" ] || block "agent busy in pane $p"; done <<<"$busy"
  # Ending a whole session would also close task tabs other agents started in it.
  if [ "$BACKEND" = rex ] && [ "$KIND" = session ]; then
    tabs="$(bash "$MUX" tab-records "$WS")" || die "listing task tabs failed"
    while IFS= read -r t; do [ -z "$t" ] || block "task tab $t lives in this session; close it first"; done \
      < <(jq -r '.[] | "\(.window_id) (\(.branch))"' <<<"$tabs")
  fi
}

# Rex: end the session (or close the tab) and drop its record. Our own session/tab ends
# this process, so report first and keep the record (marked closing) until then; for
# another one, end it first so a failure leaves a record that a re-run can finish.
end_rex_session() {
  if [ "$WS" = "$MY_WS" ]; then
    # Not "closed" yet: if ending fails, this process survives and exits non-zero.
    report closing
    bash "$MUX" close-workspace "$WS" \
      || die "couldn't end Rex $KIND $WS; its record is kept, re-run to finish closing"
  else
    bash "$MUX" close-workspace "$WS" \
      || die "couldn't end Rex $KIND $WS; worktree already removed, record kept: re-run to finish closing"
    bash "$MUX" unregister-session "$WS"
    report closed
  fi
}

# --- resolve workspace -> worktree -> branch ---
if [ "$BACKEND" = herdr ]; then
  ws_json="$(herdr workspace get "$WS")" || die "herdr workspace get $WS failed"
  LABEL="$(jq -r '.result.workspace.label // ""' <<<"$ws_json")"
  WT="$(jq -r '.result.workspace.worktree.checkout_path // empty' <<<"$ws_json")"
  LINKED="$(jq -r '.result.workspace.worktree.is_linked_worktree // false' <<<"$ws_json")"
  REPO_ROOT="$(jq -r '.result.workspace.worktree.repo_root // empty' <<<"$ws_json")"
else
  case "$WS" in
    window:*)
      KIND=tab CLOSE_ACTION="rex window close $WS"
      # Rex resolves a bare window id only within the caller's session.
      tab_session="$(bash "$MUX" tab-session "$WS")" || die "no Rex tab $WS in any session"
      ws_json="$(rex window inspect -s "$tab_session" "$WS" --json)" || die "rex window inspect $WS failed"
      MY_WS="$(bash "$MUX" tab 2>/dev/null || true)" ;;
    *)
      KIND=session
      ws_json="$(rex session inspect "$WS" --json)" || die "rex session inspect $WS failed"
      WS="$(jq -r '.session_id' <<<"$ws_json")"
      CLOSE_ACTION="rex kill $WS"
      MY_WS="$(bash "$MUX" workspace 2>/dev/null || true)" ;;
  esac
  LABEL="$(jq -r '.label // ""' <<<"$ws_json")"
  # The session/tab -> worktree pair must come from start-task-agent's record, never
  # from whatever directory the caller happens to be in.
  REC="$(bash "$MUX" session-record "$WS" 2>/dev/null)" \
    || die "Rex $KIND $WS has no recorded worktree (not created by start-task-agent; a task tab is closed by its window:… id); close it by hand"
  WT="$(jq -r '.worktree // ""' <<<"$REC")"
  REC_BRANCH="$(jq -r '.branch // ""' <<<"$REC")"
  [ -n "$WT" ] && [ -n "$REC_BRANCH" ] || die "incomplete record for $WS; close it by hand"
  # An explicit --worktree must name the recorded checkout, also when resuming a close
  # whose worktree is already gone (then resolve its parent, which still exists).
  if [ -n "$WT_ARG" ]; then
    if [ -e "$WT_ARG" ]; then
      given="$(cd "$WT_ARG" 2>/dev/null && pwd -P)"
    else
      given="${WT_ARG%/}"
      given="$(cd "$(dirname "$given")" 2>/dev/null && pwd -P)/$(basename "$given")" || given="${WT_ARG%/}"
    fi
    [ "$given" = "$WT" ] \
      || die "--worktree $WT_ARG doesn't match session $WS's recorded worktree $WT; nothing changed"
  fi
  # An earlier --execute removed the worktree but couldn't end the session: finish it.
  if [ "$(jq -r '.closing // false' <<<"$REC")" = true ] && [ ! -e "$WT" ]; then
    BRANCH="$REC_BRANCH" HEAD_SHA="" PR_JSON=null
    ACTIONS=("$CLOSE_ACTION") NOTES=("worktree $WT was already removed by an earlier close")
    check_panes
    if [ "${#BLOCKERS[@]}" -gt 0 ]; then report blocked; exit 3; fi
    if [ "$EXECUTE" = 0 ]; then report ready; exit 0; fi
    end_rex_session
    exit 0
  fi
  [ -d "$WT" ] || die "recorded worktree missing: $WT"
  [ "$(git -C "$WT" rev-parse --show-toplevel 2>/dev/null)" = "$WT" ] \
    || die "recorded worktree isn't a git checkout root: $WT"
  common="$(git -C "$WT" rev-parse --path-format=absolute --git-common-dir)"
  gitdir="$(git -C "$WT" rev-parse --path-format=absolute --git-dir)"
  LINKED=false; [ "$common" = "$gitdir" ] || LINKED=true
  REPO_ROOT="$(dirname "$common")"
fi
[ -n "$WT" ] || die "workspace $WS has no worktree"
[ "$LINKED" = true ] || die "workspace $WS is the main checkout ($WT); refusing"
[ -d "$WT" ] || die "worktree path missing: $WT"
[ -n "$REPO_ROOT" ] && [ "$REPO_ROOT" != "$WT" ] || die "bad repo root for $WT"

BRANCH="$(git -C "$WT" symbolic-ref --short -q HEAD || true)"
case "$BRANCH" in main|master) die "worktree is on $BRANCH; refusing" ;; esac
# A checkout recreated at the recorded path for other work isn't this session's.
if [ "$BACKEND" = rex ] && [ "$BRANCH" != "$REC_BRANCH" ]; then
  die "worktree $WT is on ${BRANCH:-a detached HEAD}, but $KIND $WS was recorded for $REC_BRANCH; nothing changed"
fi
HEAD_SHA="$(git -C "$WT" rev-parse HEAD)"

# --- local state ---
dirty="$(git -C "$WT" status --porcelain)"
if [ -n "$dirty" ]; then
  block "uncommitted/untracked changes: $(printf '%s\n' "$dirty" | head -5 | tr '\n' ';')"
fi

# git worktree remove deletes ignored files without --force, so vet them.
# --directory collapses fully-ignored dirs; expand non-disposable ones (e.g. a leftover
# dir holding only __pycache__) so only their real contents are judged.
# Prints keepers; returns non-zero if git can't list them (callers fail closed).
ignored_keepers() {
  local top p sub envs
  # .env files hide inside collapsed dirs (e.g. .venv/), so find them separately.
  envs="$(git -C "$WT" ls-files --others --ignored --exclude-standard -z \
    -- ':(glob)**/.env' ':(glob)**/.env.*' | tr '\0' '\n')" || return 1
  [ -z "$envs" ] || printf '%s\n' "$envs"
  top="$(git -C "$WT" ls-files --others --ignored --exclude-standard --directory -z | tr '\0' '\n')" || return 1
  while IFS= read -r p; do
    case "$p" in
      */) sub="$(git -C "$WT" ls-files --others --ignored --exclude-standard -z -- "$p" | tr '\0' '\n')" || return 1
          printf '%s\n' "$sub" | keepers ;;
      *) printf '%s\n' "$p" ;;
    esac
  done < <(printf '%s\n' "$top" | keepers)
}
check_ignored() {
  local kept
  kept="$(ignored_keepers | sort -u)" || { echo "couldn't list ignored files"; return; }
  [ -z "$kept" ] || echo "ignored files that aren't build output: $(printf '%s\n' "$kept" | head -5 | tr '\n' ';')"
}
ignored_problem="$(check_ignored)"
[ -z "$ignored_problem" ] || block "$ignored_problem"

if [ -n "$BRANCH" ]; then
  stashes="$(git -C "$WT" stash list --format=%gs | grep -cF -e "WIP on ${BRANCH}:" -e "On ${BRANCH}:" || true)"
  [ "$stashes" = 0 ] || block "$stashes stash entr(y/ies) for $BRANCH"
fi

on_main() {  # HEAD contained in a remote main/master
  git -C "$WT" for-each-ref --contains HEAD --format='%(refname)' refs/remotes \
    | grep -qE '^refs/remotes/[^/]+/(main|master)$'
}

# --- PR state ---
PR_JSON=null PR_STATE=""
if [ -n "$BRANCH" ]; then
  repo_args=()
  [ -z "$GH_REPO" ] || repo_args=(--repo "$GH_REPO")
  prs="$(cd "$WT" && gh pr list ${repo_args[@]+"${repo_args[@]}"} --head "$BRANCH" --state all \
    --json number,state,url,headRefOid,mergedAt --limit 20)" || die "gh pr list failed"
  # Prefer an open PR, else the newest.
  PR_JSON="$(jq -c '(map(select(.state == "OPEN")) + .)[0] // null' <<<"$prs")"
fi

if [ "$PR_JSON" = null ]; then
  if [ -z "$BRANCH" ]; then
    n="$(git -C "$WT" rev-list --count HEAD --not --remotes)"
    [ "$n" = 0 ] || block "detached HEAD has $n commit(s) not on any remote"
  elif ! on_main; then
    block "no PR for $BRANCH and its commits aren't on main"
  fi
else
  pr_num="$(jq -r .number <<<"$PR_JSON")"
  PR_STATE="$(jq -r .state <<<"$PR_JSON")"
  pr_head="$(jq -r .headRefOid <<<"$PR_JSON")"
  if git -C "$WT" cat-file -e "${pr_head}^{commit}" 2>/dev/null; then
    n="$(git -C "$WT" rev-list --count HEAD "^$pr_head")"
    [ "$n" = 0 ] || block "$n local commit(s) not in PR #$pr_num"
  else
    block "PR #$pr_num head $pr_head isn't available locally; fetch and re-check"
  fi

  if [ "$PR_STATE" = OPEN ]; then
    # gh pr checks exits non-zero for failing/pending checks; parse output instead.
    checks="$(cd "$WT" && gh pr checks "$pr_num" ${repo_args[@]+"${repo_args[@]}"} --json bucket 2>/dev/null || true)"
    if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$checks"; then
      block "PR #$pr_num: couldn't read CI checks"
    else
      failing="$(jq '[.[] | select(.bucket == "fail" or .bucket == "cancel")] | length' <<<"$checks")"
      pending="$(jq '[.[] | select(.bucket == "pending")] | length' <<<"$checks")"
      [ "$(jq length <<<"$checks")" != 0 ] || block "PR #$pr_num: no CI checks reported"
      [ "$failing" = 0 ] || block "PR #$pr_num: $failing failing CI check(s)"
      [ "$pending" = 0 ] || block "PR #$pr_num: $pending CI check(s) still running"
    fi

    owner_repo="$(jq -r '.url | capture("github.com/(?<o>[^/]+)/(?<r>[^/]+)/pull") | "\(.o) \(.r)"' <<<"$PR_JSON")"
    read -r owner name <<<"$owner_repo"
    # Prints "<unresolved count> <hasNextPage>"; more than one page fails closed.
    threads="$(gh api graphql -F owner="$owner" -F name="$name" -F number="$pr_num" -f query='
      query($owner: String!, $name: String!, $number: Int!) {
        repository(owner: $owner, name: $name) { pullRequest(number: $number) {
          reviewThreads(first: 100) { pageInfo { hasNextPage } nodes { isResolved } } } } }' \
      --jq '.data.repository.pullRequest.reviewThreads
        | "\([.nodes[] | select(.isResolved | not)] | length) \(.pageInfo.hasNextPage)"' \
      2>/dev/null || echo error)"
    case "$threads" in
      "0 false") ;;
      *" true") block "PR #$pr_num: over 100 review threads; check them by hand" ;;
      [0-9]*" false") block "PR #$pr_num: ${threads% *} unresolved review thread(s)" ;;
      *) block "PR #$pr_num: couldn't read review threads" ;;
    esac
  fi
fi

# --- other agents in the workspace ---
check_panes

# --- planned actions ---
# Temp dirs (/tmp/<branch>, /tmp/<branch-with-dashes>) can be shared across repos and
# branches, so they're never deleted automatically; list them for the user.
NOTES=()
if [ -n "$BRANCH" ]; then
  for d in "/tmp/$BRANCH" "/tmp/${BRANCH//\//-}"; do
    [ -d "$d" ] || continue
    case " ${NOTES[*]-} " in *" $d:"*) continue ;; esac
    NOTES+=("temp dir $d: not deleted; remove by hand if no longer needed")
  done
fi
# Open PR: keep the local branch so the work is easy to resume.
DELETE_BRANCH=0
if [ -n "$BRANCH" ] && [ "$PR_STATE" != OPEN ]; then DELETE_BRANCH=1; fi
[ -z "$BRANCH" ] || [ "$DELETE_BRANCH" = 1 ] || NOTES+=("kept branch $BRANCH: PR still open")

ACTIONS=("git -C $REPO_ROOT worktree remove $WT")
[ "$DELETE_BRANCH" = 0 ] || ACTIONS+=("git -C $REPO_ROOT update-ref -d refs/heads/$BRANCH $HEAD_SHA")
ACTIONS+=("git -C $REPO_ROOT fetch --all --prune --quiet")
if [ "$BACKEND" = herdr ]; then ACTIONS+=("herdr workspace close $WS"); else ACTIONS+=("$CLOSE_ACTION"); fi


if [ "${#BLOCKERS[@]}" -gt 0 ]; then report blocked; exit 3; fi
if [ "$EXECUTE" = 0 ]; then report ready; exit 0; fi

# --- execute (no --force anywhere; checks above already proved nothing is lost) ---
# Revalidate: the network/pane checks took time, and a shell may have committed since.
[ "$(git -C "$WT" rev-parse HEAD)" = "$HEAD_SHA" ] \
  || die "HEAD moved since the check ($HEAD_SHA); nothing changed, re-run"
[ -z "$(git -C "$WT" status --porcelain)" ] \
  || die "worktree changed since the check; nothing changed, re-run"
[ -z "$(check_ignored)" ] \
  || die "ignored files changed since the check; nothing changed, re-run"
[ "$BACKEND" != rex ] || [ "$(git -C "$WT" symbolic-ref --short -q HEAD || true)" = "$REC_BRANCH" ] \
  || die "branch changed since the check; nothing changed, re-run"
# Rex: mark the record first, so an interrupted close can be finished by a re-run.
[ "$BACKEND" != rex ] || bash "$MUX" register-session "$WS" --closing
cd "$REPO_ROOT"
git -C "$REPO_ROOT" worktree remove "$WT"
if [ "$DELETE_BRANCH" = 1 ]; then
  if ! wl="$(git -C "$REPO_ROOT" worktree list --porcelain)"; then
    NOTES+=("kept branch $BRANCH: couldn't list worktrees")
  elif grep -qxF "branch refs/heads/$BRANCH" <<<"$wl"; then
    NOTES+=("kept branch $BRANCH: checked out in another worktree")
  # update-ref with the old value deletes only if the branch still points at the checked SHA.
  elif ! git -C "$REPO_ROOT" update-ref -d "refs/heads/$BRANCH" "$HEAD_SHA"; then
    NOTES+=("kept branch $BRANCH: it moved after the check")
  fi
fi
git -C "$REPO_ROOT" fetch --all --prune --quiet || echo "close-workspace: fetch --prune failed (ignored)" >&2
if [ "$BACKEND" = rex ]; then end_rex_session; exit 0; fi
# Report before closing: if this is our own workspace, closing ends this process.
report closed
bash "$MUX" close-workspace "$WS"
