#!/usr/bin/env bash
set -euo pipefail

if [[ -z "${BASH_VERSINFO:-}" || "${BASH_VERSINFO[0]}" -lt 3 ]]; then
  echo "This script requires bash 3+ (found: ${BASH_VERSION:-unknown})." >&2
  exit 1
fi

# Usage examples:
#   ./scripts/run-agent.sh -- "help me fix this"               # defaults to --agent pi
#   ./scripts/run-agent.sh --agent pi --profile go -- "fix failing go tests"
#   ./scripts/run-agent.sh --agent claude --list-profiles
#   ./scripts/run-agent.sh --agent omp --profile ts -- "review this diff"
#
# Add a task-specific file to the profile context (resumes with it, like the profile):
#   ./scripts/run-agent.sh --profile indigo --append-context /tmp/run/context.md -- ""
#
# Pass-through flags to underlying agent:
#   ./scripts/run-agent.sh --agent pi --profile go -- "help" -- --model openai/gpt-4o --print
#
# pi is updated (`pi update --all`: pi + installed packages) before launch.
# Skip with --no-update or RUN_AGENT_NO_UPDATE=1.

AGENT="pi"
PROMPT=""
DRY_RUN="false"
NO_UPDATE="${RUN_AGENT_NO_UPDATE:-}"
LIST_PROFILES="false"
EMIT_CONTEXT=""
EXTRA_CONTEXT=()
PROFILE=""
AGENT_ARGS=()
PROFILE_FILES=()

_VISITING=""
_VISITED=""

_set_contains() {
  local set="$1" key="$2" item
  local IFS=":"
  for item in $set; do
    [[ "$item" == "$key" ]] && return 0
  done
  return 1
}

_set_add() {
  local set="$1" key="$2"
  if [[ -z "$set" ]]; then
    echo "$key"
  else
    echo "$set:$key"
  fi
}

_set_remove() {
  local set="$1" key="$2"
  local result="" item
  local IFS=":"
  for item in $set; do
    [[ "$item" == "$key" ]] && continue
    if [[ -z "$result" ]]; then
      result="$item"
    else
      result="$result:$item"
    fi
  done
  echo "$result"
}

usage() {
  echo "Usage: $(basename "$0") [--agent <pi|claude|omp>] [--profile <name>] [--list-profiles] [--dry-run] [--no-update] [--append-context <file>]... [-- <prompt> [-- <agent flags...>]]" >&2
}

require_value() {
  local opt="$1"
  local val="${2-}"
  if [[ -z "$val" || "$val" == --* ]]; then
    echo "Missing value for $opt" >&2
    usage
    exit 1
  fi
}

resolve_path() {
  local p="$1"
  if command -v realpath >/dev/null 2>&1; then
    realpath "$p"
  else
    echo "$p"
  fi
}

warn_skills_link() {
  local tool_name="$1"
  local skills_link="$2"
  local expected_target="$3"
  local create_hint="$4"

  if [[ ! -e "$skills_link" && ! -L "$skills_link" ]]; then
    mkdir -p "$(dirname "$skills_link")"
    ln -sfn "$expected_target" "$skills_link"
    echo "Info: created $tool_name skills symlink: $skills_link -> $expected_target" >&2
    return
  fi

  if [[ ! -L "$skills_link" ]]; then
    echo "Warning: $skills_link exists but is not a symlink." >&2
    echo "Recommended: $create_hint" >&2
    return
  fi

  local resolved_link_target
  local resolved_expected_target
  resolved_link_target="$(resolve_path "$skills_link")"
  resolved_expected_target="$(resolve_path "$expected_target")"

  if [[ "$resolved_link_target" != "$resolved_expected_target" ]]; then
    echo "Warning: $skills_link points to '$resolved_link_target', expected '$resolved_expected_target'." >&2
    echo "Recommended: $create_hint" >&2
  fi
}

require_yq() {
  if ! command -v yq >/dev/null 2>&1; then
    echo "yq is required to parse profiles YAML (v4 expected)." >&2
    exit 1
  fi
}

list_profiles() {
  local config_file="$1"
  yq -r '.profiles | keys | .[]' "$config_file"
}

profile_exists() {
  local config_file="$1"
  local name="$2"
  NAME="$name" yq -r '.profiles[strenv(NAME)] | type' "$config_file"
}

