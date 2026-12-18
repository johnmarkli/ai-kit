#!/usr/bin/env bash
# report-handoff — find the report a review-and-plan reviewer wrote, from its pane's
# output, and check it's safe and complete to read.
#
# Usage: report-handoff.sh <pane-output-file> [<review-root>]
#
# The reviewer ends with a short summary that starts "Report: <path>". Pane text is
# untrusted (the prompt itself, echoed, has such a line), so the last one counts and
# its path is accepted only if: the review root (default /tmp/review-and-plan-$UID)
# is ours and private; the path is exactly <root>/handoff.*/review.md with no symlink
# in it; the file is a regular file we own; and its last line is the completion
# marker. Prints JSON {report_file, report_problem}: report_file is set only when all
# checks pass; report_problem explains a rejected "Report:" line. Never prints the
# report itself.
set -euo pipefail

OUT="${1:?usage: report-handoff.sh <pane-output-file> [<review-root>]}"
ROOT="${2:-/tmp/review-and-plan-$UID}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MARKER=REVIEW_AND_PLAN_COMPLETE

result() { jq -nc --arg f "$1" --arg p "$2" \
  '{report_file: (if $f == "" then null else $f end), report_problem: (if $p == "" then null else $p end)}'; }
reject() { result "" "$1"; exit 0; }

path="$(sed -nE 's/^[[:space:]]*Report:[[:space:]]+(\/[^[:space:]]+)[[:space:]]*$/\1/p' "$OUT" | tail -n 1)"
[ -n "$path" ] || { result "" ""; exit 0; }

# Validate the root without creating it: no review folder means no report.
[ -d "$ROOT" ] || reject "no review folder $ROOT"
ROOT="$(bash "$SCRIPT_DIR/../../review-and-plan/scripts/private-temp-root.sh" "$ROOT" 2>/dev/null)" ||
  reject "review folder $ROOT isn't private and yours"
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
result "$path" ""
