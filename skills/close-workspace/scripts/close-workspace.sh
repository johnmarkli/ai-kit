#!/usr/bin/env bash
# close-workspace — check a herdr worktree workspace for outstanding work; if none,
# remove the worktree, local branch and /tmp/<branch> dir, then close the workspace.
#
# Usage:
#   close-workspace.sh [--workspace <id>] [--gh-repo <owner/name>] [--execute]
#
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

WS="${HERDR_WORKSPACE_ID:-}" GH_REPO="" EXECUTE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --workspace) WS="$2"; shift 2 ;;
    --gh-repo) GH_REPO="$2"; shift 2 ;;
    --execute) EXECUTE=1; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

for c in herdr git gh jq; do command -v "$c" >/dev/null || die "$c not on PATH"; done
[ -n "$WS" ] || die "no workspace: pass --workspace or run inside herdr"

BLOCKERS=()
block() { BLOCKERS+=("$1"); }

# --- resolve workspace -> worktree -> branch ---
ws_json="$(herdr workspace get "$WS")" || die "herdr workspace get $WS failed"
LABEL="$(jq -r '.result.workspace.label // ""' <<<"$ws_json")"
WT="$(jq -r '.result.workspace.worktree.checkout_path // empty' <<<"$ws_json")"
LINKED="$(jq -r '.result.workspace.worktree.is_linked_worktree // false' <<<"$ws_json")"
REPO_ROOT="$(jq -r '.result.workspace.worktree.repo_root // empty' <<<"$ws_json")"
[ -n "$WT" ] || die "workspace $WS has no worktree"
[ "$LINKED" = true ] || die "workspace $WS is the main checkout ($WT); refusing"
[ -d "$WT" ] || die "worktree path missing: $WT"
[ -n "$REPO_ROOT" ] && [ "$REPO_ROOT" != "$WT" ] || die "bad repo root for $WT"

BRANCH="$(git -C "$WT" symbolic-ref --short -q HEAD || true)"
case "$BRANCH" in main|master) die "worktree is on $BRANCH; refusing" ;; esac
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
panes="$(herdr pane list --workspace "$WS")" || die "herdr pane list failed"
busy="$(jq -r --arg self "${HERDR_PANE_ID:-}" '.result.panes[]
  | select(.pane_id != $self and (.agent_status == "working" or .agent_status == "blocked"))
  | "\(.pane_id) (\(.agent // "agent"): \(.agent_status))"' <<<"$panes")"
while IFS= read -r p; do [ -z "$p" ] || block "agent busy in pane $p"; done <<<"$busy"

# --- planned actions ---
# Temp dirs (/tmp/<branch>, /tmp/<branch-with-dashes>) can collide across repos and
# branches, so only remove one whose .workspace marker (written by start-task-agent)
# names this worktree. Unmarked dirs are kept and listed.
own_dir() { [ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ]; }
TMP_DIRS=() NOTES=()
if [ -n "$BRANCH" ]; then
  for d in "/tmp/$BRANCH" "/tmp/${BRANCH//\//-}"; do
    own_dir "$d" || continue
    case " ${TMP_DIRS[*]-} " in *" $d "*) continue ;; esac
    if [ -f "$d/.workspace" ] && [ ! -L "$d/.workspace" ] && [ "$(cat "$d/.workspace")" = "$WT" ]; then
      TMP_DIRS+=("$d")
    else
      NOTES+=("kept $d: no .workspace marker for $WT; delete by hand if done")
    fi
  done
fi
# Open PR: keep the local branch so the work is easy to resume.
DELETE_BRANCH=0
if [ -n "$BRANCH" ] && [ "$PR_STATE" != OPEN ]; then DELETE_BRANCH=1; fi
[ -z "$BRANCH" ] || [ "$DELETE_BRANCH" = 1 ] || NOTES+=("kept branch $BRANCH: PR still open")

ACTIONS=("git -C $REPO_ROOT worktree remove $WT")
[ "$DELETE_BRANCH" = 0 ] || ACTIONS+=("git -C $REPO_ROOT update-ref -d refs/heads/$BRANCH $HEAD_SHA")
ACTIONS+=("git -C $REPO_ROOT fetch --all --prune --quiet")
for d in ${TMP_DIRS[@]+"${TMP_DIRS[@]}"}; do ACTIONS+=("rm -rf $d"); done
ACTIONS+=("herdr workspace close $WS")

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
for d in ${TMP_DIRS[@]+"${TMP_DIRS[@]}"}; do rm -rf -- "$d"; done
# Report before closing: if this is our own workspace, closing ends this process.
report closed
herdr workspace close "$WS" >/dev/null
