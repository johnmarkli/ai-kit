#!/usr/bin/env bash
set -euo pipefail

# Installs run-agent.sh as a first-class `run-agent` command for the current user,
# and links pi's run-agent-context extension into the pi agent directory.
#
# Usage:
#   ./scripts/install.sh                 # install as ~/.local/bin/run-agent
#   ./scripts/install.sh --name foo      # install under a custom command name
#   ./scripts/install.sh --bin-dir DIR   # install into a custom (user-writable) dir
#   ./scripts/install.sh --uninstall     # remove the installed symlink (not the pi extension)
#   ./scripts/install.sh --uninstall-pi-extension  # remove the pi extension link, if it's this checkout's

CMD_NAME="run-agent"
BIN_DIR="${HOME}/.local/bin"
UNINSTALL="false"
UNINSTALL_PI_EXT="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)
      [[ -n "${2-}" ]] || { echo "Missing value for --name" >&2; exit 1; }
      CMD_NAME="$2"; shift 2 ;;
    --bin-dir)
      [[ -n "${2-}" ]] || { echo "Missing value for --bin-dir" >&2; exit 1; }
      BIN_DIR="$2"; shift 2 ;;
    --uninstall)
      UNINSTALL="true"; shift ;;
    --uninstall-pi-extension)
      UNINSTALL_PI_EXT="true"; shift ;;
    -h|--help)
      grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)
      echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="$SCRIPT_DIR/run-agent.sh"
LINK="$BIN_DIR/$CMD_NAME"
PI_EXT_TARGET="$(dirname "$SCRIPT_DIR")/extensions/pi/run-agent-context.ts"
PI_EXT_LINK="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/extensions/run-agent-context.ts"

if [[ ! -f "$TARGET" ]]; then
  echo "Cannot find run-agent.sh at: $TARGET" >&2
  exit 1
fi

# The extension link is shared by every alias and checkout, so only an explicit
# request removes it, and only if it's this checkout's.
if [[ "$UNINSTALL_PI_EXT" == "true" ]]; then
  if [[ -L "$PI_EXT_LINK" && "$(readlink "$PI_EXT_LINK")" == "$PI_EXT_TARGET" ]]; then
    rm -f "$PI_EXT_LINK"
    echo "Removed: $PI_EXT_LINK"
  elif [[ -e "$PI_EXT_LINK" || -L "$PI_EXT_LINK" ]]; then
    echo "Left in place (not this checkout's): $PI_EXT_LINK"
  else
    echo "Nothing to remove at: $PI_EXT_LINK"
  fi
  [[ "$UNINSTALL" == "true" ]] || exit 0
fi

if [[ "$UNINSTALL" == "true" ]]; then
  if [[ -L "$LINK" || -e "$LINK" ]]; then
    rm -f "$LINK"
    echo "Removed: $LINK"
  else
    echo "Nothing to remove at: $LINK"
  fi
  exit 0
fi

chmod +x "$TARGET"
mkdir -p "$BIN_DIR"

if [[ -e "$LINK" && ! -L "$LINK" ]]; then
  echo "Refusing to overwrite non-symlink: $LINK" >&2
  echo "Remove it manually or choose another --name / --bin-dir." >&2
  exit 1
fi

ln -sfn "$TARGET" "$LINK"
echo "Installed: $LINK -> $TARGET"

if [[ -e "$PI_EXT_LINK" && ! -L "$PI_EXT_LINK" ]]; then
  echo "Not linking the pi extension over a non-symlink: $PI_EXT_LINK" >&2
else
  mkdir -p "$(dirname "$PI_EXT_LINK")"
  ln -sfn "$PI_EXT_TARGET" "$PI_EXT_LINK"
  echo "Installed: $PI_EXT_LINK -> $PI_EXT_TARGET"
fi

case ":$PATH:" in
  *":$BIN_DIR:"*)
    echo "Ready. Try: $CMD_NAME --list-profiles" ;;
  *)
    echo
    echo "Warning: $BIN_DIR is not on your PATH."
    echo "Add this to your shell profile (~/.zshrc or ~/.bashrc):"
    echo "  export PATH=\"$BIN_DIR:\$PATH\""
    echo "Then restart your shell and run: $CMD_NAME --list-profiles" ;;
esac
