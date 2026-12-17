#!/usr/bin/env bash
# close-workspace — check a herdr worktree workspace (or Rex task tab) for outstanding
# work; if none, remove the worktree and local branch (kept while the PR is open), then
# close the workspace / Rex tab. Temp dirs are listed, not deleted.
#
# Usage:
#   close-workspace.sh [--workspace <id>] [--worktree <path>] [--gh-repo <owner/name>] [--execute]
#   close-workspace.sh --tab-only [--workspace window:…] [--execute]   # Rex, unrecorded tab
#
# herdr knows each workspace's worktree. Rex doesn't, so task launches record it per
# tab (window id). Under Rex only tabs are closed, never sessions: --workspace must be
# a window:… id, default the current tab. Unrecorded tabs are refused with the command
# to record them, and so is a --worktree that disagrees with the record.
# --tab-only closes an ad hoc tab with no task worktree (e.g. one working in the main
# checkout): it checks the tab's panes and processes, notes checkout state, and closes
# only the tab. No git changes, ever.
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

WS="" WT_ARG="" GH_REPO="" EXECUTE=0 TAB_ONLY=0 CLOSE_ACTION=""
while [ $# -gt 0 ]; do
  case "$1" in
    --workspace) WS="$2"; shift 2 ;;
    --worktree) WT_ARG="$2"; shift 2 ;;
    --gh-repo) GH_REPO="$2"; shift 2 ;;
    --execute) EXECUTE=1; shift ;;
    --tab-only) TAB_ONLY=1; shift ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MUX="$SCRIPT_DIR/../../_shared/agent-mux.sh"
BACKEND="$(bash "$MUX" backend)" || die "not running inside herdr or Rex"
[ "$TAB_ONLY" = 0 ] || { [ "$BACKEND" = rex ] && [ -z "$WT_ARG" ]; } \
  || die "--tab-only is for Rex tabs and takes no --worktree"
for c in git gh jq; do command -v "$c" >/dev/null || die "$c not on PATH"; done
if [ "$BACKEND" = rex ]; then
  [ -n "$WS" ] || WS="$(bash "$MUX" tab)" || die "can't identify the current Rex tab: pass --workspace window:…"
  case "$WS" in
    window:*) ;;
    *) die "Rex sessions are never closed; pass the task's tab as --workspace window:… (see 'rex window ls -s <session>')" ;;
  esac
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
}

# Rex: close the tab and drop its record. Our own tab ends this process, so report
# first and keep the record (marked closing) until then; for another tab, close it
# first so a failure leaves a record that a re-run can finish.
end_rex_session() {
  if [ "$WS" = "$MY_WS" ]; then
    # Not "closed" yet: if closing fails, this process survives and exits non-zero.
    report closing
    bash "$MUX" close-workspace "$WS" \
      || die "couldn't close Rex tab $WS; its record is kept, re-run to finish closing"
  else
    bash "$MUX" close-workspace "$WS" \
      || die "couldn't close Rex tab $WS; worktree already removed, record kept: re-run to finish closing"
    bash "$MUX" unregister-session "$WS"
    report closed
  fi
}

# Rex, --tab-only: an ad hoc tab has no worktree of its own (its checkout may be shared
# with other tabs), so nothing on disk is attributed to it or changed, and records are
# never touched. It blocks on what closing the tab would end: a pane that isn't idle pi
# (check_panes), or any process under a pane other than its live pi (found from the
# terminal title's owner, as agent-mux detects it), pi's own children, the processes
# leading to it, and bare shells (no script or command: e.g. zsh's prompt worker; what
# runs under them still counts).
# Jobs whose parent shell already exited have left the pane's tree and aren't seen;
# they survive the close.
# The caller's own pane is checked from this process instead of its title (which a
# wrapper can keep after pi exits): the pi that runs this script, or this script.
# Prints "pid program" for each such process under pane root $1 with terminal-title owner $2 (may be
# empty), from `ps -A -o pid=,ppid=,args=` on stdin; exits 2 if $1 isn't running. With
# $3 (the caller's pane), that process is the pane's pi instead.
pane_jobs() {
  awk -v root="$1" -v owner="$2" -v anchor="${3:-}" '
    function under(p, a,   n) { n = 0; while ((p in pp) && n++ < 1000) { if (p == a) return 1; if (p == root) return 0; p = pp[p] } return 0 }
    { pid = $1; pp[pid] = $2; exe = $3; sub(/^-/, "", exe); sub(/.*\//, "", exe)
      line = $0; sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]*/, "", line)
      bare[pid] = line ~ /^-?([^ ]*\/)?(zsh|bash|fish|sh|dash|ksh|tcsh)( --?[A-Za-z][A-Za-z-]*)*[ \t]*$/
      name[pid] = ($3 ~ /^<defunct>/) ? "<defunct>" : exe }
    END {
      if (!(root in pp)) exit 2
      do { c = 0; for (p in pp) if (!(p in desc) && (pp[p] == root || (pp[p] in desc))) { desc[p] = 1; c++ } } while (c > 0)
      # The live pi the title owner leads (the owner itself, or e.g. run-agent'"'"'s child).
      # A stale title (pi exited) leaves none, and then nothing is exempt.
      pi = ""
      if (anchor != "") { if (anchor == root || (anchor in desc)) pi = anchor }  # pi may be the root
      else if (owner == root || (owner in desc)) {  # launch wrappers are the pane'"'"'s root
        if (name[owner] == "pi") pi = owner
        else for (p in desc) if (name[p] == "pi" && under(p, owner)) { pi = p; break }
      }
      ok[root] = 1
      if (pi != "") {
        p = pi; n = 0; while (p != root && n++ < 1000) { ok[p] = 1; p = pp[p] }
        mine[pi] = 1
        do { c = 0; for (p in desc) if (!(p in mine) && (pp[p] in mine)) { mine[p] = 1; c++ } } while (c > 0)
      }
      for (p in desc) if (!(p in ok) && !(p in mine) && !bare[p] && name[p] != "<defunct>") print p " " name[p]
    }'
}