resolve_profile() {
  local config_file="$1"
  local name="$2"

  if _set_contains "$_VISITED" "$name"; then
    return
  fi

  if _set_contains "$_VISITING" "$name"; then
    echo "Cycle detected in profile inheritance at '$name'" >&2
    exit 1
  fi

  local exists_type
  exists_type="$(profile_exists "$config_file" "$name")"
  if [[ "$exists_type" == "!!null" || "$exists_type" == "null" ]]; then
    echo "Profile '$name' not found" >&2
    exit 1
  fi

  _VISITING="$(_set_add "$_VISITING" "$name")"

  local parent
  parent="$(NAME="$name" yq -r '.profiles[strenv(NAME)].extends // ""' "$config_file")"
  if [[ -n "$parent" ]]; then
    resolve_profile "$config_file" "$parent"
  fi

  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] && PROFILE_FILES+=("$line")
  done < <(NAME="$name" yq -r '.profiles[strenv(NAME)].files[]?' "$config_file")

  _VISITING="$(_set_remove "$_VISITING" "$name")"
  _VISITED="$(_set_add "$_VISITED" "$name")"
}

resolve_profile_files() {
  local config_file="$1"
  local requested_profile="$2"

  local selected_profile
  if [[ -n "$requested_profile" ]]; then
    selected_profile="$requested_profile"
  else
    selected_profile="$(yq -r '.default_profile // ""' "$config_file")"
  fi

  if [[ -z "$selected_profile" ]]; then
    echo "No profile provided and default_profile missing in config" >&2
    exit 1
  fi

  resolve_profile "$config_file" "$selected_profile"
}

# Whether pi will load the run-agent-context extension: it's installed, and the
# agent flags neither turn extensions off nor point pi at another agent directory.
pi_extension_usable() {
  local ext="$PI_AGENT_DIR/extensions/run-agent-context.ts" arg
  if [[ ! -e "$ext" ]]; then
    echo "Note: $ext is missing (run scripts/install.sh); pi sessions won't resume with their context after a terminal restart." >&2
    return 1
  fi
  for arg in "${AGENT_ARGS[@]+"${AGENT_ARGS[@]}"}"; do
    case "$arg" in
      -ne|--no-extensions|--agent-dir|--agent-dir=*) return 1 ;;
    esac
  done
}

# A 16-hex-digit ID for a context file's contents.
context_id() {
  local sum
  if command -v shasum >/dev/null; then sum="$(shasum -a 256 "$1")"
  elif command -v sha256sum >/dev/null; then sum="$(sha256sum "$1")"
  else return 1
  fi
  echo "${sum:0:16}"
}

print_dry_run() {
  local agent_name="$1"
  local skills_link="$2"
  local expected_target="$3"
  shift 3
  local -a cmd=("$@")

  echo "[dry-run] agent: $agent_name"
  echo "[dry-run] profile: ${PROFILE:-<default>}"
  echo "[dry-run] profiles config: $PROFILES_FILE"
  echo "[dry-run] resolved context files:"
  for f in "${RESOLVED_FILES[@]}"; do
    echo "  - $f"
  done
  echo "[dry-run] skills path: $skills_link"
  echo "[dry-run] expected skills target: $expected_target"
  echo "[dry-run] command: ${cmd[*]}"
  echo
  echo "[dry-run] composed context:"
  echo "----------------------------"
  cat "$CTX_FILE"
  echo "----------------------------"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent)
      require_value "$1" "${2-}"
      AGENT="$2"
      shift 2
      ;;
    --profile)
      require_value "$1" "${2-}"
      PROFILE="$2"
      shift 2
      ;;
    --list-profiles)
      LIST_PROFILES="true"
      shift
      ;;
    --dry-run)
      DRY_RUN="true"
      shift
      ;;
    --append-context)
      require_value "$1" "${2-}"
      [[ -f "$2" && -r "$2" ]] || { echo "Context file not readable: $2" >&2; exit 1; }
      EXTRA_CONTEXT+=("$2")
      shift 2
      ;;
    --no-update)
      NO_UPDATE="1"
      shift
      ;;
    --emit-context)
      require_value "$1" "${2-}"
      EMIT_CONTEXT="$2"
      shift 2
      ;;
    --)
      shift
      REMAINING=("$@")
      SPLIT_INDEX=-1
      for i in "${!REMAINING[@]}"; do
        if [[ "${REMAINING[$i]}" == "--" ]]; then
          SPLIT_INDEX=$i
          break
        fi
      done

      if [[ $SPLIT_INDEX -ge 0 ]]; then
        PROMPT_PARTS=("${REMAINING[@]:0:$SPLIT_INDEX}")
        AGENT_ARGS=("${REMAINING[@]:$((SPLIT_INDEX + 1))}")
        PROMPT="${PROMPT_PARTS[*]:-}"
      else
        PROMPT="${REMAINING[*]}"
      fi
      break
      ;;
    *)
      echo "Unknown arg: $1" >&2
      usage
      exit 1
      ;;
  esac
