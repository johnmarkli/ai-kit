#!/usr/bin/env bash
# find-reviewer — read-only: find a review-and-plan reviewer already open in this
# herdr workspace for this repo, so the skill reuses it instead of opening another.
#
# Usage: find-reviewer.sh   (run from the repo root, inside herdr)
#
# A reviewer is a pane labelled "review-and-plan <run-id>" (set by start-review.sh)
# with the same cwd as $PWD and pi running in it. The run dir may be gone (/tmp is
# cleared at boot while herdr restores panes); then last_review is null.
# Prints JSON: {status, pane_id, run_dir, agent_status, last_review, stopped_panes}
#   status: reusable (idle/done) | busy (working/blocked/unknown) | none
set -euo pipefail

die() { echo "find-reviewer: $*" >&2; exit 1; }
[[ "${HERDR_ENV:-}" = 1 ]] || die "not running inside herdr"
[[ -n "${HERDR_WORKSPACE_ID:-}" ]] || die "HERDR_WORKSPACE_ID is required"
for cmd in herdr jq; do command -v "$cmd" >/dev/null || die "$cmd not on PATH"; done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMP_ROOT="$(bash "$SCRIPT_DIR/private-temp-root.sh")"
panes="$(herdr pane list --workspace "$HERDR_WORKSPACE_ID")" || die "herdr pane list failed"

reusable=() busy=() stopped=()
# Unit separator, not tab: IFS whitespace would collapse empty fields (e.g. no agent).
while IFS=$'\x1f' read -r pane label cwd agent status; do
  run_id="${label#review-and-plan }"
  [[ "$run_id" =~ ^[A-Za-z0-9]+$ ]] || continue
  run_dir="$TEMP_ROOT/run.$run_id"
  [[ "$cwd" = "$PWD" ]] || continue
  if [[ "$agent" != pi ]]; then stopped+=("$pane"); continue; fi
  case "$status" in
    idle|done) reusable+=("$pane $run_dir $status") ;;
    *) busy+=("$pane $run_dir $status") ;;
  esac
done < <(jq -r '.result.panes[]
  | select((.label // "") | startswith("review-and-plan "))
  | [.pane_id, .label, (.cwd // ""), (.agent // ""), (.agent_status // "unknown")]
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
