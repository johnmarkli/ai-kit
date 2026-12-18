#!/usr/bin/env bash
# report-handoff — find the report a review-and-plan reviewer wrote, from its pane's
# output, and check it's safe, complete and the one that was asked for.
#
# Usage: report-handoff.sh <pane-output-file> <pane-id> <pane-label> [<review-root>]
#
# Only a verified review-and-plan reviewer counts: label "review-and-plan <run-id>",
# and that run's reviewer.json (in the review root, default /tmp/review-and-plan-$UID,
# which must be ours and private) names this pane, as find-reviewer checks. Any other
# pane prints all nulls: its "Report:" lines mean nothing here.
# Such a reviewer ends with a short summary that starts "Report: <path>". Pane text is
# untrusted (the echoed prompt, tool output), so the last one counts and its path must
# be exactly <root>/handoff.*/review.md with no symlink, a regular file we own, ending
# with the completion marker. Then it's report_file if review-and-plan recorded it as
# that run's latest review (reviews.jsonl, written after checking completion), else
# report_candidate (ask the user before reading it). report_problem explains a
# rejected path. Prints JSON {report_file, report_candidate, report_problem}; never the
# report itself.
set -euo pipefail

usage="usage: report-handoff.sh <pane-output-file> <pane-id> <pane-label> [<review-root>]"
OUT="${1:?$usage}" PANE="${2:?$usage}" LABEL="${3-}"
ROOT="${4:-/tmp/review-and-plan-$UID}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MARKER=REVIEW_AND_PLAN_COMPLETE

result() { jq -nc --arg f "$1" --arg c "$2" --arg p "$3" 'def opt: if . == "" then null else . end;
  {report_file: ($f | opt), report_candidate: ($c | opt), report_problem: ($p | opt)}'; }
none() { result "" "" ""; exit 0; }
reject() { result "" "" "$1"; exit 0; }

# A verified reviewer pane, or nothing. The root is validated, never created.
run_id="${LABEL#review-and-plan }"
[[ "$LABEL" == "review-and-plan "* && "$run_id" =~ ^[A-Za-z0-9]+$ && -d "$ROOT" ]] || none
ROOT="$(bash "$SCRIPT_DIR/../../review-and-plan/scripts/private-temp-root.sh" "$ROOT" 2>/dev/null)" || none
RUN="$ROOT/run.$run_id"
# find -P refuses only a symlink in the last component: check the run dir itself too.
[ "$(find -P "$RUN" -prune -type d -user "$UID" 2>/dev/null)" = "$RUN" ] || none
[ "$(find -P "$RUN/reviewer.json" -prune -type f -user "$UID" 2>/dev/null)" = "$RUN/reviewer.json" ] || none
jq -e --arg p "$PANE" '.pane_id == $p' "$RUN/reviewer.json" >/dev/null 2>&1 || none

path="$(sed -nE 's/^[[:space:]]*Report:[[:space:]]+(\/[^[:space:]]+)[[:space:]]*$/\1/p' "$OUT" | tail -n 1)"
[ -n "$path" ] || none
rel="${path#"$ROOT"/}"
dir="${rel%/review.md}"
[[ "$path" = "$ROOT/$rel" && "$rel" = "$dir/review.md" && "$dir" = handoff.* &&
   "$dir" != */* && "$dir" != *..* ]] || reject "$path isn't a review.md in a handoff folder under $ROOT"
# find -P never follows symlinks: each component must be a real directory/file we own.
[ "$(find -P "$ROOT/$dir" -prune -type d -user "$UID")" = "$ROOT/$dir" ] ||
  reject "$ROOT/$dir isn't a real directory of yours"
[ "$(find -P "$path" -prune -type f -user "$UID")" = "$path" ] ||
  reject "$path isn't a regular file of yours"
[ "$(awk 'NF { last = $0 } END { print last }' "$path")" = "$MARKER" ] ||
  reject "$path doesn't end with $MARKER (unfinished?)"
recorded="$( { [ "$(find -P "$RUN/reviews.jsonl" -prune -type f -user "$UID" 2>/dev/null)" = "$RUN/reviews.jsonl" ] &&
  tail -n 1 "$RUN/reviews.jsonl" | jq -r '.report // empty'; } 2>/dev/null || true)"
if [ "$recorded" = "$path" ]; then result "$path" "" ""; else result "" "$path" ""; fi