close_tab_only() {
  WT="" BRANCH="" HEAD_SHA="" PR_JSON=null ACTIONS=("$CLOSE_ACTION") NOTES=()
  check_panes  # sets $panes: one listing for both checks
  local ps_all pane info root cwd owner jobs job cmd qcwd top state ab n seen="" rc
  ps_all="$(ps -A -o pid=,ppid=,args=)" || die "listing processes failed"
  # This script's pi (nearest ancestor named pi), else this script; see pane_jobs.
  local p=$$ n=0 a CALLER=$$
  while [ "$p" -gt 1 ] && [ $((n += 1)) -lt 100 ]; do
    a="$(ps -o args= -p "$p" 2>/dev/null)" || break
    a="${a%% *}"; a="${a#-}"
    if [ "${a##*/}" = pi ]; then CALLER=$p; break; fi
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')" || break
    [ -n "$p" ] || break
  done
  for pane in $(jq -r '.[].pane_id' <<<"$panes"); do
    if ! info="$(rex block call -s "$tab_session" -b "$pane" process 2>/dev/null)" ||
       ! root="$(jq -er '.child.pid' <<<"$info")"; then
      block "pane $pane: can't see what it runs"; continue
    fi
    cwd="$(jq -r '.foreground.cwd // .child.cwd // ""' <<<"$info")"
    owner="$(rex do -s "$pane" -b "$pane" com.superlogical.terminal.title --json 2>/dev/null |
      jq -r 'if (.title // "" | startswith("π")) then (.owner.pid // "") else "" end' 2>/dev/null)" || owner=""
    rc=0; jobs="$(pane_jobs "$root" "$owner" "$([ "$pane" != "$SELF" ] || echo "$CALLER")" <<<"$ps_all")" || rc=$?
    if [ "$rc" != 0 ]; then block "pane $pane: its process $root isn't running here; can't check it"; continue; fi
    while IFS= read -r job; do
      [ -z "$job" ] || block "pane $pane runs process $job, which would end with the tab; stop it first"
    done <<<"$jobs"
    # Notes are advisory: a failed lookup only leaves its note out.
    printf -v qcwd '%q' "$cwd"
    cmd="$(rex block call -s "$tab_session" -b "$pane" program_resume_records 2>/dev/null |
      jq -r '[.records[]? | select(.chosen and .trusted) | .command][0] // empty | map(@sh) | join(" ")' 2>/dev/null)" || cmd=""
    if [ -n "$cmd" ]; then
      if [ -n "$cwd" ]; then NOTES+=("pane $pane: resume its conversation later with: cd $qcwd && $cmd")
      else NOTES+=("pane $pane: resume its conversation later, from the directory it ran in, with: $cmd"); fi
    fi
    # The checkout's state may be other tabs' work: noted for the user, never a blocker.
    [ -n "$cwd" ] || continue  # git -C "" would read the caller's directory
    top="$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)" || continue
    case "$seen" in *"|$top|"*) continue ;; esac
    seen="$seen|$top|"
    state="$(git -C "$top" symbolic-ref --short -q HEAD || echo "detached HEAD")"
    if ab="$(git -C "$top" rev-list --left-right --count '@{upstream}...HEAD' 2>/dev/null)"; then
      state="$state, behind ${ab%%[[:space:]]*}, ahead ${ab##*[[:space:]]}"
    fi
    # --no-optional-locks: don't refresh the shared index while only looking.
    n="$(git --no-optional-locks -C "$top" status --porcelain 2>/dev/null | wc -l | tr -d ' ')" || n="?"
    state="$state, $n uncommitted"
    n="$(git -C "$top" stash list 2>/dev/null | wc -l | tr -d ' ')" || n="?"
    state="$state, $n stashed"
    NOTES+=("$top (left as is): $state")
  done
  [ "$(rex window ls -s "$tab_session" --json 2>/dev/null | jq '.windows | length' 2>/dev/null)" != 1 ] ||
    NOTES+=("last tab of its session; the session stays open")
}

