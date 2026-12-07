#!/usr/bin/env bash
# start-task-agent — new git worktree + herdr workspace (or Rex session) + `run-agent`
# seeded with a prompt file.
#
# Usage:
#   start-task-agent.sh --repo <dir> --branch <name> --prompt-file <file> \
#       [--profile <name>] [--agent <pi|claude|omp>] [--label <text>] \
#       [--remote <name>] [--base <ref>] [--session <rex id|label>] [--focus] [--dry-run]
#
# --label is the herdr workspace / Rex session name (or Rex tab name with --session).
# --session (Rex only) opens the agent as a new tab in that existing session instead of
# creating a session; close-workspace then closes just that tab. Default: derived from the branch as
# "<TICKET-ID> <short desc>", e.g. johnli/get-4050-fix-appt-dedupe -> "GET-4050 fix appt dedupe".
#
# Prints a JSON summary (workspace, pane, worktree path, branch) on success.
set -euo pipefail

die() { echo "start-task-agent: $*" >&2; exit 1; }

# Keep whole words up to $2 chars (first word is hard-cut if it alone is too long).
shorten() {
  local out="" cand w max="$2"
  for w in $1; do
    if [ -z "$out" ]; then cand="$w"; else cand="$out $w"; fi
    [ "${#cand}" -gt "$max" ] && break
    out="$cand"
  done
  [ -n "$out" ] || out="${1:0:$max}"
  printf '%s' "$out"
}

# Branch -> "<TICKET-ID> <short desc>"; falls back to the branch basename if no ticket ID.
label_from_branch() {
  local name="${1##*/}" ticket rest
  if [[ "$name" =~ ([A-Za-z]+-[0-9]+)[-_]?(.*)$ ]]; then
    ticket="$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:lower:]' '[:upper:]')"
    rest="$(shorten "$(printf '%s' "${BASH_REMATCH[2]}" | tr '_-' '  ')" 30)"
    printf '%s' "$ticket${rest:+ $rest}"
  else
    shorten "$(printf '%s' "$name" | tr '_-' '  ')" 40
  fi
}

REPO="" BRANCH="" PROMPT_FILE="" PROFILE="default" AGENT="pi" LABEL=""
REMOTE="" BASE="" FOCUS="--no-focus" DRY_RUN=0 SESSION="" SESSION_ID=""

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="$2"; shift 2 ;;
    --branch) BRANCH="$2"; shift 2 ;;
    --prompt-file) PROMPT_FILE="$2"; shift 2 ;;
    --profile) PROFILE="$2"; shift 2 ;;
    --agent) AGENT="$2"; shift 2 ;;
    --label) LABEL="$2"; shift 2 ;;
    --remote) REMOTE="$2"; shift 2 ;;
    --base) BASE="$2"; shift 2 ;;
    --session) SESSION="$2"; shift 2 ;;
    --focus) FOCUS="--focus"; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MUX="$SCRIPT_DIR/../../_shared/agent-mux.sh"
BACKEND="$(bash "$MUX" backend)" || die "not running inside herdr (HERDR_ENV=1) or Rex (REX_BLOCK)"
command -v run-agent >/dev/null || die "run-agent not on PATH (run ~/dev/ai-kit/scripts/install.sh)"
command -v jq >/dev/null || die "jq not on PATH"
[ -n "$REPO" ] && [ -n "$BRANCH" ] && [ -n "$PROMPT_FILE" ] || die "--repo, --branch, --prompt-file are required"
REPO="$(cd "$REPO" && git rev-parse --show-toplevel)" || die "not a git repo: $REPO"
PROMPT_FILE="$(cd "$(dirname "$PROMPT_FILE")" && pwd)/$(basename "$PROMPT_FILE")"
[ -s "$PROMPT_FILE" ] || die "prompt file missing or empty: $PROMPT_FILE"
profiles="$(run-agent --list-profiles)"
grep -qx "$PROFILE" <<<"$profiles" || die "unknown run-agent profile: $PROFILE"
if [ -n "$SESSION" ]; then
  [ "$BACKEND" = rex ] || die "--session is Rex only (herdr always gets a new workspace)"
  SESSION_ID="$(rex session inspect "$SESSION" --json 2>/dev/null | jq -er '.session_id')" ||
    die "no such Rex session: $SESSION"
  # A task session from an earlier run is closed (rex kill) with its own worktree; a tab
  # in it would go down with it.
  ! bash "$MUX" session-record "$SESSION_ID" >/dev/null 2>&1 ||
    die "Rex session $SESSION is another task's session (started by start-task-agent); pick a shared one or omit --session"
fi

# Remote: explicit > `fork` (upstream in fork-based setups) > `origin`.
if [ -z "$REMOTE" ]; then
  if git -C "$REPO" remote | grep -qx fork; then REMOTE=fork; else REMOTE=origin; fi
fi
if [ -z "$BASE" ]; then
  default_branch="$(git -C "$REPO" symbolic-ref --quiet --short "refs/remotes/$REMOTE/HEAD" 2>/dev/null | sed "s#^$REMOTE/##" || true)"
  BASE="$REMOTE/${default_branch:-main}"
fi
LABEL="${LABEL:-$(label_from_branch "$BRANCH")}"

# Same layout herdr uses, so both tools (and pi's folder trust) see one set of worktrees.
# Name by the main checkout even when --repo is itself a linked worktree.
REPO_NAME="$(basename "$(dirname "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)")")"
WT_PATH="${WORKTREE_ROOT:-$HOME/.herdr/worktrees}/$REPO_NAME/${BRANCH//\//-}"

# Pass the prompt by reference, never inline: inlined text lands in the agent's argv,
# where a stray `pkill -f <word>` from any workspace can match and kill the session.
case "$AGENT" in
  pi|omp) INITIAL="@$PROMPT_FILE" ;;  # file arg becomes the first message
  *) INITIAL="Read $PROMPT_FILE and follow it." ;;
