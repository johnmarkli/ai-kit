"""agent-mux contract tests with stub herdr/rex binaries; no live panes or models."""

import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

MUX = Path(__file__).resolve().parents[1] / "agent-mux.sh"

FAKE = r"""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
name, argv = Path(sys.argv[0]).name, sys.argv[1:]
# Drop rex targeting flags (-s/-b VALUE) before "--" so checks see the bare command.
cut = argv.index('--') if '--' in argv else len(argv)
args, i = [], 0
while i < cut:
    if argv[i] in ('-s', '-b'):
        i += 2
        continue
    args.append(argv[i]); i += 1
args += argv[cut:]
entry = [name, *argv]
if name == 'rex' and args and args[0] == 'send' and not sys.stdin.isatty():
    entry.append({'stdin': sys.stdin.read()})
with open(os.environ['CALL_LOG'], 'a') as f:
    f.write(json.dumps(entry) + '\n')
if name == 'rex':
    if args[0] == 'send' and os.environ.get('SCREEN_AFTER_SEND'):
        Path(os.environ['CALL_LOG'] + '.sent').touch()
    if args[0] == 'capture':
        screen = os.environ['SCREEN']
        if Path(os.environ['CALL_LOG'] + '.sent').exists():
            screen = os.environ['SCREEN_AFTER_SEND']
        print(Path(screen).read_text(), end='')
    elif args[:1] == ['whoami']:
        print(json.dumps({'endpoint': os.environ.get('REX_ENDPOINT', 'unix:///tmp/rex.sock'),
                          'host_id': 'host:local'}))
    elif args[:2] == ['block', 'inspect']:
        if args[2] in os.environ.get('GONE_BLOCKS', '').split(','):
            sys.stderr.write(f'Error: block target "{args[2]}" not found\n'); sys.exit(3)
        if os.environ.get('BLOCK_INSPECT_FAIL'):
            sys.stderr.write('Error: server unavailable\n'); sys.exit(1)
        print(json.dumps({'block': {'host_id': os.environ.get('BLOCK_HOST', 'host:local'),
                                    'window_id': 'window:mine'}}))
    elif args[:2] == ['do', 'com.superlogical.terminal.title']:
        print(json.dumps({'title': os.environ.get('TITLE', ''),
                          'owner': {'pid': int(os.environ['OWNER_PID']), 'name': 'node'}}))
    elif args[:1] == ['ls']:
        if os.environ.get('REX_LS_FAIL'):
            sys.exit(1)
        # REX_WINDOWS_SEQ: a file with a JSON list of REX_WINDOWS maps; each listing
        # (one `rex ls`, then `window ls` per session) uses the next, the last repeats.
        seq_file = os.environ.get('REX_WINDOWS_SEQ')
        if seq_file:
            seq = json.loads(Path(seq_file).read_text())
            Path(seq_file + '.cur').write_text(json.dumps(seq[0]))
            if len(seq) > 1:
                Path(seq_file).write_text(json.dumps(seq[1:]))
            print(json.dumps({'sessions': [{'session_id': x} for x in seq[0]]}))
            sys.exit(0)
        print(json.dumps({'sessions': [{'session_id': x}
                                       for x in os.environ.get('REX_SESSIONS', '').split(',') if x]}))
    elif args[:2] == ['block', 'ls']:
        print(json.dumps({'blocks': [
            {'block_id': 'block:b1', 'label': 'review-and-plan X1',
             'creator_name': 'com.superlogical.terminal'},
            {'block_id': 'block:b2', 'label': '', 'creator_name': 'com.superlogical.terminal'}]}))
    elif args[0] == 'split':
        print(json.dumps({'block_ids': ['block:new', 'block:self']}))
    elif args[0] == 'new' or args[:2] == ['window', 'new']:
        # A gated task launch: the tab's wrapper reports its pid into the gate dir.
        if 'agent-mux' in argv:
            _g = argv[argv.index('agent-mux') + 1]
            if os.path.isdir(_g):
                open(os.path.join(_g, 'pid'), 'w').write(os.environ.get('FAKE_TAB_PID', '999999'))
    if args[0] == 'new':
        print(json.dumps({'session_id': 'session:s1',
                          'initial_windows': [{'window_id': 'window:n1', 'block_ids': ['block:b1']}]}))
    elif args[:2] == ['session', 'inspect']:
        if args[2] == 'missing':
            sys.exit(1)
        print(json.dumps({'session_id': 'session:shared', 'label': args[2]}))
    elif args[:2] == ['window', 'new']:
        print(json.dumps({'window_id': 'window:w1', 'block_ids': ['block:t1']}))
    elif args[:2] == ['window', 'inspect']:
        sys.exit(2)  # real Rex resolves a bare window id only in the caller's session
    elif args[:2] == ['window', 'ls']:
        # REX_WINDOWS: {"session:x": ["window:a", ...]}; a missing session fails.
        session = argv[argv.index('-s') + 1]
        seq_file = os.environ.get('REX_WINDOWS_SEQ')
        wins = json.loads(Path(seq_file + '.cur').read_text() if seq_file
                          else os.environ.get('REX_WINDOWS', '{}'))
        if session not in wins:
            sys.exit(1)
        print(json.dumps({'windows': [{'window_id': w} for w in wins[session]]}))
elif name == 'herdr':
    if args[:2] == ['agent', 'get']:
        print(json.dumps({'result': {'agent': {'agent_status': 'idle'}}}))
    elif args[:2] in (['agent', 'prompt'], ['agent', 'wait']) and os.environ.get('HERDR_FAIL'):
        sys.exit(3)
"""

