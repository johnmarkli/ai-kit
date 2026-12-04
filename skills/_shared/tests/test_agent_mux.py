"""agent-mux contract tests with stub herdr/rex binaries; no live panes or models."""

import json
import os
import subprocess
import tempfile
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
    if args[0] == 'capture':
        print(Path(os.environ['SCREEN']).read_text(), end='')
    elif args[:2] == ['do', 'com.superlogical.terminal.title']:
        print(json.dumps({'title': os.environ.get('TITLE', ''),
                          'owner': {'pid': int(os.environ['OWNER_PID']), 'name': 'node'}}))
    elif args[0] == 'new':
        print(json.dumps({'session_id': 'session:s1',
                          'initial_windows': [{'block_ids': ['block:b1']}]}))
elif name == 'herdr':
    if args[:2] == ['agent', 'get']:
        print(json.dumps({'result': {'agent': {'agent_status': 'idle'}}}))
    elif args[:2] in (['agent', 'prompt'], ['agent', 'wait']) and os.environ.get('HERDR_FAIL'):
        sys.exit(3)
"""

IDLE_UI = """\
────────────────────────────────
                                 
────────────────────────────────
~/repo (main)
↑1 ↓2 R3 W4  model
🔌 MCP: 2 servers enabled
"""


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

    def mux(self, *args):
        return subprocess.run(["bash", str(MUX), *args], env=self.env, text=True,
                              capture_output=True, check=False)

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
        shell = subprocess.Popen(["bash"], stdin=subprocess.PIPE)
        self.addCleanup(shell.wait)
        self.addCleanup(shell.kill)
        self.env["OWNER_PID"] = str(shell.pid)
        self.assertEqual(self.status(), "unknown")

    def test_rex_unknown_when_title_is_not_pi(self):
        self.env["TITLE"] = "zsh"
        self.assertEqual(self.status(), "unknown")

    def test_rex_working_from_border_indicator(self):
        self.screen.write_text(IDLE_UI.replace("─" * 32, "── ⠼ Working " + "─" * 19, 1))
        self.assertEqual(self.status(), "working")

    def test_rex_blocked_by_dialog_footer(self):
        self.screen.write_text(
            "  Claude Opus\n  Enter to select · Escape/Ctrl+C to cancel\n" + IDLE_UI)
        self.assertEqual(self.status(), "blocked")

    def test_rex_transcript_text_does_not_look_blocked(self):
        transcript = "Options: Trust this folder\n↑↓ navigate  enter select\n"
        self.screen.write_text(transcript + "filler line\n" * 20 + IDLE_UI)
        self.assertEqual(self.status(), "idle")

    # --- Rex prompt -------------------------------------------------------

    def write_prompt(self):
        prompt = self.root / "prompt.md"
        prompt.write_text("line one\nline two\n")
        return prompt

    def test_rex_prompt_refuses_unless_idle(self):
        self.env["TITLE"] = "zsh"
        result = self.mux("prompt", "block:b1", str(self.write_prompt()))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not idle", result.stderr)
        self.assertFalse(any(c[:2] in (["rex", "send"], ["rex", "send-key"]) for c in self.calls()))

    def test_rex_prompt_sends_one_bracketed_paste_then_enter(self):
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
                                                     "pane_id": "block:b1"})
        new = next(c for c in self.calls() if c[:2] == ["rex", "new"])
        self.assertIn("--interactive", new)
        launched = new[new.index("--") + 1 :]
        self.assertNotIn("-s", launched[:4])
        self.assertNotIn("-b", launched[:4])
        # Run what Rex would run; SHELL=true so the trailing interactive shell exits.
        subprocess.run(launched, env={**self.env, "SHELL": "/usr/bin/true"}, check=True)
        self.assertEqual(json.loads(out.read_text()), [str(out), tricky])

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

    def test_refuses_outside_herdr_and_rex(self):
        self.env.pop("REX_BLOCK")
        result = self.mux("backend")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not running inside herdr", result.stderr)


if __name__ == "__main__":
    unittest.main()
