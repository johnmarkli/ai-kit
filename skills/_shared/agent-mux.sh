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
#   agent-mux.sh new-session --label L --cwd DIR [--worktree WT] [--focus] -- CMD...
#   agent-mux.sh new-tab --session S --label L --cwd DIR [--worktree WT] [--focus] -- CMD...
#                                               # Rex only: new session (or tab in session
#                                               # S) named L running CMD; with --worktree,
#                                               # records the tab as WT's task tab and only
#                                               # then starts CMD (refused: CMD never runs,
#                                               # exit 1). Prints
#                                               # {workspace_id, window_id, pane_id, recorded}
#   agent-mux.sh run PANE CMDLINE               # type CMDLINE + Enter into PANE's shell
#   agent-mux.sh read PANE [--lines N]          # recent unwrapped output (default 600)
#   agent-mux.sh status PANE                    # idle|working|blocked|done|unknown|gone
#                                               # (Rex: remote = pane on another host)
#   agent-mux.sh wait PANE [--timeout MS]       # until not working; prints final status
#   agent-mux.sh prompt PANE FILE [--wait MS]   # submit FILE's text as one prompt
#   agent-mux.sh keys PANE KEY...               # press keys (e.g. down enter)
#   agent-mux.sh peers                          # other agent panes in this workspace (JSON)
#   agent-mux.sh panes [WORKSPACE]              # all panes incl. labels (JSON)
#   agent-mux.sh label PANE TEXT                # set a pane's label
#   agent-mux.sh workspace                      # current workspace / Rex session id
#   agent-mux.sh tab                            # Rex only: current tab (window) id
#   agent-mux.sh worktree-users WT [--self PID] [--tree PID]...
#                                               # processes working in WT (JSON), from the OS
#   agent-mux.sh retire-tab W                   # Rex only: close a task's old tab (locked)
#   agent-mux.sh tab-session WINDOW             # Rex only: session holding that tab
#                                               # (exit 1: no such tab; 2: can't tell)
#   agent-mux.sh close-workspace WORKSPACE      # close a herdr workspace, or a Rex tab
#                                               # (window:… id; Rex sessions are never closed)
#   agent-mux.sh register-session SESSION WORKTREE --window W [--unused PID] |
#                register-session W (--closing | --removed) |
#                session-record (W | --worktree WT) | unregister-session W
#                                               # Rex only: task tab -> worktree+branch records
#                                               # (registering drops records of finished
#                                               # closes on this server: marked removed,
#                                               # worktree and tab gone)
#
# WORKSPACE for panes may be a Rex window id: only that tab's panes are listed.
#
# Rex has no agent detection. A pane counts as pi only while its terminal title
# starts with "π" and the process that set that title is still running; pi's live
# UI at the bottom of the screen then gives working / blocked (dialog) / idle.
# Anything else is "unknown". `prompt` only types into an empty pi editor.
#
# Known limits (Rex only; best effort, fails safe by refusing when unsure):
# - Check-then-send isn't atomic: pi may exit or open a dialog between steps.
# - Before Enter, the editor must show the paste (pi's "[paste #" placeholder, the
#   prompt's last line as the editor's bottom line, or its first 20 characters).
#   A dialog repeating that text right after the paste could still get the Enter;
#   a last line that wraps oddly (wide/CJK text, deep indent) is refused instead.
# - A draft ending in a divider exactly as wide as the editor, or a labelled one
#   ("── notes ──"), can look like an empty editor.
# - Relies on pi's title, editor borders, Working indicator and dialog key help;
#   if pi changes them, status degrades to "unknown" and `prompt` refuses.
# - Rex's capture can lose scrollback after pi redraws (e.g. after compaction), so
#   long reports should be written to a file rather than read from the screen.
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

# rexb BLOCK SUBCOMMAND ARGS...: a full Rex block id also names its session, so
# target both to reach any session. The flags go right after the subcommand so they
# never land after a "--" that starts a launched command.
rexb() { local b="$1" sub="$2"; shift 2; rex "$sub" -s "$b" -b "$b" "$@"; }

# Rex options + command for a new terminal that runs CMD with its argv intact, then
# drops to an interactive shell (like typing into herdr's shell). --interactive gives
# CMD the same environment as that shell, including ~/.zshrc.
rex_launch() {
  REX_LAUNCH=(--interactive -- bash -c '"$@"; exec "${SHELL:-/bin/bash}" -il' agent-mux "$@")
}

