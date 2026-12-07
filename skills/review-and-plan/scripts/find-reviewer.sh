#!/usr/bin/env bash
# find-reviewer — read-only: find a review-and-plan reviewer already open in this
# herdr workspace (or Rex session) for this repo, so the skill reuses it instead of
# opening another.
#
# Usage: find-reviewer.sh   (run from the repo root, inside herdr or Rex)
#
# A reviewer is a pane labelled "review-and-plan <run-id>" (set by start-review.sh)
# with the same cwd as $PWD and pi running in it. herdr reports the pane's cwd; Rex
# doesn't, so there the run dir's reviewer.json must match the pane, backend, session
# and cwd (a pane whose run dir is gone is skipped), and pi's title must name the repo. Under herdr the run dir may be gone (/tmp is cleared at
# boot while herdr restores panes); then last_review is null.
# Prints JSON: {status, pane_id, run_dir, agent_status, last_review, stopped_panes}
#   status: reusable (idle/done) | busy (working/blocked/unknown) | none
set -euo pipefail

die() { echo "find-reviewer: $*" >&2; exit 1; }
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MUX="$SCRIPT_DIR/../../_shared/agent-mux.sh"
BACKEND="$(bash "$MUX" backend)" || die "not running inside herdr or Rex"
command -v jq >/dev/null || die "jq not on PATH"

TEMP_ROOT="$(bash "$SCRIPT_DIR/private-temp-root.sh")"
panes="$(bash "$MUX" panes)" || die "listing panes failed"
WS=""; [[ "$BACKEND" != rex ]] || WS="$(bash "$MUX" workspace)" || die "can't identify the Rex session"

# Rex reports no pane cwd and a label can be copied or outlive its reviewer, so there
# the run dir's reviewer.json must name this exact pane, backend, session and repo,
# and a live pi must title the terminal with that repo's folder name.
rex_identity_ok() {  # PANE RUN_DIR TITLE AGENT
  local meta
  meta="$(cat "$2/reviewer.json" 2>/dev/null)" || return 1
  jq -e --arg pane "$1" --arg ws "$WS" --arg cwd "$PWD" \
    '.pane_id == $pane and .backend == "rex" and .workspace_id == $ws and .cwd == $cwd' \
    >/dev/null 2>&1 <<<"$meta" || return 1
  # pi titles "π - <folder>", or "π - <session name> - <folder>" when named. Supporting
  # evidence only: the reviewer.json identity above is the actual check.
  [[ "$4" != pi || "$3" = "π - ${PWD##*/}" || ( "$3" == "π - "* && "$3" == *" - ${PWD##*/}" ) ]]
}

reusable=() busy=() stopped=()
# Unit separator, not tab: IFS whitespace would collapse empty fields (e.g. no agent).
while IFS=$'\x1f' read -r pane label cwd agent status title; do
  run_id="${label#review-and-plan }"
  [[ "$run_id" =~ ^[A-Za-z0-9]+$ ]] || continue
  run_dir="$TEMP_ROOT/run.$run_id"
  if [[ "$BACKEND" = rex ]]; then
    rex_identity_ok "$pane" "$run_dir" "$title" "$agent" || continue
  else
    [[ "$cwd" = "$PWD" ]] || continue   # herdr reports each pane's cwd
  fi
  if [[ "$agent" != pi ]]; then stopped+=("$pane"); continue; fi
  case "$status" in
    idle|done) reusable+=("$pane $run_dir $status") ;;
    *) busy+=("$pane $run_dir $status") ;;
  esac
done < <(jq -r '.[]
  | select((.label // "") | startswith("review-and-plan "))
  | [.pane_id, .label, (.cwd // ""), (.agent // ""), (.agent_status // "unknown"), (.title // "")]
  | join("\u001f")' <<<"$panes")

# Prefer a reusable reviewer; otherwise report a busy one rather than opening another.
pick="" result=none
if [[ ${#reusable[@]} -gt 0 ]]; then pick="${reusable[0]}" result=reusable
elif [[ ${#busy[@]} -gt 0 ]]; then pick="${busy[0]}" result=busy; fi

pane="" run_dir="" status="" last=null
if [[ -n "$pick" ]]; then
  read -r pane run_dir status <<<"$pick"
  [[ ! -s "$run_dir/reviews.jsonl" ]] || last="$(tail -n 1 "$run_dir/reviews.jsonl" 2>/dev/null || echo null)"
  jq -e . >/dev/null 2>&1 <<<"$last" || last=null
fi
stopped_json="$(if [[ ${#stopped[@]} -gt 0 ]]; then printf '%s\n' "${stopped[@]}" | jq -R . | jq -sc .; else echo '[]'; fi)"
jq -n --arg status "$result" --arg pane "$pane" --arg dir "$run_dir" --arg agent_status "$status" \
  --argjson last "$last" --argjson stopped "$stopped_json" \
  'def opt: if . == "" then null else . end;
  {status:$status, pane_id:($pane | opt), run_dir:($dir | opt),
    agent_status:($agent_status | opt), last_review:$last, stopped_panes:$stopped}'