esac
printf -v AGENT_CMD 'run-agent --agent %q --profile %q -- %q' "$AGENT" "$PROFILE" "$INITIAL"
if [ "$BACKEND" = rex ]; then
  # Rex: start the agent in an existing checkout without recreating it, launched the
  # same way as new-session (interactive env, shell afterwards).
  REX_RECOVER="$(bash "$MUX" launch-command ${SESSION_ID:+--session "$SESSION_ID"} --label "$LABEL" --cwd "$WT_PATH" -- \
    run-agent --agent "$AGENT" --profile "$PROFILE" -- "$INITIAL")"
fi

if git -C "$REPO" show-ref --verify --quiet "refs/heads/$BRANCH"; then
  if [ "$BACKEND" = herdr ]; then
    die "branch already exists: $BRANCH (pick another name or open the existing worktree with 'herdr worktree open')"
  fi
  die "branch already exists: $BRANCH (pick another name, or if its worktree is at $WT_PATH, start the agent there with: $REX_RECOVER)"
fi

if [ "$DRY_RUN" = 1 ]; then
  echo "repo:    $REPO"
  echo "fetch:   git fetch $REMOTE ${BASE#"$REMOTE"/}"
  echo "label:   $LABEL"
  echo "backend: $BACKEND"
  if [ "$BACKEND" = herdr ]; then
    echo "create:  herdr worktree create --cwd $REPO --branch $BRANCH --base $BASE --label \"$LABEL\" $FOCUS"
  else
    echo "create:  git -C $REPO worktree add -b $BRANCH $WT_PATH $BASE"
    if [ -n "$SESSION_ID" ]; then
      echo "tab:     rex window new \"$LABEL\" -s $SESSION_ID -c $WT_PATH${FOCUS/--no-focus/ --focus=false}"
    else
      echo "session: rex new \"$LABEL\" -c $WT_PATH${FOCUS/--no-focus/}"
    fi
  fi
  echo "run:     $AGENT_CMD"
  exit 0
fi

git -C "$REPO" fetch --quiet "$REMOTE" "${BASE#"$REMOTE"/}" || die "git fetch $REMOTE failed"

if [ "$BACKEND" = herdr ]; then
  wt_json="$(herdr worktree create --cwd "$REPO" --branch "$BRANCH" --base "$BASE" --label "$LABEL" $FOCUS)"
  pane_id="$(jq -r '.result.root_pane.pane_id // empty' <<<"$wt_json")"
  ws_id="$(jq -r '.result.workspace.workspace_id // empty' <<<"$wt_json")"
  wt_path="$(jq -r '.result.worktree.path // empty' <<<"$wt_json")"
  [ -n "$pane_id" ] || die "worktree create returned no pane: $wt_json"

  # Fresh panes need a moment to reach an interactive shell prompt.
  sleep 2
  herdr pane run "$pane_id" "$AGENT_CMD" >/dev/null
else
  [ ! -e "$WT_PATH" ] || die "worktree path already exists: $WT_PATH"
  mkdir -p "$(dirname "$WT_PATH")"
  git -C "$REPO" worktree add --quiet -b "$BRANCH" "$WT_PATH" "$BASE" || die "git worktree add failed"
  wt_path="$WT_PATH"
  # Keep the worktree on failure: the session/tab may exist even if Rex reported an error.
  if [ -n "$SESSION_ID" ]; then
    session_json="$(bash "$MUX" new-tab --session "$SESSION_ID" --label "$LABEL" --cwd "$wt_path" ${FOCUS/--no-focus/} -- \
      run-agent --agent "$AGENT" --profile "$PROFILE" -- "$INITIAL")" ||
      die "Rex tab launch failed; kept worktree $wt_path on branch $BRANCH. Check 'rex window ls -s $SESSION_ID' for a
tab named \"$LABEL\" first; if there is none, start the agent with: $REX_RECOVER"
  else
    session_json="$(bash "$MUX" new-session --label "$LABEL" --cwd "$wt_path" ${FOCUS/--no-focus/} -- \
      run-agent --agent "$AGENT" --profile "$PROFILE" -- "$INITIAL")" ||
      die "Rex session launch failed; kept worktree $wt_path on branch $BRANCH. Check 'rex ls' for a
session named \"$LABEL\" first; if there is none, start the agent with: $REX_RECOVER"
  fi
  pane_id="$(jq -r '.pane_id' <<<"$session_json")"
  ws_id="$(jq -r '.workspace_id' <<<"$session_json")"
  window_id="$(jq -r '.window_id // empty' <<<"$session_json")"
  # close-workspace ends this session (or closes this tab) only together with this worktree.
  bash "$MUX" register-session "$ws_id" "$wt_path" ${window_id:+--window "$window_id"} ||
    echo "start-task-agent: couldn't record ${window_id:-$ws_id} -> $wt_path; close-workspace will refuse it" >&2
fi

jq -n --arg backend "$BACKEND" --arg ws "$ws_id" --arg win "${window_id:-}" --arg label "$LABEL" --arg pane "$pane_id" --arg path "$wt_path" --arg branch "$BRANCH" \
  --arg base "$BASE" --arg base_sha "$(git -C "$REPO" rev-parse --short "$BASE")" \
  --arg profile "$PROFILE" --arg agent "$AGENT" --arg prompt "$PROMPT_FILE" \
  '{backend:$backend, workspace_id:$ws, window_id:(if $win == "" then null else $win end), label:$label, pane_id:$pane, worktree:$path, branch:$branch, base:$base, base_sha:$base_sha, agent:$agent, profile:$profile, prompt_file:$prompt}'
