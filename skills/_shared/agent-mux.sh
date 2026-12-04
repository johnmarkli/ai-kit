#!/usr/bin/env bash
# agent-mux — one interface for driving agent panes under herdr or Rex.
#
# Skills call this instead of `herdr`/`rex` directly. The herdr backend issues the
# same commands the skills used before; the Rex backend maps them onto the rex CLI.
#
# Usage:
#   agent-mux.sh backend                        # print herdr | rex (fails outside both)
#   agent-mux.sh self                           # current pane id
#   agent-mux.sh split-left --cwd DIR -- CMD... # new pane left of self, no focus change,
#                                               # runs CMD in a shell; prints new pane id
#   agent-mux.sh new-session --label L --cwd DIR [--focus] -- CMD...
#                                               # Rex only: new session running CMD;
#                                               # prints {workspace_id, pane_id} JSON
#   agent-mux.sh run PANE CMDLINE               # type CMDLINE + Enter into PANE's shell
#   agent-mux.sh read PANE [--lines N]          # recent unwrapped output (default 600)
#   agent-mux.sh status PANE                    # idle|working|blocked|done|unknown|gone
#   agent-mux.sh wait PANE [--timeout MS]       # until not working; prints final status
#   agent-mux.sh prompt PANE FILE [--wait MS]   # submit FILE's text as one prompt
#   agent-mux.sh keys PANE KEY...               # press keys (e.g. down enter)
#   agent-mux.sh peers                          # other agent panes in this workspace (JSON)
#
# Rex has no agent detection, so its status is read from pi's screen:
# a "Working" indicator = working, a selection dialog = blocked, pi's editor = idle.
set -euo pipefail

die() { echo "agent-mux: $*" >&2; exit 1; }

backend() {
  # herdr wins when nested: HERDR_PANE_ID is the innermost pane.
  if [[ "${HERDR_ENV:-}" = 1 ]]; then echo herdr
  elif [[ -n "${REX_BLOCK:-}" ]]; then echo rex
  else return 1; fi
}

BACKEND="$(backend)" || die "not running inside herdr (HERDR_ENV=1) or Rex (REX_BLOCK)"
command -v "$BACKEND" >/dev/null || die "$BACKEND not on PATH"
command -v jq >/dev/null || die "jq not on PATH"

self_pane() {
  case "$BACKEND" in
    herdr) [[ -n "${HERDR_PANE_ID:-}" ]] || die "HERDR_PANE_ID is required"; echo "$HERDR_PANE_ID" ;;
    rex) echo "$REX_BLOCK" ;;
  esac
}

# A full Rex block id also names its session, so target both to reach any session.
rexb() { local b="$1"; shift; rex "$@" -s "$b" -b "$b"; }

# Rex starts commands directly; wrap so the pane drops to a shell afterwards (like
# typing into herdr's shell). Prints the wrapper argv, one per line.
shell_wrap() {
  local sh="${SHELL:-/bin/bash}" cmd
  printf -v cmd '%q ' "$@"
  printf '%s\n' "$sh" -ic "$cmd; exec $sh -il"
}

rex_screen() { rexb "$1" capture --unwrap --trim 2>/dev/null; }

rex_status() {
  local screen tail
  screen="$(rex_screen "$1")" || { echo gone; return; }
  tail="$(grep -v '^[[:space:]]*$' <<<"$screen" | tail -n 30)"
  # pi shows "Working... (esc to interrupt)", or "── ⠼ Working ──" in the editor border.
  if grep -qE 'to interrupt\)|─.{0,4}Working' <<<"$tail"; then echo working
  elif grep -qiE '↑↓ navigate|enter (to )?select|esc(ape)?/ctrl\+c (to )?cancel|trust (this|project)' \
       <<<"$tail"; then echo blocked
  elif grep -qE '^[[:space:]]*─{10,}[[:space:]]*$' <<<"$tail"; then echo idle
  else echo unknown; fi
}

cmd_status() {
  local pane="$1"
  case "$BACKEND" in
    herdr) herdr agent get "$pane" | jq -r '.result.agent.agent_status // "unknown"' ;;
    rex) rex_status "$pane" ;;
  esac
}

cmd_wait() {
  local pane="$1" timeout_ms="${2:-120000}"
  case "$BACKEND" in
    herdr)
      herdr agent wait "$pane" --timeout "$timeout_ms" >/dev/null || true
      cmd_status "$pane" ;;
    rex)
      local deadline=$(( $(date +%s) + timeout_ms / 1000 )) s
      while :; do
        s="$(rex_status "$pane")"
        [[ "$s" = working ]] || { echo "$s"; return 0; }
        (( $(date +%s) < deadline )) || { echo working; return 124; }
        sleep 2
      done ;;
  esac
}