# lsof -FpRcn for PROCS ([[pid, ppid, command, cwd], ...] as JSON in env).
FAKE_LSOF = r"""#!/usr/bin/env python3
import json, os, sys
if os.environ.get("LSOF_FAIL"):
    sys.exit(2)
if not os.environ.get("LSOF_NO_SELF"):
    import os as _os, subprocess as _sp
    # The caller's ancestors (cwd /): a real listing always includes its own process.
    _pid = _os.getppid()
    while _pid > 1:
        print(f"p{_pid}\nR0\ncancestor\nfcwd\nn/")
        _out = _sp.run(["ps", "-o", "ppid=", "-p", str(_pid)], capture_output=True, text=True).stdout.strip()
        _pid = int(_out) if _out else 0
for pid, ppid, cmd, cwd in json.loads(os.environ.get("PROCS", "[]")):
    print(f"p{pid}\nR{ppid}\nc{cmd}\nfcwd\nn{cwd}")
"""

BORDER = "─" * 32
FOOTER = "~/repo (main)\n↑1 ↓2 R3 W4  model\n🔌 MCP: 2 servers enabled\n"
IDLE_UI = f"{BORDER}\n\n{BORDER}\n{FOOTER}"
# pi's default busy indicator sits just above the editor; some setups label the border.
WORKING_LOADER_UI = f"⠼ Working... (esc to interrupt)\n{IDLE_UI}"
WORKING_BORDER_UI = f"── ⠼ Working {'─' * 19}\n\n{BORDER}\n{FOOTER}"
# Selectors replace the editor; their key help sits directly above the lower border.
MODEL_DIALOG_UI = ("  (1/63)\n  Model Name: Claude Opus\n"
                   "  Enter to select · Ctrl+S to set as default · Escape/Ctrl+C to cancel\n"
                   f"{BORDER}\n{FOOTER}")
CWD_DIALOG_UI = (f"{BORDER}\n Session cwd does not exist: /x\n → Continue in /y\n   Cancel\n"
                 f" ↑↓ navigate  enter select  escape/ctrl+c cancel\n{BORDER}\n{FOOTER}")


class AgentMuxTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="agent-mux-tests-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        for name in ("rex", "herdr"):
            (bin_dir / name).write_text(FAKE)
            (bin_dir / name).chmod(0o755)
        (bin_dir / "lsof").write_text(FAKE_LSOF)
        (bin_dir / "lsof").chmod(0o755)
        self.log = self.root / "calls.jsonl"
        self.screen = self.root / "screen.txt"
        self.screen.write_text(IDLE_UI)
        self.env = dict(
            os.environ,
            PATH=f"{bin_dir}:{os.environ['PATH']}",
            CALL_LOG=str(self.log),
            SCREEN=str(self.screen),
            TITLE="π - repo",
            OWNER_PID=str(os.getpid()),  # a process that is certainly alive
            REX_BLOCK="block:self",
        )
        for key in ("HERDR_ENV", "HERDR_PANE_ID", "HERDR_WORKSPACE_ID"):
            self.env.pop(key, None)

    def mux(self, *args, bash="bash", env=None):
        return subprocess.run([bash, str(MUX), *args], env={**self.env, **(env or {})},
                              text=True, capture_output=True, check=False)

    def calls(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def dead_pid(self):
        child = subprocess.Popen(["true"])
        child.wait()
        return child.pid

    # --- Rex status -------------------------------------------------------

    def status(self):
        result = self.mux("status", "block:b1")
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def test_rex_idle_when_pi_owns_the_title(self):
        self.assertEqual(self.status(), "idle")

    def test_rex_unknown_after_pi_exits_despite_stale_title_and_ui(self):
        # zsh may not reset the title; pi's last frame stays above the shell prompt.
        self.env["OWNER_PID"] = str(self.dead_pid())
        self.screen.write_text(IDLE_UI + "\n/tmp\n➜\n")
        self.assertEqual(self.status(), "unknown")

    def test_rex_unknown_when_title_owner_became_a_shell(self):
        # A launch wrapper exec'd "$SHELL -il" under the pid that owned pi's title.
        for argv in (["bash"], ["bash", "-i"], ["bash", "--login", "-i"], ["sh", "--login"]):
            shell = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL)
            try:
                self.env["OWNER_PID"] = str(shell.pid)
                self.assertEqual(self.status(), "unknown", argv)
            finally:
                shell.stdin.close()
                shell.kill()
                shell.wait()

    def test_rex_agent_owners_still_count(self):
        # run-agent is a bash script: its owner args are not a bare shell.
        agent = subprocess.Popen(["bash", "-c", "sleep 30", "run-agent"])
        try:
            self.env["OWNER_PID"] = str(agent.pid)
            self.assertEqual(self.status(), "idle")
        finally:
            agent.kill()
            agent.wait()

    def test_rex_unknown_when_title_owner_is_a_zombie(self):
        # Z1: an exited owner that hasn't been reaped keeps its pid and ps entry.
        # Independent of /bin/sh: any child we don't wait() for becomes a zombie.
        child = subprocess.Popen(["sleep", "30"])
        self.addCleanup(child.wait)
        child.kill()
        for _ in range(50):  # wait until the kernel reports it as a zombie
            stat = subprocess.run(["ps", "-o", "stat=", "-p", str(child.pid)],
                                  capture_output=True, text=True).stdout.strip()
            if stat.startswith("Z"):
                break
            time.sleep(0.05)
        self.assertTrue(stat.startswith("Z"), stat)
        self.env["OWNER_PID"] = str(child.pid)
        self.assertEqual(self.status(), "unknown")

    def test_rex_unknown_when_title_is_not_pi(self):
        self.env["TITLE"] = "zsh"
        self.assertEqual(self.status(), "unknown")

    def assert_screen(self, screen, expected):
        self.screen.write_text(screen)
        self.assertEqual(self.status(), expected, screen)

    def test_rex_working_indicators(self):
        self.assert_screen(WORKING_LOADER_UI, "working")
        self.assert_screen(WORKING_BORDER_UI, "working")

    def test_rex_blocked_by_dialogs(self):
        self.assert_screen(MODEL_DIALOG_UI, "blocked")
        self.assert_screen(CWD_DIALOG_UI, "blocked")

    def test_rex_transcript_right_above_editor_is_not_ui(self):
        # The last reply ends directly above the editor's upper border.
        for text in ("Press Enter to select it.", "↑↓ navigate  enter select",
                     "The footer says (esc to interrupt) while busy.",
                     "Escape/Ctrl+C to cancel"):
            self.assert_screen(f"Earlier reply line.\n{text}\n{IDLE_UI}", "idle")

    def test_rex_draft_in_editor_is_still_idle(self):
        self.assert_screen(f"{BORDER}\ndraft line one\ndraft line two\n{BORDER}\n{FOOTER}", "idle")
        # A long draft pushes the upper border far above the lower one.
        long_draft = "".join(f"draft line {i}\n" for i in range(30))
        self.assert_screen(f"Earlier reply.\n{BORDER}\n{long_draft}{BORDER}\n{FOOTER}", "idle")

    def test_rex_loader_rule_needs_the_indicator_line(self):
        prose = "We were Working... (esc to interrupt) earlier, see above."
        self.assert_screen(f"{prose}\n{IDLE_UI}", "idle")
        self.assert_screen(f"Working... (esc to interrupt)\n{IDLE_UI}", "working")

    def test_rex_empty_capture_is_unknown(self):
        self.assert_screen("", "unknown")
        self.assert_screen("\n\n   \n", "unknown")

    def test_rex_states_in_c_locale(self):
        # Border detection must not depend on a UTF-8 locale.
        for screen, expected in ((IDLE_UI, "idle"), (WORKING_BORDER_UI, "working"),
                                 (MODEL_DIALOG_UI, "blocked")):
            self.screen.write_text(screen)
            result = self.mux("status", "block:b1", env={"LC_ALL": "C", "LANG": "C"})
            self.assertEqual(result.stdout.strip(), expected, screen)

    @unittest.skipUnless(
        Path("/bin/bash").exists()
        and subprocess.run(["/bin/bash", "-c", "((BASH_VERSINFO[0] < 4))"]).returncode == 0,
        "needs bash 3.x at /bin/bash (macOS)")
    def test_rex_bash_3_compatibility(self):
        for screen, expected in ((IDLE_UI, "idle"), ("", "unknown"), (MODEL_DIALOG_UI, "blocked")):
            self.screen.write_text(screen)
            result = self.mux("status", "block:b1", bash="/bin/bash")
            self.assertEqual((result.returncode, result.stdout.strip()), (0, expected),
                             result.stderr)

    def test_rex_unknown_without_pi_editor(self):
        self.assert_screen("Earlier output\n/tmp\n➜\n", "unknown")
        self.assert_screen(f"{BORDER}\n{FOOTER}" + "shell line\n" * 4, "unknown")

    # --- Rex prompt -------------------------------------------------------

    def write_prompt(self, text="line one\nline two\n"):
        prompt = self.root / "prompt.md"
        prompt.write_text(text)
        return prompt

    def screen_after_paste(self, editor):
        """Make captures after the first send show EDITOR inside pi's editor frame."""
        for stale in (self.log, Path(f"{self.log}.sent")):
            stale.unlink(missing_ok=True)
        after = self.root / "after.txt"
        after.write_text(f"{BORDER}\n{editor}\n{BORDER}\n{FOOTER}" if editor is not None else "")
        self.env["SCREEN_AFTER_SEND"] = str(after)
        return after

    def assert_no_enter(self, result, message):
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(message, result.stderr)
        self.assertFalse(any(c[1] == "send-key" for c in self.calls()))

    def test_rex_prompt_refuses_unless_idle(self):
        self.env["TITLE"] = "zsh"
        result = self.mux("prompt", "block:b1", str(self.write_prompt()))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not idle", result.stderr)
        self.assertFalse(any(c[:2] in (["rex", "send"], ["rex", "send-key"]) for c in self.calls()))

    def test_rex_prompt_refuses_to_append_to_an_existing_draft(self):
        for draft in ("left over from a failed attempt",
                      "notes\n" + "─" * 12,          # draft ending in a short divider (P2)
                      "notes\n" + "─" * 40):         # ...or a longer one
            with self.subTest(draft=draft[-14:]):
                self.log.unlink(missing_ok=True)
                self.screen.write_text(f"{BORDER}\n{draft}\n{BORDER}\n{FOOTER}")
                result = self.mux("prompt", "block:b1", str(self.write_prompt()))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("unsent text", result.stderr)
                self.assertFalse(any(c[1] in ("send", "send-key") for c in self.calls()))

    def test_rex_labelled_working_border_still_counts(self):
        self.assert_screen(WORKING_BORDER_UI, "working")

    def test_rex_prompt_submits_whatever_the_pasted_text_looks_like(self):
        long_text = "".join(f"line {i}\n" for i in range(20))
        for text, editor in (
            ("line one\nPress Enter to select an option\n",            # shown in full
             "line one\nPress Enter to select an\noption"),            # (wrapped by pi)
            (long_text, long_text.rstrip("\n")),                        # upper border far up
            (long_text, "[paste #1 +20 lines]"),                         # pi collapses big pastes
        ):
            with self.subTest(editor=editor[:24]):
                self.screen_after_paste(editor)
                result = self.mux("prompt", "block:b1", str(self.write_prompt(text)))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.calls()[-1][-1], "enter")

    def test_rex_prompt_no_enter_when_a_selector_appears_after_paste(self):
        # P1: a selector shares the lower border and footer with the editor.
        self.screen_after_paste(None).write_text(MODEL_DIALOG_UI)
        result = self.mux("prompt", "block:b1", str(self.write_prompt()))
        self.assert_no_enter(result, "Enter was not pressed")
        self.screen_after_paste(None).write_text(CWD_DIALOG_UI)
        result = self.mux("prompt", "block:b1", str(self.write_prompt()))
        self.assert_no_enter(result, "Enter was not pressed")

    def test_rex_prompt_short_last_line_must_be_the_editor_bottom_line(self):
        # Q1: "y" appears inside the cwd dialog ("Continue in /y") but isn't the paste.
        self.screen_after_paste(None).write_text(CWD_DIALOG_UI)
        result = self.mux("prompt", "block:b1", str(self.write_prompt("Proceed?\ny\n")))
        self.assert_no_enter(result, "Enter was not pressed")
        # A short one-line prompt shown as the editor's bottom line is submitted.
        self.screen_after_paste("ok")
        result = self.mux("prompt", "block:b1", str(self.write_prompt("ok\n")))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls()[-1][-1], "enter")

    def test_rex_prompt_refuses_whitespace_only_file(self):
        result = self.mux("prompt", "block:b1", str(self.write_prompt(" \n\t\n")))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("only whitespace", result.stderr)
        self.assertFalse(any(c[1] in ("send", "send-key") for c in self.calls()))

    def test_rex_prompt_no_enter_when_editor_shows_other_text(self):
        self.screen_after_paste("something else entirely")
        result = self.mux("prompt", "block:b1", str(self.write_prompt()))
        self.assert_no_enter(result, "Enter was not pressed")

    def test_rex_prompt_does_not_press_enter_if_pane_changes_after_paste(self):
        after = self.root / "after.txt"
        after.write_text("pi exited\n/tmp\n➜\n")
        self.env["SCREEN_AFTER_SEND"] = str(after)
        result = self.mux("prompt", "block:b1", str(self.write_prompt()))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Enter was not pressed", result.stderr)
        self.assertEqual(sum(c[:2] == ["rex", "send"] for c in self.calls()), 1)
        self.assertFalse(any(c[1] == "send-key" for c in self.calls()))

    def test_rex_prompt_sends_one_bracketed_paste_then_enter(self):
        self.screen_after_paste("line one\nline two")
        result = self.mux("prompt", "block:b1", str(self.write_prompt()))
        self.assertEqual(result.returncode, 0, result.stderr)
        sends = [c for c in self.calls() if c[1] in ("send", "send-key")]
        self.assertEqual(len(sends), 2)
        self.assertEqual(sends[0][-1], {"stdin": "\x1b[200~line one\nline two\n\x1b[201~"})
        self.assertEqual(sends[1][1], "send-key")
        self.assertEqual(sends[1][-1], "enter")
        for call in sends:
            self.assertEqual(call[call.index("-b") + 1], "block:b1")

    # --- Rex launch -------------------------------------------------------

    def test_rex_launch_preserves_exact_argv(self):
        out = self.root / "argv.json"
        tricky = "multi\nline $HOME `x` 'single' \"double\" $'ansi' ; exit 9"
        result = self.mux("new-session", "--label", "L", "--cwd", str(self.root), "--",
                          "python3", "-c",
                          "import json,sys; json.dump(sys.argv[1:], open(sys.argv[1], 'w'))",
                          str(out), tricky)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), {"workspace_id": "session:s1",
                                                     "window_id": "window:n1",
                                                     "pane_id": "block:b1", "recorded": False})
        new = next(c for c in self.calls() if c[:2] == ["rex", "new"])
        self.assertIn("--interactive", new)
        launched = new[new.index("--") + 1 :]
        self.assertNotIn("-s", launched[:4])
        self.assertNotIn("-b", launched[:4])
        # Run what Rex would run; SHELL=true so the trailing interactive shell exits.
        subprocess.run(launched, env={**self.env, "SHELL": "/usr/bin/true"}, check=True)
        self.assertEqual(json.loads(out.read_text()), [str(out), tricky])

    def test_rex_new_tab_opens_a_named_tab_in_the_session(self):
        result = self.mux("new-tab", "--session", "scheduling indy", "--label", "GET-1 demo",
                          "--cwd", str(self.root), "--", "true")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), {"workspace_id": "session:shared",
                                                     "window_id": "window:w1",
                                                     "pane_id": "block:t1", "recorded": False})
        new = next(c for c in self.calls() if c[:3] == ["rex", "window", "new"])
        head = new[:new.index("--")]
        self.assertEqual(head[3:6], ["GET-1 demo", "-s", "session:shared"])
        self.assertIn("--focus=false", head)  # don't yank the shared session's active tab
        self.assertIn("--interactive", head)

    def test_rex_new_tab_refuses_unknown_session(self):
        result = self.mux("new-tab", "--session", "missing", "--label", "L", "--", "true")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no such Rex session", result.stderr)
        self.assertFalse(any(c[:3] == ["rex", "window", "new"] for c in self.calls()))

    def test_rex_launch_with_worktree_records_the_tab(self):
        # Every task launch is recorded, whoever opens the tab.
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        for sub, extra, sid, win in (("new-tab", ["--session", "x"], "session:shared", "window:w1"),
                                     ("new-session", [], "session:s1", "window:n1")):
            with self.subTest(sub=sub):
                wt = self.git_worktree(sub)
                r = self.mux(sub, *extra, "--label", "L", "--cwd", str(wt),
                             "--worktree", str(wt), "--", "true")
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertTrue(json.loads(r.stdout)["recorded"])
                rec = json.loads(self.mux("session-record", win).stdout)
                self.assertEqual((rec["session_id"], rec["window_id"], rec["worktree"]),
                                 (sid, win, os.path.realpath(wt)))

    def test_rex_new_session_names_its_first_tab(self):
        self.mux("new-session", "--label", "GET-1 demo", "--", "true")
        new = next(c for c in self.calls() if c[:2] == ["rex", "new"])
        self.assertEqual(new[new.index("--window") + 1], "GET-1 demo")
        self.assertLess(new.index("--window"), new.index("--"))

    def launched_argv(self):
        new = next(c for c in self.calls() if c[:3] == ["rex", "window", "new"])
        return new[new.index("--") + 1:]

    def test_rex_task_command_starts_only_after_the_tab_is_recorded(self):
        # C1: the gate opens only once registration succeeded.
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        wt, marker = self.git_worktree(), self.root / "ran"
        r = self.mux("new-tab", "--session", "x", "--label", "L", "--worktree", str(wt),
                     "--", "touch", str(marker))
        self.assertEqual(r.returncode, 0, r.stderr)
        subprocess.run(self.launched_argv(), env={**self.env, "SHELL": "/usr/bin/true"},
                       check=True, capture_output=True)
        self.assertTrue(marker.exists())

    def test_rex_refused_record_means_the_command_never_runs(self):
        # C1: e.g. a relaunch while close-workspace is closing the worktree's tab.
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        wt, marker = self.git_worktree(), self.root / "ran"
        self.mux("register-session", "session:s1", str(wt), "--window", "window:old")
        self.mux("register-session", "window:old", "--closing")
        r = self.mux("new-tab", "--session", "x", "--label", "L", "--worktree", str(wt),
                     "--", "touch", str(marker))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("agent was not started", r.stderr)
        run = subprocess.run(self.launched_argv(), env={**self.env, "SHELL": "/usr/bin/true"},
                             capture_output=True, text=True)
        self.assertFalse(marker.exists())
        self.assertIn("not started", run.stderr)
        self.assertEqual(self.mux("session-record", "window:old").returncode, 0)

    def test_rex_task_launch_needs_the_local_server(self):
        # C8: the gate and the worktree-in-use checks only see this machine.
        wt = self.git_worktree()
        r = self.mux("new-tab", "--session", "x", "--label", "L", "--worktree", str(wt),
                     "--", "true", env={"REX_ENDPOINT": "ssh://j@work"})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("need the local Rex server", r.stderr)
        self.assertFalse(any(c[:3] == ["rex", "window", "new"] for c in self.calls()))

    def test_rex_launch_refuses_a_bad_worktree_before_opening_a_tab(self):
        r = self.mux("new-tab", "--session", "x", "--label", "L",
                     "--worktree", str(self.root), "--", "true")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("not a worktree on a branch", r.stderr)
        self.assertFalse(any(c[:3] == ["rex", "window", "new"] for c in self.calls()))

    def other_session_tab(self):
        # The tab lives in a session other than the caller's.
        self.env.update(REX_SESSIONS="session:mine,session:shared",
                        REX_WINDOWS=json.dumps({"session:mine": ["window:m1"],
                                                "session:shared": ["window:w1"]}))

    def test_rex_tab_session_searches_every_session(self):
        self.other_session_tab()
        result = self.mux("tab-session", "window:w1")
        self.assertEqual((result.returncode, result.stdout.strip()), (0, "session:shared"))
        self.assertNotEqual(self.mux("tab-session", "window:gone").returncode, 0)

    def test_rex_close_workspace_closes_a_tab_never_a_session(self):
        self.other_session_tab()
        self.assertEqual(self.mux("close-workspace", "window:w1").returncode, 0)
        self.assertEqual(self.calls()[-1],
                         ["rex", "window", "close", "-s", "session:shared", "window:w1"])
        r = self.mux("close-workspace", "session:shared")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("never closed", r.stderr)
        self.assertFalse(any(c[:2] == ["rex", "kill"] for c in self.calls()))

    def test_rex_panes_of_a_tab_lists_only_that_window(self):
        self.other_session_tab()
        result = self.mux("panes", "window:w1")
        self.assertEqual(result.returncode, 0, result.stderr)
        ls = next(c for c in self.calls() if c[:3] == ["rex", "block", "ls"])
        self.assertEqual(ls[ls.index("-w") + 1], "window:w1")
        self.assertEqual(ls[ls.index("-s") + 1], "session:shared")

    def test_rex_pane_on_another_host_is_remote_and_never_prompted(self):
        # This machine's ps can't see another host's processes.
        for env in ({"BLOCK_HOST": "host:other"}, {"REX_ENDPOINT": "ssh://j@work"},
                    {"REX_ENDPOINT": "https://rex-work.example"}):
            with self.subTest(env=env):
                self.log.unlink(missing_ok=True)
                self.assertEqual(self.mux("status", "block:b1", env=env).stdout.strip(), "remote")
                r = self.mux("prompt", "block:b1", str(self.write_prompt()), env=env)
                self.assertNotEqual(r.returncode, 0)
                self.assertIn("another Rex host", r.stderr)
                self.assertFalse(any(c[1] in ("send", "send-key") for c in self.calls()))
                panes = json.loads(self.mux("panes", env=env).stdout)
                self.assertEqual((panes[0]["agent"], panes[0]["state"]), (None, "remote"))

    # --- herdr parity -----------------------------------------------------

    def use_herdr(self):
        self.env.pop("REX_BLOCK")
        self.env.update(HERDR_ENV="1", HERDR_PANE_ID="w1:p1")

    def test_herdr_prompt_wait_failure_is_not_success(self):
        self.use_herdr()
        self.env["HERDR_FAIL"] = "1"
        result = self.mux("prompt", "w1:p2", str(self.write_prompt()), "--wait", "5000")
        self.assertEqual(result.returncode, 3)
        self.assertEqual(result.stdout.strip(), "idle")  # observed status, reported separately
        prompt = next(c for c in self.calls() if c[:3] == ["herdr", "agent", "prompt"])
        self.assertEqual(prompt[3:], ["w1:p2", "line one\nline two", "--wait", "--timeout", "5000"])

    def test_herdr_wait_failure_is_not_success(self):
        self.use_herdr()
        self.env["HERDR_FAIL"] = "1"
        result = self.mux("wait", "w1:p2", "--timeout", "5000")
        self.assertEqual(result.returncode, 3)
        self.assertEqual(result.stdout.strip(), "idle")

    # --- session records, panes, labels -----------------------------------------

    def git_worktree(self, name="wt", branch="me/task"):
        wt = self.root / name
        subprocess.run(["git", "init", "-q", "-b", branch, str(wt)], check=True)
        return wt

    def test_rex_tab_record_roundtrip(self):
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        wt = self.git_worktree()
        self.assertEqual(self.mux("session-record", "window:w1").returncode, 3)  # no record at all
        r = self.mux("register-session", "session:s1", str(wt), "--window", "window:w1")
        self.assertEqual(r.returncode, 0, r.stderr)
        rec = json.loads(self.mux("session-record", "window:w1").stdout)
        self.assertEqual((rec["session_id"], rec["window_id"], rec["worktree"], rec["branch"]),
                         ("session:s1", "window:w1", os.path.realpath(wt), "me/task"))
        by_wt = json.loads(self.mux("session-record", "--worktree", str(wt)).stdout)
        self.assertEqual(by_wt["window_id"], "window:w1")
        folder = self.root / "state/ai-kit/rex-sessions"
        self.assertEqual(folder.stat().st_mode & 0o777, 0o700)
        self.assertEqual(self.mux("register-session", "window:w1", "--closing").returncode, 0)
        self.assertTrue(json.loads(self.mux("session-record", "window:w1").stdout)["closing"])
        self.mux("unregister-session", "window:w1")
        self.assertEqual(self.mux("session-record", "window:w1").returncode, 3)
        self.assertEqual([p.name for p in folder.iterdir()], [])  # no temp files left

    def test_rex_records_are_by_tab_only(self):
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        wt = self.git_worktree()
        r = self.mux("register-session", "session:s1", str(wt))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("--window WINDOW required", r.stderr)
        r = self.mux("session-record", "session:s1")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("recorded by tab", r.stderr)

    def test_rex_relaunch_moves_the_record_to_the_new_tab(self):
        # A crashed agent relaunched in a new tab: one tab per worktree.
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        wt, other = self.git_worktree(), self.git_worktree("b", "me/b")
        self.mux("register-session", "session:s1", str(wt), "--window", "window:old")
        self.mux("register-session", "session:s1", str(other), "--window", "window:b")
        r = self.mux("register-session", "session:s2", str(wt), "--window", "window:new")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("moved the record", r.stderr)
        self.assertNotEqual(self.mux("session-record", "window:old").returncode, 0)
        self.assertEqual(json.loads(self.mux("session-record", "window:new").stdout)["session_id"],
                         "session:s2")
        self.assertEqual(self.mux("session-record", "window:b").returncode, 0)  # untouched

    def test_rex_record_moves_to_a_relaunched_tab_but_not_mid_close(self):
        # Records only say which tab to close; in-use safety comes from worktree-users.
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        wt = self.git_worktree()
        self.mux("register-session", "session:s1", str(wt), "--window", "window:old")
        r = self.mux("register-session", "session:s1", str(wt), "--window", "window:new")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotEqual(self.mux("session-record", "window:old").returncode, 0)
        self.mux("register-session", "window:new", "--closing")
        r = self.mux("register-session", "session:s1", str(wt), "--window", "window:newer")
        self.assertIn("is being closed", r.stderr)
        self.assertEqual(self.mux("session-record", "window:new").returncode, 0)

    def test_worktree_users_reads_the_os_not_tabs(self):
        wt = self.git_worktree()
        real = os.path.realpath(wt)
        procs = [[1, 0, "launchd", "/"],
                 [10, 1, "login", "/"], [11, 10, "zsh", real], [12, 11, "node", real + "/src"],
                 [20, 1, "login", "/"], [21, 20, "pi", real], [22, 21, "bash", real],
                 [30, 1, "vite", real], [40, 1, "zsh", real + "-other"]]
        def users(*extra):
            r = self.mux("worktree-users", str(wt), *extra, env={"PROCS": json.dumps(procs)})
            self.assertEqual(r.returncode, 0, r.stderr)
            return [u["pid"] for u in json.loads(r.stdout)]
        # Inside the worktree only (not a sibling path sharing its prefix).
        self.assertEqual(users(), [11, 12, 21, 22, 30])
        # --tree skips a pane's whole process tree; --self skips the caller's ancestors.
        self.assertEqual(users("--tree", "10"), [21, 22, 30])
        self.assertEqual(users("--tree", "10", "--self", "22", "--tree", "22"), [30])

    def test_rex_competing_launches_cant_both_start(self):
        # C9: the claim checks the worktree under the records lock; the first launch's
        # tab (pid 111) is already working in it when the second (pid 222) checks.
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        wt, marker = self.git_worktree(), self.root / "second-ran"
        self.env["PROCS"] = json.dumps([[1, 0, "launchd", "/"], [111, 1, "bash", os.path.realpath(wt)]])
        r = self.mux("new-tab", "--session", "x", "--label", "L", "--worktree", str(wt),
                     "--", "touch", str(marker), env={"FAKE_TAB_PID": "222"})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("in use by: 111 bash", r.stderr)
        self.assertIn("agent was not started", r.stderr)
        new = [c for c in self.calls() if c[:3] == ["rex", "window", "new"]][-1]
        run = subprocess.run(new[new.index("--") + 1:], env={**self.env, "SHELL": "/usr/bin/true"},
                             capture_output=True, text=True)
        self.assertFalse(marker.exists())
        # The tab's own processes (under its pid) don't count against it.
        self.env["PROCS"] = json.dumps([[1, 0, "launchd", "/"], [222, 1, "bash", os.path.realpath(wt)],
                                        [223, 222, "pi", os.path.realpath(wt)]])
        r = self.mux("new-tab", "--session", "x", "--label", "L", "--worktree", str(wt),
                     "--", "true", env={"FAKE_TAB_PID": "222"})
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_worktree_users_fails_closed_on_a_bad_listing(self):
        # C10: an error or an incomplete list must not read as "nobody's there".
        wt = self.git_worktree()
        r = self.mux("worktree-users", str(wt), env={"LSOF_FAIL": "1"})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("can't list processes", r.stderr)
        r = self.mux("worktree-users", str(wt), env={"LSOF_NO_SELF": "1"})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("looks incomplete", r.stderr)

    def test_worktree_users_refuses_paths_it_cant_match(self):
        # C11: real lsof escapes a backslash in a path as two, so such a path could
        # never match: fail closed instead of reporting it unused.
        wt = self.root / "work\\tree"
        wt.mkdir()
        r = self.mux("worktree-users", str(wt))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("can't reliably match", r.stderr)

    def test_rex_retire_tab_closes_only_an_idle_tab_not_being_closed(self):
        # C7: checked and closed under the records lock close-workspace uses.
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        self.other_session_tab()
        wt = self.git_worktree()
        self.mux("register-session", "session:shared", str(wt), "--window", "window:w1")
        self.screen.write_text(WORKING_LOADER_UI)
        r = self.mux("retire-tab", "window:w1")
        self.assertIn("busy or holds unsent text", r.stderr)
        self.screen.write_text(IDLE_UI)
        self.mux("register-session", "window:w1", "--closing")
        r = self.mux("retire-tab", "window:w1")
        self.assertIn("being closed by close-workspace", r.stderr)
        self.assertFalse(any(c[1:3] == ["window", "close"] for c in self.calls()))
        self.mux("unregister-session", "window:w1")
        self.assertEqual(self.mux("retire-tab", "window:w1").returncode, 0)
        self.assertIn(["rex", "window", "close", "-s", "session:shared", "window:w1"], self.calls())

    def finished_close(self, win, wt, *, removed=True, endpoint=None):
        """A record as a self-closing close-workspace leaves it (worktree removed)."""
        env = {"REX_ENDPOINT": endpoint} if endpoint else {}
        r = self.mux("register-session", "session:s1", str(wt), "--window", win, env=env)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.mux("register-session", win, "--closing")
        if removed:
            self.assertEqual(self.mux("register-session", win, "--removed").returncode, 0)
        subprocess.run(["rm", "-rf", str(wt)], check=True)

    def test_rex_registering_drops_only_finished_closes(self):
        # A close of its own tab ends close-workspace before it can drop the record;
        # registration removes such leftovers, and nothing else.
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        folder = self.root / "state/ai-kit/rex-sessions"
        # Every tab listed while seeding, so nothing is eligible yet.
        tabs = ["window:done", "window:closingonly", "window:tabopen", "window:wtleft",
                "window:live", "window:other", "window:legacy", "window:new"]
        self.env.update(REX_SESSIONS="session:s1", REX_WINDOWS=json.dumps({"session:s1": tabs}))
        self.finished_close("window:done", self.git_worktree("a", "me/a"))
        self.finished_close("window:closingonly", self.git_worktree("b", "me/b"), removed=False)
        self.finished_close("window:tabopen", self.git_worktree("c", "me/c"))
        wtleft = self.git_worktree("d", "me/d")
        self.mux("register-session", "session:s1", str(wtleft), "--window", "window:wtleft")
        self.mux("register-session", "window:wtleft", "--closing")
        self.mux("register-session", "window:wtleft", "--removed")  # path still there
        self.mux("register-session", "session:s1", str(self.git_worktree("e", "me/e")),
                 "--window", "window:live")
        # Another Rex server's record: its tab isn't on this server's listing at all.
        self.finished_close("window:other", self.git_worktree("f", "me/f"),
                            endpoint="unix:///tmp/other.sock")
        # A record from before endpoints were stored.
        self.finished_close("window:legacy", self.git_worktree("g", "me/g"))
        legacy = folder / "window_legacy.json"
        legacy.write_text(json.dumps({k: v for k, v in json.loads(legacy.read_text()).items()
                                      if k != "endpoint"}))
        self.assertEqual(len(list(folder.glob("window_*.json"))), 7)
        # Now only tabopen (and the new tab) are listed.
        self.env["REX_WINDOWS"] = json.dumps({"session:s1": ["window:tabopen", "window:new"]})
        r = self.mux("register-session", "session:s1", str(self.git_worktree("new", "me/new")),
                     "--window", "window:new")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(sorted(f.stem for f in folder.glob("window_*.json")),
                         ["window_closingonly", "window_legacy", "window_live", "window_new",
                          "window_other", "window_tabopen", "window_wtleft"])

    def test_rex_pruning_needs_two_scans_without_the_tab(self):
        # C2: absent on the first scan but back (or unlistable) on the second: keep.
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        folder = self.root / "state/ai-kit/rex-sessions"
        seq = self.root / "windows-seq.json"
        self.env["REX_WINDOWS_SEQ"] = str(seq)
        seq.write_text(json.dumps([{"session:s1": ["window:done"]}]))
        self.finished_close("window:done", self.git_worktree("a", "me/a"))
        for second in ({"session:s1": ["window:done"]},            # back on the 2nd scan
                       {"session:s1": [], "session:gone": None}):  # 2nd scan incomplete
            with self.subTest(second=second):
                seq.write_text(json.dumps([{"session:s1": []}, second, {"session:s1": []}]))
                r = self.mux("register-session", "session:s1", str(self.git_worktree()),
                             "--window", "window:x")
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertTrue((folder / "window_done.json").exists())
                self.mux("unregister-session", "window:x")
                subprocess.run(["rm", "-rf", str(self.root / "wt")], check=True)
        # Absent on both: dropped.
        seq.write_text(json.dumps([{"session:s1": []}]))
        r = self.mux("register-session", "session:s1", str(self.git_worktree()), "--window", "window:x")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse((folder / "window_done.json").exists())

    def test_rex_failed_record_write_keeps_the_old_binding(self):
        # C2: stage and publish the new record before dropping the old one.
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        wt = self.git_worktree()
        self.mux("register-session", "session:s1", str(wt), "--window", "window:old")
        fail_bin = self.root / "failbin"
        fail_bin.mkdir()
        (fail_bin / "mktemp").write_text("#!/bin/sh\nexit 1\n")
        (fail_bin / "mktemp").chmod(0o755)
        r = self.mux("register-session", "session:s1", str(wt), "--window", "window:new",
                     env={"PATH": f"{fail_bin}:{self.env['PATH']}"})
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.mux("session-record", "window:old").returncode, 0)
        self.assertNotEqual(self.mux("session-record", "window:new").returncode, 0)

    def test_rex_record_changes_are_serialized(self):
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        wt = self.git_worktree()
        self.mux("register-session", "session:s1", str(wt), "--window", "window:w1")
        lock = self.root / "state/ai-kit/rex-sessions/.lock"
        self.assertFalse(lock.exists())  # released after each change
        lock.mkdir()
        r = self.mux("register-session", "window:w1", "--closing")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("locked", r.stderr)
        self.assertTrue(lock.exists())  # someone else's lock is left alone
        lock.rmdir()
        self.assertEqual(self.mux("register-session", "window:w1", "--closing").returncode, 0)

    def test_rex_tab_record_reregistering_keeps_closing_and_follows_branch_moves(self):
        self.env["XDG_STATE_HOME"] = str(self.root / "state")
        wt, other = self.git_worktree(), self.git_worktree("b")
        self.mux("register-session", "session:s1", str(wt), "--window", "window:w1")
        self.mux("register-session", "window:w1", "--closing")
        again = self.mux("register-session", "session:s1", str(wt), "--window", "window:w1")
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertTrue(json.loads(self.mux("session-record", "window:w1").stdout)["closing"])
        r = self.mux("register-session", "session:s1", str(other), "--window", "window:w1")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("already recorded for another worktree", r.stderr)
        # A task that moves on to a new branch: refused mid-close, else the branch is
        # updated in place, keeping created_at.
        subprocess.run(["git", "-C", str(wt), "checkout", "-q", "-b", "other/branch"], check=True)
        r = self.mux("register-session", "session:s1", str(wt), "--window", "window:w1")
        self.assertIn("being closed", r.stderr)
        self.mux("unregister-session", "window:w1")
        self.mux("register-session", "session:s1", str(wt), "--window", "window:w1")
        reg = self.root / "state/ai-kit/rex-sessions/window_w1.json"
        created = "2000-01-01T00:00:00Z"
        reg.write_text(json.dumps({**json.loads(reg.read_text()), "created_at": created}))
        subprocess.run(["git", "-C", str(wt), "checkout", "-q", "-b", "third/branch"], check=True)
        again = self.mux("register-session", "session:s1", str(wt), "--window", "window:w1")
        self.assertEqual(again.returncode, 0, again.stderr)
        rec = json.loads(self.mux("session-record", "window:w1").stdout)
        self.assertEqual((rec["branch"], rec["created_at"]), ("third/branch", created))

    def test_rex_session_record_refuses_unsafe_storage(self):
        wt = self.git_worktree()
        # A symlinked records folder (e.g. pointing somewhere shared) is refused...
        real = self.root / "elsewhere"
        real.mkdir(mode=0o700)
        state = self.root / "state1"
        (state / "ai-kit").mkdir(parents=True)
        (state / "ai-kit/rex-sessions").symlink_to(real)
        result = self.mux("register-session", "session:s1", str(wt), "--window", "window:w1",
                          env={"XDG_STATE_HOME": str(state)})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("isn't a real directory", result.stderr)
        # A symlinked parent is refused before anything is created through it.
        target = self.root / "target"
        target.mkdir()
        state = self.root / "state3"
        state.mkdir()
        (state / "ai-kit").symlink_to(target)
        result = self.mux("register-session", "session:s1", str(wt), "--window", "window:w1",
                          env={"XDG_STATE_HOME": str(state)})
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list(target.iterdir()), [])
        # ...and so is one others can read or write.
        state = self.root / "state2"
        (state / "ai-kit/rex-sessions").mkdir(parents=True)
        (state / "ai-kit/rex-sessions").chmod(0o755)
        result = self.mux("register-session", "session:s1", str(wt), "--window", "window:w1",
                          env={"XDG_STATE_HOME": str(state)})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("isn't private", result.stderr)

    def test_session_record_is_rex_only(self):
        self.env.pop("REX_BLOCK")
        self.env.update(HERDR_ENV="1", HERDR_PANE_ID="w1:p1")
        result = self.mux("register-session", "w1", str(self.root))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Rex only", result.stderr)

    def test_rex_panes_report_state_and_title(self):
        self.screen.write_text(f"{BORDER}\nunsent\n{BORDER}\n{FOOTER}")
        result = self.mux("panes")
        self.assertEqual(result.returncode, 0, result.stderr)
        panes = json.loads(result.stdout)
        self.assertEqual(panes[0], {"pane_id": "block:b1", "label": "review-and-plan X1",
                                    "cwd": None, "agent": "pi", "agent_status": "idle",
                                    "state": "draft", "title": "π - repo"})
        self.assertIsNone(panes[1]["label"])

    def test_split_left_label_is_set_with_the_split(self):
        result = self.mux("split-left", "--label", "review-and-plan X1", "--", "true")
        self.assertEqual(result.returncode, 0, result.stderr)
        split = next(c for c in self.calls() if c[:2] == ["rex", "split"])
        self.assertEqual(split[split.index("--label") + 1], "review-and-plan X1")
        self.assertLess(split.index("--label"), split.index("--"))

    def test_refuses_outside_herdr_and_rex(self):
        self.env.pop("REX_BLOCK")
        result = self.mux("backend")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not running inside herdr", result.stderr)


if __name__ == "__main__":
    unittest.main()