# Like rex_launch, but CMD starts only once the launcher creates GATE/ok (the tab was
# recorded for its worktree). GATE/no, or no answer within 30s, leaves just a shell, so
# a tab whose record was refused never runs an agent outside cleanup's checks.
rex_launch_gated() {
  local gate="$1"; shift
  REX_LAUNCH=(--interactive -- bash -c '
g=$1; shift; go=
echo $$ > "$g/pid"
for _ in $(seq 1 300); do
  if [ -e "$g/ok" ]; then go=1; break; fi
  [ -e "$g/no" ] && break
  sleep 0.1
done
rm -rf "$g"
if [ -n "$go" ]; then "$@"
else echo "agent-mux: not started: this tab was not recorded for its worktree (see the launcher output)" >&2; fi
exec "${SHELL:-/bin/bash}" -il' agent-mux "$gate" "$@")
}

rex_screen() { rexb "$1" capture --unwrap --trim 2>/dev/null; }

# "<session>\t<window>" for every Rex tab; fails unless every session's tabs were listed
# (an unreachable server or session must not look like "tab gone").
rex_all_windows() {
  local sessions s
  sessions="$(rex ls --json 2>/dev/null |
              jq -r 'if (.sessions | type) == "array" then .sessions[].session_id
                     else error("no session list") end')" || return 1
  for s in $sessions; do
    rex window ls -s "$s" --json 2>/dev/null |
      jq -r --arg s "$s" 'if (.windows | type) == "array" then .windows[] | "\($s)\t\(.window_id)"
                          else error("no window list") end' || return 1
  done
}

# Session that currently holds a Rex window (tab). Rex resolves a bare window id only
# inside the caller's session, and tabs can move (rex window move --to), so search all.
# Returns 1 if the tab is in no session, 2 if the tabs couldn't all be listed.
rex_window_session() {
  local all
  all="$(rex_all_windows)" || return 2
  awk -F'\t' -v w="$1" '$2 == w { print $1; found = 1; exit } END { exit !found }' <<<"$all"
}

# Is pi in the foreground? pi titles the terminal "π - …"; shells may not reset the
# title when pi exits, so the title's owner (Rex reports the process-group leader)
# must still run and must not have become a bare interactive shell, e.g. a launch
# wrapper that exec'd "$SHELL -il" under the same pid.
rex_pi_running() {
  local info title pid stat args
  info="$(rexb "$1" do com.superlogical.terminal.title --json 2>/dev/null)" || return 1
  title="$(jq -r '.title // ""' <<<"$info")"
  pid="$(jq -r '.owner.pid // empty' <<<"$info")"
  [[ "$title" == π* && -n "$pid" ]] || return 1
  # A zombie keeps its pid (and ps entry) until reaped: it isn't running anything.
  stat="$(ps -o stat= -p "$pid" 2>/dev/null)" || return 1
  [[ "${stat#"${stat%%[![:space:]]*}"}" != Z* ]] || return 1
  args="$(ps -o args= -p "$pid" 2>/dev/null)" || return 1
  ! grep -qE '^-?([^ ]*/)?(zsh|bash|fish|sh|dash|ksh|tcsh)( --?[A-Za-z][A-Za-z-]*)*[[:space:]]*$' <<<"$args"
}

# pi's live UI sits at the very bottom: an upper editor border (labelled
# "── ⠼ Working ──" while busy, or with a "Working... (esc to interrupt)" line just
# above it), the editor or a dialog, a lower border, then a short footer. Only those
# positions are inspected, never transcript text. (─) is grouped so repetition works
# byte-wise in non-UTF-8 locales too.
is_border() { grep -qE '^[[:space:]]*(─){2,}(.*(─){2,})?[[:space:]]*$' <<<"$1"; }

# The editor's upper border: same width as the lower one (pi draws both across the
# editor), or labelled ("── ⠼ Working ──"). A shorter or longer plain divider is
# just text, e.g. the last line of a draft. Comparing with whitespace removed and
# testing "plain" by stripping ─ bytes works the same in any locale.
is_upper_border() {
  local line="$1" lower="$2"
  is_border "$line" || return 1
  [[ -n "${line//[─[:space:]]/}" ]] && return 0
  [[ "${line//[[:space:]]/}" = "${lower//[[:space:]]/}" ]]
}

# stdin: screen text; prints working | blocked | idle | draft | editor | unknown.
#   idle   = empty editor (borders adjacent once blank lines are dropped)
#   draft  = idle with unsent text in the editor (status reports it as idle)
#   editor = (editor-only mode) pi's editor framed by both borders and showing the
#            paste: "[paste #…]" or NEEDLE between them
# With "editor-only NEEDLE", used after pasting: the editor holds our own text, so
# it isn't read as a dialog; instead the paste itself must be visible in the editor.
rex_ui_state() {
  local lines=() l n i lower=-1 upper=-1 mode="${1:-}" needle="${2:-}"
  while IFS= read -r l; do [[ "$l" =~ ^[[:space:]]*$ ]] || lines+=("$l"); done
  n=${#lines[@]}
  # The lower border is followed only by pi's footer (a few lines).
  for (( i = n - 1; i >= 0 && i >= n - 5; i-- )); do
    if is_border "${lines[i]}"; then lower=$i; break; fi
  done
  (( lower > 0 )) || { echo unknown; return; }
  # The upper border may sit far above a long draft, so search the whole screen.
  for (( i = lower - 1; i >= 0; i-- )); do
    if is_upper_border "${lines[i]}" "${lines[lower]}"; then upper=$i; break; fi
  done
  if [[ "$mode" = editor-only ]]; then
    if (( upper >= 0 )); then
      # A short last line could match unrelated text ("y" in "Continue in /y"), so it
      # must be the editor's whole bottom line; longer ones match as a substring.
      local bottom="${lines[lower-1]}"
      bottom="${bottom#"${bottom%%[![:space:]]*}"}"; bottom="${bottom%"${bottom##*[![:space:]]}"}"
      if (( ${#needle} < 8 )) && [[ -n "$needle" && "$bottom" = "$needle" ]]; then
        echo editor; return
      fi
      for (( i = upper + 1; i < lower; i++ )); do
        if [[ "${lines[i]}" == *"[paste #"* ||
              ( ${#needle} -ge 8 && "${lines[i]}" == *"$needle"* ) ]]; then
          echo editor; return
        fi
      done
    fi
    echo unknown; return
  fi
  # A dialog replaces the editor; its key help sits directly above the lower border.
  if grep -qiE '↑↓ navigate|enter (to )?select|esc(ape)?/ctrl\+c (to )?cancel' <<<"${lines[lower-1]}"; then
    echo blocked; return
  fi
  (( upper >= 0 )) || { echo unknown; return; }
  if grep -q 'Working' <<<"${lines[upper]}" ||
     { (( upper > 0 )) && grep -qE \
         '^[[:space:]]*([^[:space:]]+[[:space:]]+)?Working\.\.\.[[:space:]]*\([^)]*to interrupt\)[[:space:]]*$' \
         <<<"${lines[upper-1]}"; }; then
    echo working
  elif (( upper == lower - 1 )); then
    echo idle
  else
    echo draft
  fi
}

# "pid<TAB>ppid<TAB>command<TAB>cwd" for every process this user can see, from one
# snapshot of the OS (not Rex): Linux /proc, else lsof. Fails if it can't list them.
proc_table() {
  if [[ -r /proc/self/cwd ]]; then
    local d pid cwd stat
    for d in /proc/[0-9]*; do
      pid="${d#/proc/}"
      cwd="$(readlink "$d/cwd" 2>/dev/null)" || continue
      stat="$(cat "$d/stat" 2>/dev/null)" || continue
      # comm may hold spaces and ")": the fields after the last ") " are reliable.
      printf '%s\t%s\t%s\t%s\n' "$pid" "$(awk '{print $2}' <<<"${stat##*) }")" \
        "$(cat "$d/comm" 2>/dev/null)" "$cwd"
    done
  else
    command -v lsof >/dev/null || return 1
    local out
    out="$(lsof -a -d cwd -FpRcn 2>/dev/null)" || return 1
    awk '
      /^p/ { if (pid != "") print pid "\t" ppid "\t" cmd "\t" cwd; pid = substr($0, 2); ppid = cmd = cwd = "" }
      /^R/ { ppid = substr($0, 2) } /^c/ { cmd = substr($0, 2) } /^n/ { cwd = substr($0, 2) }
      END { if (pid != "") print pid "\t" ppid "\t" cmd "\t" cwd }' <<<"$out"
  fi
}

# rex_pi_running checks the pane's process with this machine's ps, which only means
# something when the Rex server is local (unix socket, not ssh:// or https://) and the
# pane runs on the server's host. Fails for panes on another host.
rex_pane_local() {
  local who bh
  who="$(rex whoami --json 2>/dev/null)" || return 1
  [[ "$(jq -r '.endpoint // ""' <<<"$who")" == unix://* ]] || return 1
  bh="$(rex block inspect -s "$1" "$1" --json 2>/dev/null | jq -r '.block.host_id // ""')" || return 1
  [[ -n "$bh" && "$bh" = "$(jq -r '.host_id // ""' <<<"$who")" ]]
}

# rex_state PANE [editor-only NEEDLE]: raw UI state, unknown/gone when pi isn't
# running, or remote when the pane is on another host (pi can't be verified).
rex_state() {
  local screen
  screen="$(rex_screen "$1")" || { echo gone; return; }
  rex_pane_local "$1" || { echo remote; return; }
  rex_pi_running "$1" || { echo unknown; return; }
  rex_ui_state "${2:-}" "${3:-}" <<<"$screen"
}

rex_status() {
  local s
  s="$(rex_state "$1")"
  case "$s" in draft) echo idle ;; *) echo "$s" ;; esac
}

cmd_status() {
  local pane="$1"
  case "$BACKEND" in
    herdr) herdr agent get "$pane" | jq -r '.result.agent.agent_status // "unknown"' ;;
    rex) rex_status "$pane" ;;
  esac
}

# Prints the final status; exits non-zero on timeout or a herdr error.
cmd_wait() {
  local pane="$1" timeout_ms="${2:-120000}" rc=0
  case "$BACKEND" in
    herdr)
      herdr agent wait "$pane" --timeout "$timeout_ms" >/dev/null || rc=$?
      cmd_status "$pane" || true
      return "$rc" ;;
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
    cwd="$PWD" label=""
    while [[ $# -gt 0 && "$1" != -- ]]; do
      case "$1" in
        --cwd) cwd="$2"; shift 2 ;;
        --label) label="$2"; shift 2 ;;
        *) die "split-left: unknown argument: $1" ;;
      esac
    done
    [[ "${1:-}" = -- ]] && shift
    [[ $# -gt 0 ]] || die "split-left: command required after --"
    parent="$(self_pane)"
    case "$BACKEND" in
      herdr)
        split="$(herdr pane split --pane "$parent" --direction right --cwd "$cwd" --no-focus)"
        pane="$(jq -er '.result.pane.pane_id' <<<"$split")"
        # Print the id first so callers can report the pane if a later step fails.
        echo "$pane"
        # Label before anything runs in the pane, so a launched agent is always findable.
        [[ -z "$label" ]] || herdr pane rename "$pane" "$label" >/dev/null
        # Herdr supports only right/down splits. Swap identities to put the new pane left.
        herdr pane swap --source-pane "$parent" --target-pane "$pane" >/dev/null
        printf -v line '%q ' "$@"
        herdr pane run "$pane" "$line" >/dev/null || die "pane run failed for $pane" ;;
      rex)
        rex_launch "$@"
        # --label is applied as the block is created, before its command starts.
        lab=(); [[ -z "$label" ]] || lab=(--label "$label")
        out="$(rexb "$parent" split --split=left --focus=false -c "$cwd" --json ${lab[@]+"${lab[@]}"} "${REX_LAUNCH[@]}")"
        jq -er --arg p "$parent" '[.block_ids[] | select(. != $p)][0]' <<<"$out" ;;
    esac ;;

  new-session|new-tab)
    # Rex only. new-session: new session named L; new-tab: tab named L in session S.
    # With --worktree, the tab is recorded as that task's (see register-session), so
    # every task launch is closable by close-workspace.
    [[ "$BACKEND" = rex ]] || die "$sub: Rex only (herdr callers use 'herdr worktree create')"
    session="" label="" cwd="$PWD" focus=0 wt=""
    while [[ $# -gt 0 && "$1" != -- ]]; do
      case "$1" in
        --session) [[ "$sub" = new-tab ]] || die "new-session: unknown argument: $1"
                   session="$2"; shift 2 ;;
        --label) label="$2"; shift 2 ;;
        --cwd) cwd="$2"; shift 2 ;;
        --worktree) wt="$2"; shift 2 ;;
        --focus) focus=1; shift ;;
        *) die "$sub: unknown argument: $1" ;;
      esac
    done
    [[ "${1:-}" = -- ]] && shift
    [[ -n "$label" && $# -gt 0 ]] || die "$sub: --label and a command are required"
    [[ "$sub" = new-session || -n "$session" ]] || die "new-tab: --session is required"
    # Check the worktree before opening anything, so a bad one can't leave a stray tab.
    if [[ -n "$wt" ]]; then
      git -C "$wt" symbolic-ref --short -q HEAD >/dev/null || die "$sub: not a worktree on a branch: $wt"
      # The launch gate and the worktree-in-use checks only see this machine.
      [[ "$(rex whoami --json 2>/dev/null | jq -r '.endpoint // ""')" == unix://* ]] ||
        die "$sub: task launches (--worktree) need the local Rex server, not a remote one"
    fi
    gate=""
    if [[ -n "$wt" ]]; then
      gate="$(mktemp -d)" || die "$sub: couldn't create the launch gate"
      trap '[[ -e "$gate/ok" || -e "$gate/no" ]] || touch "$gate/no" 2>/dev/null' EXIT
      rex_launch_gated "$gate" "$@"
    else
      rex_launch "$@"
    fi
    if [[ "$sub" = new-tab ]]; then
      sid="$(rex session inspect "$session" --json | jq -er '.session_id')" ||
        die "new-tab: no such Rex session: $session"
      fl=(--focus=false); [[ $focus = 0 ]] || fl=()
      out="$(rex window new "$label" -s "$sid" -c "$cwd" --json ${fl[@]+"${fl[@]}"} "${REX_LAUNCH[@]}")"
      win="$(jq -er '.window_id' <<<"$out")"
      pane="$(jq -er '.block_ids[0]' <<<"$out")"
    else
      # Name the first tab too, so the task's tab is findable by label in either path.
      out="$(rex new "$label" --window "$label" -c "$cwd" --json "${REX_LAUNCH[@]}")"
      sid="$(jq -er '.session_id' <<<"$out")"
      win="$(jq -er '.initial_windows[0].window_id' <<<"$out")"
      pane="$(jq -er '.initial_windows[0].block_ids[0]' <<<"$out")"
    fi
    if [[ $focus = 1 ]]; then
      rex do session.select session_id="$sid" >/dev/null 2>&1 ||
        echo "agent-mux: could not focus $sid (Rex Remote Control off?)" >&2
    fi
    recorded=false
    if [[ -n "$wt" ]]; then
      # The tab's wrapper reports its pid: everything under it is this tab's own.
      for _ in $(seq 1 100); do [[ -s "$gate/pid" ]] && break; sleep 0.1; done
      tab_pid="$(cat "$gate/pid" 2>/dev/null || true)"
      [[ "$tab_pid" =~ ^[0-9]+$ ]] || { touch "$gate/no"; die "$sub: tab $win didn't start its launcher; its agent was not started"; }
      # Claim the worktree for this tab, under the records lock, only if nothing else
      # works in it (e.g. a competing launch's tab); then let its command start.
      if bash "$0" register-session "$sid" "$wt" --window "$win" --unused "$tab_pid"; then
        recorded=true; touch "$gate/ok"
      else
        touch "$gate/no"
        die "$sub: tab $win opened, but recording it for $wt was refused (above), so its agent was not started. Fix that, then close the tab and relaunch."
      fi
    fi
    jq -n --arg ws "$sid" --arg win "$win" --arg pane "$pane" --argjson rec "$recorded" \
      '{workspace_id:$ws, window_id:$win, pane_id:$pane, recorded:$rec}' ;;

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
    grep -q '[^[:space:]]' "$file" || die "prompt: file has only whitespace: $file"
    wait_ms=""
    [[ "${1:-}" = --wait ]] && wait_ms="$2"
    case "$BACKEND" in
      herdr)
        if [[ -n "$wait_ms" ]]; then
          # Keep herdr's exit status; the observed pane status is printed separately.
          rc=0
          herdr agent prompt "$pane" "$(<"$file")" --wait --timeout "$wait_ms" >/dev/null || rc=$?
          cmd_status "$pane" || true
          exit "$rc"
        fi
        herdr agent prompt "$pane" "$(<"$file")" >/dev/null ;;
      rex)
        # Best effort: only type into pi's empty editor, never a shell, a dialog, a
        # busy agent, or someone's unsent draft. Rex can't make check-and-send
        # atomic, so check again before pressing Enter.
        s="$(rex_state "$pane")"
        [[ "$s" != draft ]] || die "prompt: $pane has unsent text in its editor; inspect it before sending"
        [[ "$s" != remote ]] ||
          die "prompt: $pane is on another Rex host; can't verify pi is running there, so nothing was sent"
        [[ "$s" = idle ]] || die "prompt: $pane is $s, not idle; inspect it before sending"
        # Bracketed paste keeps newlines inside one prompt instead of submitting early.
        { printf '\033[200~'; cat -- "$file"; printf '\033[201~'; } | rexb "$pane" send
        sleep 0.5
        # The editor now holds our text, so don't read it as a dialog; instead require
        # the paste to be visible in pi's editor: pi's "[paste #N …]" placeholder, or
        # the start of the prompt's last line (a new screen line, so wrapping can't
        # split its first characters).
        needle="$(grep -v '^[[:space:]]*$' "$file" | tail -n 1)"
        needle="${needle#"${needle%%[![:space:]]*}"}"
        needle="${needle:0:20}"
        s="$(rex_state "$pane" editor-only "$needle")"
        [[ "$s" = editor ]] ||
          die "prompt: $pane no longer shows the pasted text in pi's editor ($s); Enter was not pressed, inspect it"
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
        # Rex reports neither cwd nor agent kind; only panes running pi count.
        for b in $(rex block ls --json -s "$me" |
                   jq -r --arg self "$me" '.blocks[] | select(.block_id != $self
                     and (.creator_name == "com.superlogical.terminal")) | .block_id'); do
          s="$(rex_status "$b")"
          [[ "$s" = unknown || "$s" = gone || "$s" = remote ]] && continue
          jq -nc --arg p "$b" --arg s "$s" '{pane_id:$p, agent:"pi", agent_status:$s, cwd:null}'
        done | jq -sc '.' ;;
    esac ;;

  label)
    [[ $# -eq 2 ]] || die "label: PANE TEXT required"
    case "$BACKEND" in
      herdr) herdr pane rename "$1" "$2" >/dev/null ;;
      rex) rex block rename -s "$1" "$1" "$2" >/dev/null ;;
    esac ;;

  workspace)
    case "$BACKEND" in
      herdr) echo "${HERDR_WORKSPACE_ID:?HERDR_WORKSPACE_ID unset}" ;;
      rex) rex session inspect "$REX_BLOCK" --json | jq -er '.session_id' ;;
    esac ;;

  tab)
    [[ "$BACKEND" = rex ]] || die "tab: Rex only"
    rex block inspect -s "$REX_BLOCK" "$REX_BLOCK" --json | jq -er '.block.window_id' ;;

  worktree-users)
    # Processes working in WT (cwd inside it), as JSON [{pid, command, cwd}], from one
    # OS snapshot: unlike tab records it sees moved tabs, other terminals, dev servers.
    # --self PID skips PID's ancestors (the calling agent); --tree PID skips PID and
    # everything under it (the caller's own commands, a pane being closed).
    wt="$(cd "${1:?worktree-users: WORKTREE required}" && pwd -P)" || die "no such worktree: $1"
    # lsof escapes backslashes and unprintable bytes in paths (a\\b, \xNN); rather than
    # decode that, refuse such paths: "can't tell" must never read as "unused".
    [[ "$wt" != *\\* && "$wt" != *[^[:print:]]* ]] ||
      die "worktree-users: can't reliably match a path with backslashes or control characters: $wt"
    shift; selfs=() trees=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --self) selfs+=("$2"); shift 2 ;;
        --tree) trees+=("$2"); shift 2 ;;
        *) die "worktree-users: unknown argument: $1" ;;
      esac
    done
    table="$(proc_table)" || die "worktree-users: can't list processes (needs /proc or lsof)"
    # A listing that misses this very process can't be trusted to show the others.
    awk -F'\t' -v me="$$" '$1 == me { found = 1 } END { exit !found }' <<<"$table" ||
      die "worktree-users: the process list looks incomplete (this process is missing from it)"
    # Paths go in via ENVIRON: awk -v would expand backslash escapes in them.
    WT="$wt" awk -F'\t' -v selfs="${selfs[*]-}" -v trees="${trees[*]-}" '
      { parent[$1] = $2; cmd[$1] = $3; cwd[$1] = $4; order[n++] = $1 }
      END {
        wt = ENVIRON["WT"]
        split(selfs, a, " "); for (i in a) for (p = parent[a[i]]; p != "" && p != 0 && !(p in skip); p = parent[p]) skip[p] = 1
        split(trees, t, " "); for (i in t) root[t[i]] = 1
        for (i = 0; i < n; i++) {
          pid = order[i]
          if (pid in skip || !(cwd[pid] == wt || index(cwd[pid], wt "/") == 1)) continue
          under = 0; for (p = pid; p != "" && p != 0; p = parent[p]) if (p in root) { under = 1; break }
          if (!under) print pid "\t" cmd[pid] "\t" cwd[pid]
        }
      }' <<<"$table" |
      jq -Rsc '[split("\n")[] | select(. != "") | split("\t") | {pid: (.[0] | tonumber), command: .[1], cwd: .[2]}]' ;;

  tab-session)
    [[ "$BACKEND" = rex ]] || die "tab-session: Rex only"
    rc=0; rex_window_session "${1:?tab-session: WINDOW required}" || rc=$?
    case $rc in
      0) ;;
      1) die "no such Rex window: $1" ;;
      *) echo "agent-mux: couldn't list every Rex tab to find $1" >&2; exit 2 ;;
    esac ;;

  panes)
    # All panes in a workspace (default: this one), including this pane, as JSON:
    # [{pane_id, label, cwd, agent, agent_status}]. Rex reports no cwd (null) and no
    # agent kind: panes running pi get agent "pi" and a status, others null. Rex panes
    # also carry "state" (raw: idle = empty editor, draft = unsent text, unknown,
    # gone, ...) and "title" (the terminal title), for stricter callers.
    ws="${1:-}"
    case "$BACKEND" in
      herdr)
        ws="${ws:-${HERDR_WORKSPACE_ID:?HERDR_WORKSPACE_ID unset}}"
        herdr pane list --workspace "$ws" | jq -c '[.result.panes[]
          | {pane_id, label: (.label // null), cwd: (.cwd // null),
             agent: (.agent // null), agent_status: (.agent_status // null)}]' ;;
      rex)
        ws="${ws:-$REX_BLOCK}"
        # A window id lists just that tab's panes.
        if [[ "$ws" == window:* ]]; then
          wsid="$(rex_window_session "$ws")" || die "panes: no such Rex window: $ws"
          blocks="$(rex block ls --json -s "$wsid" -w "$ws")"
        else
          blocks="$(rex block ls --json -s "$ws")"
        fi
        printf '%s\n' "$blocks" |
          jq -r '.blocks[] | select(.creator_name == "com.superlogical.terminal")
                 | [.block_id, (.label // "")] | @tsv' |
          while IFS=$'\t' read -r b l; do
            raw="$(rex_state "$b")"
            title="$(rexb "$b" do com.superlogical.terminal.title --json 2>/dev/null |
                     jq -r '.title // ""' 2>/dev/null || true)"
            jq -nc --arg p "$b" --arg l "$l" --arg raw "$raw" --arg t "$title" '
              def opt: if . == "" then null else . end;
              ($raw | if . == "draft" then "idle" else . end) as $s
              | {pane_id:$p, label:($l | opt), cwd:null,
                 agent:(if $s == "unknown" or $s == "gone" or $s == "remote" then null else "pi" end),
                 agent_status:(if $s == "unknown" or $s == "gone" or $s == "remote" then null else $s end),
                 state:$raw, title:($t | opt)}'
          done | jq -sc '.' ;;
    esac ;;

  register-session|session-record|unregister-session|retire-tab)
    # Rex doesn't know which worktree a tab was opened for, so task launches
    # (new-session/new-tab --worktree) record {session, window, worktree, branch} per
    # tab here, keyed by window id, and close-workspace closes only recorded tabs.
    # A worktree has at most one tab: a relaunch moves its record to the new tab.
    # The branch is informational: re-registering a tab whose task moved on to a new
    # branch updates it (keeping created_at).
    # Records are never pruned automatically (Rex can't list every tab atomically, so
    # a tab moved mid-scan would look gone); close-workspace removes them, and
    # leftovers from tabs closed by hand are harmless (unregister-session to tidy).
    # The folder must be private and ours (no symlinks).
    [[ "$BACKEND" = rex ]] || die "$sub: Rex only"
    id="${1:?$sub: ID required}"
    parent="${XDG_STATE_HOME:-$HOME/.local/state}/ai-kit"
    reg_dir="$parent/rex-sessions"
    [[ ! -L "$parent" && ! -L "$reg_dir" ]] ||
      die "session records folder isn't a real directory owned by you: $reg_dir"
    if [[ "$sub" = register-session ]]; then (umask 077; mkdir -p "$reg_dir"); fi
    if [[ -e "$reg_dir" || -L "$reg_dir" ]]; then
      [[ ! -L "$parent" && ! -L "$reg_dir" && -d "$reg_dir" && -O "$reg_dir" ]] ||
        die "session records folder isn't a real directory owned by you: $reg_dir"
      [[ -n "$(find "$reg_dir" -maxdepth 0 -perm 700)" ]] ||
        die "session records folder isn't private (0700): $reg_dir"
    fi
    if [[ "$sub" = session-record && "$id" = --worktree ]]; then
      # The record (tab) a worktree's task was last launched in.
      wt="$(cd "${2:?session-record: --worktree needs a path}" && pwd -P)" || die "no such worktree: $2"
      for f in "$reg_dir"/window_*.json; do
        [[ -f "$f" && ! -L "$f" ]] || continue
        jq -ec --arg w "$wt" 'select(.worktree == $w)' "$f" 2>/dev/null && exit 0
      done
      die "no recorded tab for $wt"
    fi
    win="$id"
    unused=""
    if [[ "$sub" = register-session && "${2:-}" != --closing && "${2:-}" != --removed ]]; then
      [[ "$id" == session:* ]] || die "register-session: SESSION must be a session id: $id"
      [[ "${3:-}" = --window && -n "${4:-}" ]] ||
        die "register-session: --window WINDOW required (Rex tasks are recorded by tab)"
      win="$4"
      if [[ "${5:-}" = --unused ]]; then
        unused="${6:?register-session: --unused needs the new tab pid}"
        [[ "$unused" =~ ^[0-9]+$ ]] || die "register-session: not a pid: $unused"
      fi
    fi
    [[ "$win" == window:* ]] ||
      die "$sub: Rex tasks are recorded by tab (window:… id), not by session: $win"
    reg="$reg_dir/${win//[^A-Za-z0-9._-]/_}.json"
    [[ ! -L "$reg" ]] || die "session record is a symlink: $reg"
    if [[ "$sub" != session-record ]]; then
      # Serialize changes: two registrations (e.g. competing resumes) must not both
      # see "no owner" and publish separate bindings for one worktree.
      lock="$reg_dir/.lock" locked=0
      for _ in $(seq 1 50); do
        if mkdir "$lock" 2>/dev/null; then locked=1; break; fi
        sleep 0.1
      done
      [[ $locked = 1 ]] ||
        die "session records are locked ($lock); if no registration is running, remove it"
      trap 'rmdir "$lock" 2>/dev/null' EXIT
    fi
    case "$sub" in
      register-session)
        if [[ "${2:-}" = --closing || "${2:-}" = --removed ]]; then
          # --closing: a close is in progress (worktree may be gone), see close-workspace.
          # --removed: that close's `git worktree remove` succeeded (positive evidence
          # for pruning; a missing path alone could be an unmounted volume).
          mark="${2#--}"
          rec="$(jq -c --arg w "$win" 'select(.window_id == $w)' "$reg" 2>/dev/null)" ||
            die "no record to mark $mark for $win"
          [[ -n "$rec" ]] || die "no record to mark $mark for $win"
          if [[ "$mark" = removed ]]; then
            [[ "$(jq -r '.closing // false' <<<"$rec")" = true ]] || die "$win isn't being closed"
            new="$(jq -c '. + {removed: true}' <<<"$rec")"
          else
            new="$(jq -c '. + {closing: true}' <<<"$rec")"
          fi
        else
          wt="$(cd "${2:?register-session: WORKTREE required}" && pwd -P)" || die "no such worktree: $2"
          branch="$(git -C "$wt" symbolic-ref --short -q HEAD)" || die "worktree has no branch: $wt"
          created=""
          if [[ -e "$reg" ]]; then
            old="$(jq -r '.worktree // ""' "$reg" 2>/dev/null)"
            [[ "$old" = "$wt" ]] || die "$win is already recorded for another worktree: $old"
            # Same tab and worktree: keep the record (including a closing mark). A task
            # that moved on to a new branch only updates the branch, keeping created_at.
            [[ "$(jq -r '.branch // ""' "$reg" 2>/dev/null)" != "$branch" ]] || exit 0
            [[ "$(jq -r '.closing // false' "$reg")" != true ]] ||
              die "$win is being closed; finish that close-workspace first"
            created="$(jq -r '.created_at // ""' "$reg")"
          fi
          # --unused (task launches): claim the worktree only if nothing but the new tab
          # (process tree under PID) and its launchers works in it. Checked under the
          # lock, so two competing launches can't both pass: the first one's tab is
          # already in the worktree when the second checks.
          if [[ -n "$unused" ]]; then
            users="$(bash "$0" worktree-users "$wt" --self $$ --tree $$ --tree "$unused")" ||
              die "can't check what's working in $wt; nothing recorded"
            [[ "$users" = "[]" ]] ||
              die "$wt is in use by: $(jq -r 'map("\(.pid) \(.command)") | join(", ")' <<<"$users"); not recorded"
          fi
          # Drop records of finished closes. Closing its own tab ends close-workspace
          # before it can drop the record. Required together: the record belongs to this
          # Rex server (records are per machine, tabs per server; records without one are
          # never pruned), close-workspace marked its worktree removed and the path is
          # still absent, and two complete tab listings lack the tab (one that can't be
          # listed is kept; a tab moved during both scans could still look gone, at the
          # cost of a manual tab close for a close that had already removed its worktree).
          here="$(rex whoami --json 2>/dev/null | jq -r '.endpoint // ""')" || here=""
          for f in "$reg_dir"/window_*.json; do
            [[ -n "$here" && -f "$f" && ! -L "$f" && "$f" != "$reg" ]] || continue
            [[ "$(jq -r '.endpoint // ""' "$f" 2>/dev/null)" = "$here" ]] || continue
            [[ "$(jq -r '(.closing // false) and (.removed // false)' "$f" 2>/dev/null)" = true ]] || continue
            fw="$(jq -r '.worktree // ""' "$f")"
            [[ -n "$fw" && ! -e "$fw" ]] || continue
            ow="$(jq -r '.window_id // ""' "$f")"
            gone=1
            for _ in 1 2; do
              rc=0; bash "$0" tab-session "$ow" >/dev/null 2>&1 || rc=$?
              [[ $rc = 1 ]] || { gone=0; break; }
            done
            [[ $gone = 0 ]] || rm -f "$f"
          done
          # One tab per worktree: a relaunch moves the record to its new tab. Records only
          # say which tab to close; whether the worktree is still in use is checked from
          # the processes working in it (worktree-users), not from records or tab scans.
          replaced=()
          for f in "$reg_dir"/window_*.json; do
            [[ -f "$f" && ! -L "$f" && "$f" != "$reg" ]] || continue
            [[ "$(jq -r '.worktree // ""' "$f" 2>/dev/null)" = "$wt" ]] || continue
            ow="$(jq -r '.window_id // ""' "$f")"
            [[ "$(jq -r '.closing // false' "$f")" != true ]] ||
              die "$wt is being closed (tab $ow); finish that close-workspace first"
            replaced+=("$f")
          done
          endpoint="$(rex whoami --json 2>/dev/null | jq -r '.endpoint // ""')" || endpoint=""
          new="$(jq -nc --arg s "$id" --arg win "$win" --arg w "$wt" --arg b "$branch" --arg e "$endpoint" \
                 --arg c "${created:-}" \
                 '{session_id:$s, window_id:$win, worktree:$w, branch:$b,
                   created_at:(if $c == "" then now | todate else $c end)}
                  + (if $e == "" then {} else {endpoint:$e} end)')"
        fi
        # Publish the new record before dropping the one it replaces, so a failure
        # never leaves the worktree unrecorded.
        tmp="$(mktemp "$reg_dir/.record.XXXXXX")" || die "couldn't stage the record for $win"
        { printf '%s\n' "$new" > "$tmp" && mv -f "$tmp" "$reg"; } ||
          { rm -f "$tmp"; die "couldn't write the record for $win"; }
        for f in ${replaced[@]+"${replaced[@]}"}; do
          echo "agent-mux: moved the record for $wt from $(jq -r '.window_id' "$f") to $win" >&2
          rm -f "$f"
        done ;;
      session-record)
        # Exit 3 only when there's provably no record; other failures mean "can't tell".
        # A folder we can't search hides its files from -e, so absence counts only if the
        # nearest existing folder on the way to the record is searchable.
        if [[ ! -e "$reg" && ! -L "$reg" ]]; then
          d="$reg_dir"
          while [[ ! -e "$d" && "$d" != / ]]; do d="$(dirname "$d")"; done
          [[ -d "$d" && -x "$d" ]] || die "can't tell whether $win has a record: $d isn't searchable"
          echo "agent-mux: no recorded worktree for $win" >&2; exit 3
        fi
        [[ -r "$reg" ]] || die "no recorded worktree for $win"
        jq -ec --arg w "$win" 'select(.window_id == $w)' "$reg" || die "no recorded worktree for $win" ;;
      unregister-session) rm -f "$reg" ;;
      retire-tab)
        # Close a task's previous tab for a relaunch, under the records lock so a
        # close-workspace can't mark it closing in between. Never stops a pi that's
        # busy, in a dialog, holding unsent text, or unverifiable.
        if [[ -e "$reg" ]] && [[ "$(jq -r '.closing // false' "$reg")" = true ]]; then
          die "tab $win is being closed by close-workspace; finish that first. Nothing changed"
        fi
        busy="$(bash "$0" panes "$win" | jq -r '.[] | select(.state == "working" or .state == "blocked"
                 or .state == "draft" or .state == "remote") | "\(.pane_id) (\(.state))"')" ||
          die "couldn't inspect tab $win"
        [[ -z "$busy" ]] || die "tab $win has a pi that's busy or holds unsent text: $busy; nothing changed"
        bash "$0" close-workspace "$win" ;;
    esac ;;

  close-workspace)
    [[ $# -eq 1 ]] || die "close-workspace: WORKSPACE required"
    case "$BACKEND" in
      herdr) herdr workspace close "$1" >/dev/null ;;
      rex)
        # Rex: only task tabs are closed, never whole sessions.
        [[ "$1" == window:* ]] || die "close-workspace: Rex sessions are never closed; pass a tab (window:… id): $1"
        wsid="$(rex_window_session "$1")" || die "close-workspace: no such Rex window: $1"
        rex window close -s "$wsid" "$1" >/dev/null ;;
    esac ;;

  ""|-h|--help) sed -n '2,65p' "$0" ;;
  *) die "unknown command: $sub" ;;
esac
