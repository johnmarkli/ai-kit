#!/usr/bin/env bash
# Launch only. The calling agent submits the review prompt and waits explicitly.
#   start-review.sh --prompt-file F --context-file F [--fork auto|always|never]
# --fork: the reviewer starts as a fork of the parent pi conversation (it knows the
# intent), or fresh with only the prompt and context files. auto (default) forks only
# a conversation under FORK_MAX_BYTES: a fork of a long, multi-topic session can start
# over the model's context window, and compaction can then fail outright.
set -euo pipefail
FORK_MAX_BYTES=400000  # ~100k tokens of pi session JSONL (~4 bytes per token)

die() { echo "start-review: $*" >&2; exit 1; }
PROMPT_FILE=""
CONTEXT_FILE=""
FORK=auto
while [[ $# -gt 0 ]]; do
  case "$1" in
    --prompt-file|--context-file|--fork)
      [[ -n "${2:-}" ]] || die "missing value for $1"
      case "$1" in
        --prompt-file) PROMPT_FILE="$2" ;;
        --context-file) CONTEXT_FILE="$2" ;;
        --fork) FORK="$2" ;;
      esac
      shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MUX="$SCRIPT_DIR/../../_shared/agent-mux.sh"
BACKEND="$(bash "$MUX" backend)" || die "not running inside herdr or Rex"
PARENT="$(bash "$MUX" self)" || die "cannot identify the current pane"
case "$FORK" in auto|always|never) ;; *) die "--fork must be auto, always or never" ;; esac
if [[ "$FORK" != never ]]; then
  [[ -n "${PI_SESSION_FILE:-}" && -r "$PI_SESSION_FILE" && -s "$PI_SESSION_FILE" ]] ||
    die "PI_SESSION_FILE must identify the current persistent pi session; never guess with --continue (or pass --fork never)"
fi
if [[ "$FORK" = auto ]]; then
  if (( $(wc -c < "$PI_SESSION_FILE") <= FORK_MAX_BYTES )); then FORK=always; else FORK=never; fi
fi
[[ -s "$PROMPT_FILE" && -r "$PROMPT_FILE" ]] || die "readable --prompt-file is required"
[[ -s "$CONTEXT_FILE" && -r "$CONTEXT_FILE" ]] || die "readable --context-file is required"
for cmd in "$BACKEND" pi jq run-agent; do
  command -v "$cmd" >/dev/null || die "$cmd not on PATH"
done
models="$(pi --list-models gpt-6.2-sol)"
awk '$1 == "openai" && $2 == "gpt-6.2-sol" { found=1 } END { exit !found }' <<<"$models" ||
  die "openai/gpt-6.2-sol is unavailable; no fallback model will be selected"

# Never fork a file that the parent can still append to during reviewer startup.
# Keep snapshots private: they contain conversation history and runtime instructions.
umask 077
TEMP_ROOT="$(bash "$SCRIPT_DIR/private-temp-root.sh")"
RUN_DIR="$(mktemp -d "$TEMP_ROOT/run.XXXXXXXX")"
PANE=""
on_exit() {
  local status=$?
  if [[ $status -ne 0 ]]; then
    echo "run_dir=$RUN_DIR" >&2
    [[ -z "$PANE" ]] || echo "reviewer pane=$PANE; inspect before retrying; left open for recovery" >&2
  fi
}
trap on_exit EXIT
[[ "$FORK" = never ]] || cp -- "$PI_SESSION_FILE" "$RUN_DIR/parent.jsonl"
cp -- "$PROMPT_FILE" "$RUN_DIR/prompt.md"
cp -- "$CONTEXT_FILE" "$RUN_DIR/context.md"

# run-agent's first -- introduces the prompt; the second introduces native flags.
# Skip wrapper updates so startup doesn't change installed packages mid-review.
# The reviewer context joins the profile context rather than pi's
# --append-system-prompt, which pi repeats in the resume command it reports and Rex
# then refuses to resume (flags_differ); --model and --fork aren't repeated.
CMD=(run-agent --profile indigo --agent pi --no-update --append-context "$RUN_DIR/context.md" -- "" --)
[[ "$FORK" = never ]] || CMD+=(--fork "$RUN_DIR/parent.jsonl")
CMD+=(--model openai/gpt-6.2-sol)
# The pane label is the reviewer's identity for reuse (find-reviewer.sh): it survives
# restarts inside the pane and disappears with it. It links back to this run dir,
# whose reviewer.json records pane, backend, workspace and cwd (Rex doesn't report a
# pane's cwd). It's applied before anything runs in the pane.
LABEL="review-and-plan ${RUN_DIR##*/run.}"
# Opens left of this pane without stealing focus; prints the pane id even if the
# launch itself then fails, so the trap can report it.
PANE="$(bash "$MUX" split-left --cwd "$PWD" --label "$LABEL" -- "${CMD[@]}")"
WS="$(bash "$MUX" workspace 2>/dev/null || true)"
jq -n --arg pane "$PANE" --arg parent "$PARENT" --arg ws "$WS" --arg backend "$BACKEND" \
  --arg cwd "$PWD" --arg label "$LABEL" \
  '{pane_id:$pane, parent_pane_id:$parent, workspace_id:$ws, backend:$backend, cwd:$cwd,
    label:$label, model:"openai/gpt-6.2-sol", created_at:(now | todate)}' > "$RUN_DIR/reviewer.json"

# Launch acknowledges queuing, not agent readiness; the caller must check it.
jq -n --arg pane "$PANE" --arg parent "$PARENT" --arg backend "$BACKEND" \
  --arg dir "$RUN_DIR" --arg cwd "$PWD" --arg label "$LABEL" --arg fork "$FORK" \
  '{pane_id:$pane, parent_pane_id:$parent, backend:$backend, label:$label, agent:"pi", profile:"indigo", cwd:$cwd,
    launch_status:"queued", model:"openai/gpt-6.2-sol", run_dir:$dir, forked:($fork == "always"),
    prompt_file:($dir + "/prompt.md")}'