# --- resolve workspace -> worktree -> branch ---
if [ "$BACKEND" = herdr ]; then
  ws_json="$(herdr workspace get "$WS")" || die "herdr workspace get $WS failed"
  LABEL="$(jq -r '.result.workspace.label // ""' <<<"$ws_json")"
  WT="$(jq -r '.result.workspace.worktree.checkout_path // empty' <<<"$ws_json")"
  LINKED="$(jq -r '.result.workspace.worktree.is_linked_worktree // false' <<<"$ws_json")"
  REPO_ROOT="$(jq -r '.result.workspace.worktree.repo_root // empty' <<<"$ws_json")"
else
  CLOSE_ACTION="rex window close $WS"
  # Rex resolves a bare window id only within the caller's session.
  tab_session="$(bash "$MUX" tab-session "$WS")" || die "no Rex tab $WS in any session"
  ws_json="$(rex window inspect -s "$tab_session" "$WS" --json)" || die "rex window inspect $WS failed"
  MY_WS="$(bash "$MUX" tab 2>/dev/null || true)"
  LABEL="$(jq -r '.label // ""' <<<"$ws_json")"
  if [ "$TAB_ONLY" = 1 ]; then
    rc=0; bash "$MUX" session-record "$WS" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      3) ;;  # no record: an ad hoc tab
      0) die "Rex tab $WS has a recorded worktree; close it without --tab-only, which also removes that worktree" ;;
      *) die "can't tell whether Rex tab $WS has a record (unreadable or invalid); nothing changed" ;;
    esac
    close_tab_only
    if [ "${#BLOCKERS[@]}" -gt 0 ]; then report blocked; exit 3; fi
    if [ "$EXECUTE" = 0 ]; then report ready; exit 0; fi
    # Own tab: report first, closing it ends this process.
    [ "$WS" != "$MY_WS" ] || report closing
    bash "$MUX" close-workspace "$WS" || die "couldn't close Rex tab $WS; nothing else changed"
    [ "$WS" = "$MY_WS" ] || report closed
    exit 0
  fi
  # The tab -> worktree pair must come from the launch record, never from whatever
  # directory the caller happens to be in. For an unrecorded tab (opened by hand),
  # suggest the caller's own task worktree, but only the user may confirm the pair.
  if ! REC="$(bash "$MUX" session-record "$WS" 2>/dev/null)"; then
    cand=""
    if [ "$WS" = "$MY_WS" ] && top="$(git rev-parse --show-toplevel 2>/dev/null)" &&
       [ "$(git -C "$top" rev-parse --path-format=absolute --git-common-dir)" != \
         "$(git -C "$top" rev-parse --path-format=absolute --git-dir)" ]; then
      case "$(git -C "$top" symbolic-ref --short -q HEAD || true)" in
        ""|main|master) ;;
        *) cand="$(cd "$top" && pwd -P)" ;;
      esac
    fi
    if [ -n "$cand" ]; then
      printf -v fix '%q ' bash "$MUX" register-session "$tab_session" "$cand" --window "$WS"
      die "Rex tab $WS (\"$LABEL\") has no recorded worktree: it wasn't opened by start-task-agent.
Nothing changed. If $cand is this task's worktree, confirm with the user, then record it and re-run:
  ${fix% }"
    fi
    printf -v fix '%q ' bash "$MUX" register-session "$tab_session"
    die "Rex tab $WS (\"$LABEL\") has no recorded worktree: it wasn't opened by start-task-agent.
Nothing changed. Find the worktree this tab works in and confirm it with the user, then record it
(append the worktree path, quoted) and re-run:
  ${fix% } <WORKTREE> --window $WS
