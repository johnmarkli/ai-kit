#!/usr/bin/env bash
# start-task-agent — new git worktree + herdr workspace (or Rex tab) + `run-agent`
# seeded with a prompt file.
#
# Usage:
#   start-task-agent.sh --repo <dir> --branch <name> --prompt-file <file> \
#       [--profile <name>] [--agent <pi|claude|omp>] [--label <text>] \
#       [--remote <name>] [--base <ref>] [--session <rex id|label>] [--focus] [--dry-run]
#   start-task-agent.sh --resume <worktree> --prompt-file <file> [--close-old-tab] \
#       [--session <rex id|label>] [--profile ...] [--agent ...] [--label ...] [--focus] [--dry-run]
#
# --label is the herdr workspace / Rex tab name. Default: derived from the branch as
# "<TICKET-ID> <short desc>", e.g. johnli/get-4050-fix-appt-dedupe -> "GET-4050 fix appt dedupe".
# Rex: the agent runs in a new tab of --session, or of a new session named --label. The
# tab is recorded with its worktree, so close-workspace can close it (never the session).
# --resume (Rex only) relaunches an existing task worktree (after a crash, or a closed
# tab) in a new tab, by default in the session of its previous tab, and moves its record
# there. It refuses while any process still works in the worktree; --close-old-tab (only
# after the user confirms) first closes the previous tab, unless a pi there is busy.
#
# Prints a JSON summary (workspace, window, pane, worktree path, branch) on success.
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
REMOTE="" BASE="" FOCUS="--no-focus" DRY_RUN=0 SESSION="" SESSION_ID="" RESUME="" CLOSE_OLD="" OLD_TAB=""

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
    --resume) RESUME="$2"; shift 2 ;;
    --close-old-tab) CLOSE_OLD=1; shift ;;
    --focus) FOCUS="--focus"; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MUX="$SCRIPT_DIR/../../_shared/agent-mux.sh"
BACKEND="$(bash "$MUX" backend)" || die "not running inside herdr (HERDR_ENV=1) or Rex (REX_BLOCK)"
command -v run-agent >/dev/null || die "run-agent not on PATH (run ~/dev/ai-kit/scripts/install.sh)"
command -v jq >/dev/null || die "jq not on PATH"
if [ -n "$RESUME" ]; then
  [ "$BACKEND" = rex ] || die "--resume is Rex only (herdr: 'herdr worktree open')"
  [ -z "$REPO$BRANCH" ] || die "--resume takes the repo and branch from the worktree; drop --repo/--branch"
  [ -n "$PROMPT_FILE" ] || die "--prompt-file is required"
  WT_PATH="$(cd "$RESUME" && git rev-parse --show-toplevel)" || die "not a git worktree: $RESUME"
  WT_PATH="$(cd "$WT_PATH" && pwd -P)"
  [ "$(git -C "$WT_PATH" rev-parse --path-format=absolute --git-common-dir)" != \
    "$(git -C "$WT_PATH" rev-parse --path-format=absolute --git-dir)" ] ||
    die "$WT_PATH is a main checkout, not a task worktree"
  BRANCH="$(git -C "$WT_PATH" symbolic-ref --short -q HEAD)" || die "$WT_PATH has no branch checked out"
  case "$BRANCH" in main|master) die "$WT_PATH is on $BRANCH, not a task branch" ;; esac
  REPO="$WT_PATH"
else
  [ -n "$REPO" ] && [ -n "$BRANCH" ] && [ -n "$PROMPT_FILE" ] || die "--repo, --branch, --prompt-file are required"
  REPO="$(cd "$REPO" && git rev-parse --show-toplevel)" || die "not a git repo: $REPO"
fi
PROMPT_FILE="$(cd "$(dirname "$PROMPT_FILE")" && pwd)/$(basename "$PROMPT_FILE")"
[ -s "$PROMPT_FILE" ] || die "prompt file missing or empty: $PROMPT_FILE"
profiles="$(run-agent --list-profiles)"
grep -qx "$PROFILE" <<<"$profiles" || die "unknown run-agent profile: $PROFILE"
if [ -n "$SESSION" ]; then
  [ "$BACKEND" = rex ] || die "--session is Rex only (herdr always gets a new workspace)"
  SESSION_ID="$(rex session inspect "$SESSION" --json 2>/dev/null | jq -er '.session_id')" ||
    die "no such Rex session: $SESSION"
