#!/usr/bin/env bash
# wait-review — wait for a submitted review: until its report is complete, or the
# reviewer stops without one, instead of polling only the file.
#
# Usage: wait-review.sh <pane_id> <report-path> [--timeout SEC] [--interval SEC]
#
# Prints the outcome on the first line, then (for 3 and 4) the pane's last lines,
# where the reviewer's short reply says what it did:
#   0 complete            the report ends with REVIEW_AND_PLAN_COMPLETE
#   2 timeout             still working after --timeout (default 1800 s)
#   3 idle-without-report the reviewer went idle and the report is missing or
#                         incomplete (after it was seen working, or idle for 6 checks,
#                         since status can lag right after the prompt is submitted)
#   4 needs-attention     blocked (dialog/question/error), gone, or unknown for 6 checks
# MUX overrides the agent-mux script (tests).
set -uo pipefail

PANE="${1:?usage: wait-review.sh <pane_id> <report-path> [--timeout SEC] [--interval SEC]}"
REPORT="${2:?usage: wait-review.sh <pane_id> <report-path> [--timeout SEC] [--interval SEC]}"
shift 2
TIMEOUT=1800 INTERVAL=10
while [ $# -gt 0 ]; do
  case "$1" in
    --timeout) TIMEOUT="$2"; shift 2 ;;
    --interval) INTERVAL="$2"; shift 2 ;;
    *) echo "wait-review: unknown argument: $1" >&2; exit 1 ;;
  esac
done
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MUX="${MUX:-$SCRIPT_DIR/../../_shared/agent-mux.sh}"
MARKER=REVIEW_AND_PLAN_COMPLETE

complete() { [ -f "$REPORT" ] && [ "$(awk 'NF { last = $0 } END { print last }' "$REPORT")" = "$MARKER" ]; }
finish() {  # CODE OUTCOME [STATUS]
  echo "$2${3:+ (status: $3)}"
  if [ "$1" -ge 3 ]; then bash "$MUX" read "$PANE" --lines 40 2>/dev/null | grep -v '^[[:space:]]*$' | tail -n 15; fi
  exit "$1"
}

start=$SECONDS seen_working=0 idle=0 unknown=0
while :; do
  complete && finish 0 complete
  status="$(bash "$MUX" status "$PANE" 2>/dev/null)" || status=unknown
  case "$status" in
    working) seen_working=1 idle=0 unknown=0 ;;
    idle|done) idle=$((idle + 1)) unknown=0 ;;
    blocked|gone) finish 4 needs-attention "$status" ;;
    *) unknown=$((unknown + 1)) idle=0 ;;
  esac
  # The report may land between the check above and the status: look again first.
  if { [ "$seen_working" = 1 ] && [ "$idle" -ge 2 ]; } || [ "$idle" -ge 6 ]; then
    complete && finish 0 complete
    finish 3 idle-without-report "$status"
  fi
  [ "$unknown" -lt 6 ] || finish 4 needs-attention "$status"
  [ $((SECONDS - start)) -lt "$TIMEOUT" ] || finish 2 timeout "$status"
  sleep "$INTERVAL"
done