sub="${1:-}"; [[ $# -gt 0 ]] && shift
case "$sub" in
  backend) echo "$BACKEND" ;;
  self) self_pane ;;

  split-left)
    cwd="$PWD"
    while [[ $# -gt 0 && "$1" != -- ]]; do
      case "$1" in --cwd) cwd="$2"; shift 2 ;; *) die "split-left: unknown argument: $1" ;; esac
    done
    [[ "${1:-}" = -- ]] && shift
    [[ $# -gt 0 ]] || die "split-left: command required after --"
    parent="$(self_pane)"
    case "$BACKEND" in
      herdr)
        split="$(herdr pane split --pane "$parent" --direction right --cwd "$cwd" --no-focus)"
        pane="$(jq -er '.result.pane.pane_id' <<<"$split")"
        # Herdr supports only right/down splits. Swap identities to put the new pane left.
        herdr pane swap --source-pane "$parent" --target-pane "$pane" >/dev/null
        printf -v line '%q ' "$@"
        echo "$pane"
        herdr pane run "$pane" "$line" >/dev/null || die "pane run failed for $pane" ;;
      rex)
        wrapped=(); while IFS= read -r a; do wrapped+=("$a"); done < <(shell_wrap "$@")
        out="$(rexb "$parent" split --split=left --focus=false -c "$cwd" --json --shell=none -- "${wrapped[@]}")"
        jq -er --arg p "$parent" '[.block_ids[] | select(. != $p)][0]' <<<"$out" ;;
    esac ;;

  new-session)
    [[ "$BACKEND" = rex ]] || die "new-session: herdr callers create workspaces with 'herdr worktree create'"
    label="" cwd="$PWD" focus=0
    while [[ $# -gt 0 && "$1" != -- ]]; do
      case "$1" in
        --label) label="$2"; shift 2 ;;
        --cwd) cwd="$2"; shift 2 ;;
        --focus) focus=1; shift ;;
        *) die "new-session: unknown argument: $1" ;;
      esac
    done
    [[ "${1:-}" = -- ]] && shift
    [[ -n "$label" && $# -gt 0 ]] || die "new-session: --label and a command are required"
    wrapped=(); while IFS= read -r a; do wrapped+=("$a"); done < <(shell_wrap "$@")
    out="$(rex new "$label" -c "$cwd" --json --shell=none -- "${wrapped[@]}")"
    sid="$(jq -er '.session_id' <<<"$out")"
    pane="$(jq -er '.initial_windows[0].block_ids[0]' <<<"$out")"
    if [[ $focus = 1 ]]; then
      rex do session.select session_id="$sid" >/dev/null 2>&1 ||
        echo "agent-mux: could not focus $sid (Rex Remote Control off?)" >&2
    fi
    jq -n --arg ws "$sid" --arg pane "$pane" '{workspace_id:$ws, pane_id:$pane}' ;;

  run)
    [[ $# -eq 2 ]] || die "run: PANE CMDLINE required"
    case "$BACKEND" in
      herdr) herdr pane run "$1" "$2" >/dev/null ;;
      rex) rexb "$1" send "$2" && rexb "$1" send-key enter ;;
    esac ;;

  read)
    pane="${1:?read: PANE required}"; shift; lines=600
    [[ "${1:-}" = --lines ]] && lines="$2"
    case "$BACKEND" in
      herdr) herdr agent read "$pane" --source recent-unwrapped --lines "$lines" 2>/dev/null ||
             herdr pane read "$pane" --source recent-unwrapped --lines "$lines" ;;
      rex) rex_screen "$pane" | tail -n "$lines" ;;
    esac ;;

  status) cmd_status "${1:?status: PANE required}" ;;

  wait)
    pane="${1:?wait: PANE required}"; shift; t=120000
    [[ "${1:-}" = --timeout ]] && t="$2"
    cmd_wait "$pane" "$t" ;;

  prompt)
    pane="${1:?prompt: PANE required}" file="${2:?prompt: FILE required}"; shift 2
    [[ -s "$file" && -r "$file" ]] || die "prompt: unreadable or empty file: $file"
    wait_ms=""
    [[ "${1:-}" = --wait ]] && wait_ms="$2"
    case "$BACKEND" in
      herdr)
        if [[ -n "$wait_ms" ]]; then
          herdr agent prompt "$pane" "$(<"$file")" --wait --timeout "$wait_ms" >/dev/null || true
          cmd_status "$pane"
        else
          herdr agent prompt "$pane" "$(<"$file")" >/dev/null
        fi ;;
      rex)
        # Bracketed paste keeps newlines inside one prompt instead of submitting early.
        { printf '\033[200~'; cat -- "$file"; printf '\033[201~'; } | rexb "$pane" send
        sleep 0.5
        rexb "$pane" send-key enter
        if [[ -n "$wait_ms" ]]; then
          # Give the agent up to 20s to pick the prompt up; very fast replies may
          # finish before "working" is ever visible, which is also fine.
          for _ in $(seq 1 10); do
            [[ "$(rex_status "$pane")" = idle ]] || break
            sleep 2
          done
          cmd_wait "$pane" "$wait_ms"
        fi ;;
    esac ;;

  keys)
    pane="${1:?keys: PANE required}"; shift
    [[ $# -gt 0 ]] || die "keys: at least one KEY required"
    case "$BACKEND" in
      herdr) herdr pane send-keys "$pane" "$@" >/dev/null ;;
      rex) for k in "$@"; do rexb "$pane" send-key "$k"; done ;;
    esac ;;

  peers)
    me="$(self_pane)"
    case "$BACKEND" in
      herdr)
        ws="${HERDR_WORKSPACE_ID:?HERDR_WORKSPACE_ID unset}"
        herdr agent list | jq -c --arg ws "$ws" --arg self "$me" \
          '[.result.agents[] | select(.workspace_id == $ws and .pane_id != $self)
            | {pane_id, agent, agent_status, cwd}]' ;;
      rex)
        # Rex reports neither cwd nor agent kind; treat panes showing pi's UI as agents.
        for b in $(rex block ls --json -s "$me" |
                   jq -r --arg self "$me" '.blocks[] | select(.block_id != $self
                     and (.creator_name == "com.superlogical.terminal")) | .block_id'); do
          s="$(rex_status "$b")"
          [[ "$s" = unknown || "$s" = gone ]] && continue
          jq -nc --arg p "$b" --arg s "$s" '{pane_id:$p, agent:"pi", agent_status:$s, cwd:null}'
        done | jq -sc '.' ;;
    esac ;;

  ""|-h|--help) sed -n '2,25p' "$0" ;;
  *) die "unknown command: $sub" ;;
esac