fi
[ -z "$CLOSE_OLD" ] || [ -n "$RESUME" ] || die "--close-old-tab only goes with --resume"
if [ -n "$RESUME" ] && prev="$(bash "$MUX" session-record --worktree "$WT_PATH" 2>/dev/null)"; then
  # The task's previous tab: the default session for the new one (where that tab is, or
  # was), and the tab --close-old-tab closes. Whether the worktree is still in use is
  # decided from its processes just before launch, not from this record.
  old="$(jq -r '.window_id' <<<"$prev")" rc=0
  # A close-workspace is under way for this task: don't race it.
  [ "$(jq -r '.closing // false' <<<"$prev")" != true ] ||
    die "the task's tab $old is being closed by close-workspace; finish that first (re-run it). Nothing changed"
  old_session="$(bash "$MUX" tab-session "$old" 2>/dev/null)" || rc=$?
  if [ "$rc" = 0 ]; then
    [ "$old" != "$(bash "$MUX" tab 2>/dev/null || true)" ] ||
      die "the task's previous tab $old is this tab; run --resume from another tab"
    OLD_TAB="$old"
  else
    old_session="$(rex session inspect "$(jq -r '.session_id' <<<"$prev")" --json 2>/dev/null |
                   jq -er '.session_id')" || old_session=""
  fi
  [ -n "$SESSION_ID" ] || SESSION_ID="$old_session"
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

# ~/worktrees/<repo>/<branch>, so pi can trust one parent folder per repo.
# Name by the main checkout even when --repo is itself a linked worktree.
if [ -z "$RESUME" ]; then
  REPO_NAME="$(basename "$(dirname "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)")")"
  WT_PATH="${WORKTREE_ROOT:-$HOME/worktrees}/$REPO_NAME/${BRANCH//\//-}"
fi

# Pass the prompt by reference, never inline: inlined text lands in the agent's argv,
# where a stray `pkill -f <word>` from any workspace can match and kill the session.
case "$AGENT" in
  pi|omp) INITIAL="@$PROMPT_FILE" ;;  # file arg becomes the first message
  *) INITIAL="Read $PROMPT_FILE and follow it." ;;
esac
printf -v AGENT_CMD 'run-agent --agent %q --profile %q -- %q' "$AGENT" "$PROFILE" "$INITIAL"
if [ "$BACKEND" = rex ]; then
  # Rex: relaunch the agent in the existing worktree (new tab, record moved there).
  printf -v REX_RECOVER '%q ' "$SCRIPT_DIR/start-task-agent.sh" --resume "$WT_PATH" \
    --prompt-file "$PROMPT_FILE" --profile "$PROFILE" --agent "$AGENT" --label "$LABEL" \
    ${SESSION_ID:+--session "$SESSION_ID"}
  REX_RECOVER="${REX_RECOVER% }"
fi

if [ -z "$RESUME" ] && git -C "$REPO" show-ref --verify --quiet "refs/heads/$BRANCH"; then
  if [ "$BACKEND" = herdr ]; then
    die "branch already exists: $BRANCH (pick another name or open the existing worktree with 'herdr worktree open')"
  fi
  # Point at where the branch is really checked out (older tasks may use another root).
  wt="$(git -C "$REPO" worktree list --porcelain | awk -v b="branch refs/heads/$BRANCH" \
    '/^worktree /{w=substr($0,10)} $0==b{print w; exit}')"
  [ -n "$wt" ] || die "branch already exists: $BRANCH (not checked out anywhere; pick another name)"
  [ "$wt" = "$(cd "$WT_PATH" 2>/dev/null && pwd -P)" ] || REX_RECOVER="${REX_RECOVER/"$(printf %q "$WT_PATH")"/$(printf %q "$wt")}"
  die "branch already exists: $BRANCH (pick another name, or relaunch its agent in $wt with: $REX_RECOVER)"
fi

if [ "$DRY_RUN" = 1 ]; then
  echo "repo:    $REPO"
  [ -n "$RESUME" ] || echo "fetch:   git fetch $REMOTE ${BASE#"$REMOTE"/}"
  echo "label:   $LABEL"
  echo "backend: $BACKEND"
  if [ "$BACKEND" = herdr ]; then
    echo "create:  herdr worktree create --cwd $REPO --branch $BRANCH --base $BASE --label \"$LABEL\" $FOCUS"
  elif [ -n "$RESUME" ]; then
    echo "resume:  $WT_PATH on $BRANCH"
    [ -z "$OLD_TAB" ] || [ -z "$CLOSE_OLD" ] || echo "close:   previous tab $OLD_TAB"
  else
    echo "create:  git -C $REPO worktree add -b $BRANCH $WT_PATH $BASE"
    if [ -n "$SESSION_ID" ]; then
      echo "tab:     rex window new \"$LABEL\" -s $SESSION_ID -c $WT_PATH${FOCUS/--no-focus/ --focus=false}"
    else
      echo "session: rex new \"$LABEL\" -c $WT_PATH${FOCUS/--no-focus/}"
    fi
    echo "record:  tab -> $WT_PATH"
  fi
  echo "run:     $AGENT_CMD"
  exit 0
