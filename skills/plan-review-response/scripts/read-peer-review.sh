#!/usr/bin/env bash
# read-peer-review — dump the terminal output of the OTHER agents in this herdr
# workspace (or Rex session), so the calling agent can find a code review one of
# them wrote.
#
# Usage:
#   read-peer-review.sh [--pane <pane_id>] [--lines N] [--out-dir DIR]
#
# Without --pane, every other agent pane in the current workspace/session is
# read. Each pane's output goes to <out-dir>/<pane_id>.txt. Prints JSON: one entry
# per pane with its agent, status, cwd, file, and whether it looks like a review.
# A review-and-plan reviewer's short "Report: <path>" reply is checked by
# report-handoff.sh: report_file (verified and recorded), report_candidate (verified,
# not recorded: confirm with the user) or report_problem (rejected, and why).
set -euo pipefail

die() { echo "read-peer-review: $*" >&2; exit 1; }

PANE="" LINES=600 OUT_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --pane) PANE="$2"; shift 2 ;;
    --lines) LINES="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MUX="$SCRIPT_DIR/../../_shared/agent-mux.sh"
BACKEND="$(bash "$MUX" backend)" || die "not running inside herdr or Rex"
command -v jq >/dev/null || die "jq not on PATH"
SELF="$(bash "$MUX" self)"
WS="${HERDR_WORKSPACE_ID:-$SELF}"
OUT_DIR="${OUT_DIR:-/tmp/plan-review-response/${WS//:/-}}"
mkdir -p "$OUT_DIR"

peers_json="$(bash "$MUX" peers)"
# Labels identify review-and-plan reviewers (peers has none under Rex).
labels_json="$(bash "$MUX" panes 2>/dev/null)" || labels_json='[]'
if [ -n "$PANE" ]; then
  panes="$PANE"
else
  panes="$(jq -r '.[].pane_id' <<<"$peers_json")"
fi
[ -n "$panes" ] || die "no other agent panes in this $BACKEND workspace"

# Markers a written review tends to contain. Loose on purpose; the caller decides.
REVIEW_RE='(^|[^A-Za-z])(Review|Findings|Blocking|Non-blocking|Severity|Recommendation|Approve|Request changes|LGTM)([^A-Za-z]|$)'

echo "["
first=1
for p in $panes; do
  file="$OUT_DIR/${p//:/-}.txt"
  bash "$MUX" read "$p" --lines "$LINES" >"$file" 2>&1 || true
  hits="$(grep -E -c "$REVIEW_RE" "$file" || true)"
  meta="$(jq -c --arg p "$p" '.[] | select(.pane_id == $p)
    | {agent, agent_status, cwd}' <<<"$peers_json")"
  [ -n "$meta" ] || meta='{}'
  label="$(jq -r --arg p "$p" '[.[] | select(.pane_id == $p) | .label // ""][0] // ""' <<<"$labels_json")"
  handoff="$(bash "$SCRIPT_DIR/report-handoff.sh" "$file" "$p" "$label")" ||
    handoff='{"report_file":null,"report_candidate":null,"report_problem":"checking the Report: line failed"}'
  [ $first = 1 ] || echo ","
  first=0
  jq -nc --arg pane "$p" --arg file "$file" --argjson hits "${hits:-0}" --argjson meta "$meta" \
    --argjson handoff "$handoff" \
    '$meta + $handoff + {pane_id: $pane, file: $file, review_marker_lines: $hits,
      looks_like_review: ($hits >= 3 or ([$handoff[]] | any(. != null)))}'
done
echo "]"