If the tab has no task worktree of its own (e.g. it works in the main checkout), confirm
with the user, then re-run with --tab-only: it closes only the tab and changes no files."
  fi
  WT="$(jq -r '.worktree // ""' <<<"$REC")"
  REC_BRANCH="$(jq -r '.branch // ""' <<<"$REC")"
  [ -n "$WT" ] && [ -n "$REC_BRANCH" ] || die "incomplete record for $WS; nothing changed"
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
      || die "--worktree $WT_ARG doesn't match tab $WS's recorded worktree $WT; nothing changed"
  fi
  # An earlier --execute removed the worktree but couldn't close the tab: finish it.
  if [ "$(jq -r '.closing // false' <<<"$REC")" = true ] && [ ! -e "$WT" ]; then
    BRANCH="$REC_BRANCH" HEAD_SHA="" PR_JSON=null
    ACTIONS=("$CLOSE_ACTION") NOTES=("worktree $WT was already removed by an earlier close")
    check_panes
    if [ "${#BLOCKERS[@]}" -gt 0 ]; then report blocked; exit 3; fi
    if [ "$EXECUTE" = 0 ]; then report ready; exit 0; fi
    end_rex_session
    exit 0
  fi
  # The earlier close removed this tab's worktree; a checkout there now is someone else's.
  [ "$(jq -r '.removed // false' <<<"$REC")" != true ] \
    || die "an earlier close already removed $WT, but there's a checkout there again; nothing changed"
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
# Removing a detached checkout can drop commits only its HEAD reflog still reaches.
[ "$BACKEND" != rex ] || [ -n "$BRANCH" ] \
  || die "worktree $WT is on a detached HEAD; switch to a branch first; nothing changed"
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

# --- anything else still working in the worktree (Rex) ---
# Tab records only say which tab to close; what's actually using the worktree comes
# from the OS: any process whose cwd is inside it (an agent in another or moved tab, a
# dev server, an editor). Expected: this agent and the panes of the tab being closed
# (checked above). Exclude those process trees; everything else blocks.
check_worktree_users() {
  local trees=(--tree $$) b root users
  for b in $(jq -r '.[].pane_id' <<<"$panes"); do
    root="$(rex block call -s "$b" -b "$b" process 2>/dev/null | jq -r '.child.pid // empty' 2>/dev/null)" || root=""
    [ -z "$root" ] || trees+=(--tree "$root")
  done
  users="$(bash "$MUX" worktree-users "$WT" --self $$ "${trees[@]}")" ||
    { block "couldn't check which processes are working in $WT"; return; }
  while IFS= read -r u; do [ -z "$u" ] || block "process $u is working in the worktree (outside this tab); stop it first"; done \
    < <(jq -r '.[] | "\(.pid) (\(.command))"' <<<"$users")
}
[ "$BACKEND" != rex ] || check_worktree_users

# --- planned actions ---
# Temp dirs (/tmp/<branch>, /tmp/<branch-with-dashes>) can be shared across repos and
# branches, so they're never deleted automatically; list them for the user.
NOTES=()
# A task may move on to new branches in its worktree (one PR after another), so the
# tab + worktree identify it and the checks below apply to the current branch.
if [ "$BACKEND" = rex ] && [ "$BRANCH" != "$REC_BRANCH" ]; then
  NOTES+=("tab $WS was recorded for branch $REC_BRANCH; the worktree is now on ${BRANCH:-a detached HEAD}")
fi
# Possible earlier branches of the same ticket (first key in the name, a best-effort
# hint) whose remote branch is gone. Gone isn't proof of merged: listed, never deleted.
ticket_key() { grep -oiE '[a-z]{2,}-[0-9]{2,}' <<<"$1" | head -1 | tr '[:upper:]' '[:lower:]' || true; }
KEY="$(ticket_key "$BRANCH")"
if [ -n "$KEY" ]; then
  while read -r b track; do
    [ "$b" != "$BRANCH" ] && [ "$track" = "[gone]" ] && [ "$(ticket_key "$b")" = "$KEY" ] || continue
    NOTES+=("branch $b may be an earlier $KEY branch (its remote branch is gone); check it before deleting")
  done < <(git -C "$REPO_ROOT" for-each-ref --format='%(refname:short) %(upstream:track)' refs/heads)
fi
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
[ "$(git -C "$WT" symbolic-ref --short -q HEAD || true)" = "$BRANCH" ] \
  || die "branch changed since the check; nothing changed, re-run"
# Rex: mark the record first, so an interrupted close can be finished by a re-run.
[ "$BACKEND" != rex ] || bash "$MUX" register-session "$WS" --closing
cd "$REPO_ROOT"
git -C "$REPO_ROOT" worktree remove "$WT"
# Rex: record that the removal happened, so a leftover record can be pruned later.
[ "$BACKEND" != rex ] || bash "$MUX" register-session "$WS" --removed ||
  echo "close-workspace: couldn't mark $WS's worktree removed (record kept)" >&2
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