fi

[ -n "$RESUME" ] || git -C "$REPO" fetch --quiet "$REMOTE" "${BASE#"$REMOTE"/}" || die "git fetch $REMOTE failed"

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
  if [ -n "$RESUME" ]; then
    # Never start a second agent in a worktree something is still working in (the old
    # agent, a shell, a dev server; in any tab or terminal). With --close-old-tab (after
    # the user confirmed), close the task's previous tab first; it refuses busy pis.
    if [ -n "$CLOSE_OLD" ] && [ -n "$OLD_TAB" ]; then
      bash "$MUX" retire-tab "$OLD_TAB" || die "couldn't close the previous tab $OLD_TAB; nothing changed"
    fi
    users="$(bash "$MUX" worktree-users "$WT_PATH" --self $$ --tree $$)" ||
      die "couldn't check what's working in $WT_PATH; nothing changed"
    if [ "$users" != "[]" ]; then
      hint="stop or close them first"
      [ -z "$OLD_TAB" ] || [ -n "$CLOSE_OLD" ] ||
        hint="if they're the old agent's tab $OLD_TAB, confirm with the user, then add --close-old-tab"
      die "$WT_PATH is still in use by: $(jq -r 'map("\(.pid) \(.command)") | join(", ")' <<<"$users"); $hint. Nothing started"
    fi
  fi
  if [ -z "$RESUME" ]; then
    [ ! -e "$WT_PATH" ] || die "worktree path already exists: $WT_PATH"
    mkdir -p "$(dirname "$WT_PATH")"
    git -C "$REPO" worktree add --quiet -b "$BRANCH" "$WT_PATH" "$BASE" || die "git worktree add failed"
  fi
  wt_path="$WT_PATH"
  # Keep the worktree on failure: the tab may exist even if Rex reported an error.
  # The mux records the tab with its worktree, so close-workspace can close it.
  if [ -n "$SESSION_ID" ]; then
    launch=(new-tab --session "$SESSION_ID") check="rex window ls -s $SESSION_ID"
  else
    launch=(new-session) check="rex ls"
  fi
  session_json="$(bash "$MUX" "${launch[@]}" --label "$LABEL" --cwd "$wt_path" --worktree "$wt_path" \
    ${FOCUS/--no-focus/} -- run-agent --agent "$AGENT" --profile "$PROFILE" -- "$INITIAL")" ||
    die "Rex launch failed (see above); kept worktree $wt_path on branch $BRANCH. Check '$check'
for a tab named \"$LABEL\": if one opened, its agent didn't start (it holds just a shell); close
it once the cause is fixed. Then relaunch the agent with: $REX_RECOVER"
  pane_id="$(jq -r '.pane_id' <<<"$session_json")"
  ws_id="$(jq -r '.workspace_id' <<<"$session_json")"
  window_id="$(jq -r '.window_id // empty' <<<"$session_json")"
  recorded="$(jq -r '.recorded' <<<"$session_json")"
fi

jq -n --arg backend "$BACKEND" --arg ws "$ws_id" --arg win "${window_id:-}" --arg rec "${recorded:-}" --arg label "$LABEL" --arg pane "$pane_id" --arg path "$wt_path" --arg branch "$BRANCH" \
  --arg base "$BASE" --arg base_sha "$(git -C "$REPO" rev-parse --short "$BASE" 2>/dev/null || true)" \
  --arg profile "$PROFILE" --arg agent "$AGENT" --arg prompt "$PROMPT_FILE" \
  '{backend:$backend, workspace_id:$ws, window_id:(if $win == "" then null else $win end), recorded:(if $rec == "" then null else ($rec == "true") end), label:$label, pane_id:$pane, worktree:$path, branch:$branch, base:$base, base_sha:$base_sha, agent:$agent, profile:$profile, prompt_file:$prompt}'