done

# The shell's cwd may have been deleted (e.g. its git worktree was removed). Agents
# crash on startup in that case (getcwd/uv_cwd ENOENT), so fail early with a hint.
if ! pwd -P >/dev/null 2>&1; then
  echo "Error: current directory no longer exists (deleted worktree?)." >&2
  echo "Run \`cd\` into an existing directory (e.g. your repo) and retry." >&2
  exit 1
fi

# Resolve the real script path, following symlinks (e.g. when installed on PATH).
SCRIPT_SOURCE="${BASH_SOURCE[0]}"
while [[ -L "$SCRIPT_SOURCE" ]]; do
  LINK_TARGET="$(readlink "$SCRIPT_SOURCE")"
  if [[ "$LINK_TARGET" == /* ]]; then
    SCRIPT_SOURCE="$LINK_TARGET"
  else
    SCRIPT_SOURCE="$(cd "$(dirname "$SCRIPT_SOURCE")" && pwd)/$LINK_TARGET"
  fi
done
ROOT_DIR="$(cd "$(dirname "$SCRIPT_SOURCE")/.." && pwd)"
ALL_SKILLS_DIR="$ROOT_DIR/skills"
PROFILES_FILE="$ROOT_DIR/agents/profiles.yaml"

if [[ ! -f "$PROFILES_FILE" ]]; then
  echo "Missing profiles config: $PROFILES_FILE" >&2
  exit 1
fi

require_yq

if [[ "$LIST_PROFILES" == "true" ]]; then
  list_profiles "$PROFILES_FILE"
  exit 0
fi

resolve_profile_files "$PROFILES_FILE" "$PROFILE"

_SEEN=""
RESOLVED_FILES=()
for f in "${PROFILE_FILES[@]}"; do
  [[ -n "$f" ]] || continue
  abs="$ROOT_DIR/$f"
  if [[ ! -f "$abs" ]]; then
    echo "Context file not found: $f (resolved: $abs)" >&2
    exit 1
  fi
  if _set_contains "$_SEEN" "$f"; then
    continue
  fi
  _SEEN="$(_set_add "$_SEEN" "$f")"
  RESOLVED_FILES+=("$f")
done

if [[ ${#RESOLVED_FILES[@]} -eq 0 ]]; then
  echo "No context files resolved. Check profile settings." >&2
  exit 1
fi

CTX_FILE="$(mktemp /tmp/agent-context.XXXXXX)"
trap 'rm -f "$CTX_FILE"' EXIT

{
  echo "# Runtime Agent Context"
  echo
  for rel in "${RESOLVED_FILES[@]}"; do
    echo "## Source: $rel"
    cat "$ROOT_DIR/$rel"
    echo
  done
  for f in ${EXTRA_CONTEXT[@]+"${EXTRA_CONTEXT[@]}"}; do
    echo "## Source: $f"
    cat < "$f"  # not `cat "$f"`: a file named "-" would read stdin
    echo
  done
} > "$CTX_FILE"

# Write the composed context to a persistent path and exit (for external launchers,
# e.g. `pi --append-system-prompt <path>`).
if [[ -n "$EMIT_CONTEXT" ]]; then
  mkdir -p "$(dirname "$EMIT_CONTEXT")"
  cp "$CTX_FILE" "$EMIT_CONTEXT"
  echo "$EMIT_CONTEXT"
  exit 0
fi

case "$AGENT" in
  pi)
    PI_AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
    PI_SKILLS_LINK="$PI_AGENT_DIR/skills"
    PI_CREATE_HINT="mkdir -p \"$PI_AGENT_DIR\" && ln -sfn \"$ALL_SKILLS_DIR\" \"$PI_SKILLS_LINK\""

    warn_skills_link "Pi" "$PI_SKILLS_LINK" "$ALL_SKILLS_DIR" "$PI_CREATE_HINT"

    # The context goes by reference, never contents, so the profile text stays out of
    # argv where `pkill -f <word>` could match it. With the run-agent-context extension
    # (see README), it's an ID in the environment, so a terminal can resume the session;
    # otherwise it's the temp file via --append-system-prompt, which can't be resumed.
    PI_CTX_ID=""
    if pi_extension_usable; then
      PI_CTX_ID="$(context_id "$CTX_FILE")" || echo "Note: no shasum or sha256sum; using --append-system-prompt." >&2
    fi
    if [[ -n "$PI_CTX_ID" ]]; then
      # Fixed, not $XDG_STATE_HOME: the extension must find it after a restart.
      PI_CTX_FILE="$HOME/.local/state/run-agent/context-$PI_CTX_ID.md"
      CMD=(env "RUN_AGENT_CONTEXT_ID=$PI_CTX_ID" pi)
    else
      CMD=(pi --append-system-prompt "$CTX_FILE")
    fi
    [[ ${#AGENT_ARGS[@]} -gt 0 ]] && CMD+=("${AGENT_ARGS[@]}")
    [[ -n "$PROMPT" ]] && CMD+=("$PROMPT")

    if [[ "$DRY_RUN" == "true" ]]; then
      print_dry_run "pi" "$PI_SKILLS_LINK" "$ALL_SKILLS_DIR" "${CMD[@]}"
      exit 0
    fi

    # Update pi + installed packages before launch; never block launch on failure
    # (e.g. offline).
    if [[ -z "$NO_UPDATE" ]]; then
      echo "Updating pi + extensions (skip with --no-update)..." >&2
      pi update --all >&2 || echo "Warning: pi update failed; launching anyway." >&2
    fi

    # Kept, private, and named by its contents (one file per distinct context).
    if [[ -n "$PI_CTX_ID" && ! -f "$PI_CTX_FILE" ]]; then
      (umask 077; mkdir -p "$(dirname "$PI_CTX_FILE")" &&
        cp "$CTX_FILE" "$PI_CTX_FILE.$$" && mv "$PI_CTX_FILE.$$" "$PI_CTX_FILE")
    fi

    "${CMD[@]}"
    ;;

  claude)
    CLAUDE_SKILLS_LINK="$HOME/.claude/skills"
    CLAUDE_CREATE_HINT="mkdir -p ~/.claude && ln -sfn \"$ALL_SKILLS_DIR\" ~/.claude/skills"

    warn_skills_link "Claude" "$CLAUDE_SKILLS_LINK" "$ALL_SKILLS_DIR" "$CLAUDE_CREATE_HINT"

    CMD=(claude --append-system-prompt "$(<"$CTX_FILE")")
    [[ ${#AGENT_ARGS[@]} -gt 0 ]] && CMD+=("${AGENT_ARGS[@]}")
    [[ -n "$PROMPT" ]] && CMD+=("$PROMPT")

    if [[ "$DRY_RUN" == "true" ]]; then
      print_dry_run "claude" "$CLAUDE_SKILLS_LINK" "$ALL_SKILLS_DIR" "${CMD[@]}"
      exit 0
    fi

    "${CMD[@]}"
    ;;

  omp)
    OMP_AGENT_DIR="${OMP_CODING_AGENT_DIR:-$HOME/.omp/agent}"
    OMP_SKILLS_LINK="$OMP_AGENT_DIR/skills"
    OMP_CREATE_HINT="mkdir -p \"$OMP_AGENT_DIR\" && ln -sfn \"$ALL_SKILLS_DIR\" \"$OMP_SKILLS_LINK\""

    warn_skills_link "Omp" "$OMP_SKILLS_LINK" "$ALL_SKILLS_DIR" "$OMP_CREATE_HINT"

    CMD=(omp --append-system-prompt "$(<"$CTX_FILE")")
    [[ ${#AGENT_ARGS[@]} -gt 0 ]] && CMD+=("${AGENT_ARGS[@]}")
    [[ -n "$PROMPT" ]] && CMD+=("$PROMPT")

    if [[ "$DRY_RUN" == "true" ]]; then
      print_dry_run "omp" "$OMP_SKILLS_LINK" "$ALL_SKILLS_DIR" "${CMD[@]}"
      exit 0
    fi

    "${CMD[@]}"
    ;;

  *)
    echo "Unsupported agent: $AGENT (expected: pi|claude|omp)" >&2
    exit 1
    ;;
esac
