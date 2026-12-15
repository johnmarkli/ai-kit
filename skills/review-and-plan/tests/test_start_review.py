"""Launcher contract tests; no live panes or model calls."""

import json
import os
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/start-review.sh"


class StartReviewTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="review-and-plan-tests-")
        self.addCleanup(self.temp.cleanup)
        # Resolve symlinks (macOS /var -> /private/var): bash reports the physical $PWD.
        self.root = Path(self.temp.name).resolve()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.log = self.root / "calls.jsonl"
        self.session = self.root / "parent session.jsonl"
        self.session.write_text('{"type":"session","id":"parent"}\n')
        self.prompt = self.root / "review prompt.md"
        self.prompt.write_text("Review both passes, don't implement.\n")
        self.context = self.root / "runtime context.md"
        self.context.write_text("Preserve the parent's runtime rules.\n")
        self.env = dict(
            os.environ,
            PATH=f"{self.bin}:{os.environ['PATH']}",
            HERDR_ENV="1",
            HERDR_PANE_ID="w1:p1",
            PI_SESSION_FILE=str(self.session),
            CALL_LOG=str(self.log),
        )
        # Tests may run inside Rex; each test opts into a backend explicitly.
        self.env.pop("REX_BLOCK", None)
        fake = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
name = Path(sys.argv[0]).name
with open(os.environ['CALL_LOG'], 'a') as f:
    f.write(json.dumps([name, *args]) + '\\n')
if name == 'pi':
    print('provider model context')
    if not os.environ.get('NO_MODEL'):
        print('openai gpt-6.2-sol 272K')
elif args[:2] == ['pane', 'split']:
    print(json.dumps({'result': {'pane': {'pane_id': 'w1:p2'}}}))
elif args[:2] == ['pane', 'run'] and os.environ.get('FAIL_START'):
    sys.exit(1)
elif args[:2] == ['pane', 'rename'] and os.environ.get('FAIL_RENAME'):
    sys.exit(1)
elif args[:2] == ['pane', 'swap'] and os.environ.get('FAIL_SWAP'):
    sys.exit(1)
elif name == 'rex' and args[:2] == ['session', 'inspect']:
    print(json.dumps({'session_id': 'session:s1'}))
elif name == 'rex' and 'split' in args:
    if os.environ.get('FAIL_START'):
        sys.exit(1)
    print(json.dumps({'block_ids': ['block:new', os.environ['REX_BLOCK']]}))
else:
    print('{}')
"""
        for name in ("pi", "herdr", "rex", "run-agent"):
            path = self.bin / name
            path.write_text(fake)
            path.chmod(0o755)

    def run_script(self, *extra):
        result = subprocess.run(
            [
                "bash",
                str(SCRIPT),
                "--prompt-file",
                str(self.prompt),
                "--context-file",
                str(self.context),
                *extra,
            ],
            env=self.env,
            cwd=self.root,
            text=True,
            capture_output=True,
            check=False,
        )
        # Snapshots deliberately survive the launcher; remove only our test run.
        if result.returncode == 0:
            self.addCleanup(shutil.rmtree, json.loads(result.stdout)["run_dir"])
        return result

    def calls(self):
        return (
            [json.loads(line) for line in self.log.read_text().splitlines()]
            if self.log.exists()
            else []
        )

    def test_launches_exact_fork_on_left_without_focus_change(self):
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        calls = self.calls()
        split = next(c for c in calls if c[:3] == ["herdr", "pane", "split"])
        self.assertIn("--no-focus", split)
        self.assertEqual(split[split.index("--pane") + 1], "w1:p1")
        self.assertEqual(os.path.realpath(split[split.index("--cwd") + 1]), os.path.realpath(self.root))
        swap = next(c for c in calls if c[:3] == ["herdr", "pane", "swap"])
        self.assertEqual(swap[3:], ["--source-pane", "w1:p1", "--target-pane", "w1:p2"])
        launch = next(c for c in calls if c[:3] == ["herdr", "pane", "run"])
        self.assertEqual(launch[3], "w1:p2")
        command = shlex.split(launch[4])
        self.assertEqual(command[:3], ["run-agent", "--profile", "indigo"])
        self.assertIn("--no-update", command)
        self.assertEqual(command[command.index("--agent") + 1], "pi")
        self.assertEqual(command[command.index("--") + 1], "")
        native = command[command.index("--") + 3 :]
        self.assertFalse(any(c[:3] == ["herdr", "agent", "start"] for c in calls))
        self.assertEqual(data["profile"], "indigo")
        self.assertEqual(data["launch_status"], "queued")
        self.assertEqual(native[native.index("--model") + 1], "openai/gpt-6.2-sol")
        snapshot = Path(native[native.index("--fork") + 1])
        self.assertNotEqual(snapshot, self.session)
        self.assertEqual(snapshot.read_bytes(), self.session.read_bytes())
        self.assertNotIn("--continue", native)
        self.assertNotIn("--session", native)
        # The context goes into run-agent's profile context, not a pi flag that Rex
        # won't resume.
        wrapper = command[: command.index("--")]
        context = Path(wrapper[wrapper.index("--append-context") + 1])
        self.assertEqual(context.read_text(), self.context.read_text())
        self.assertNotIn("--append-system-prompt", native)
        self.assertEqual(data["pane_id"], "w1:p2")
        self.assertEqual(data["parent_pane_id"], "w1:p1")
        # Labelled for reuse by find-reviewer.sh, linking back to this run dir.
        run_id = Path(data["run_dir"]).name.removeprefix("run.")
        rename = next(c for c in calls if c[:3] == ["herdr", "pane", "rename"])
        self.assertEqual(rename[3:], ["w1:p2", f"review-and-plan {run_id}"])
        # R4: labelled before the swap and before anything runs in the pane, as in #8.
        order = [c[2] for c in calls if c[:2] == ["herdr", "pane"]]
        self.assertEqual(order, ["split", "rename", "swap", "run"])
        self.assertEqual(data["label"], f"review-and-plan {run_id}")
        reviewer = json.loads((Path(data["run_dir"]) / "reviewer.json").read_text())
        self.assertEqual((reviewer["pane_id"], reviewer["cwd"]), ("w1:p2", str(self.root)))
        self.assertEqual(Path(data["prompt_file"]).read_text(), self.prompt.read_text())
        run_dir = Path(data["run_dir"])
        self.assertEqual(run_dir.stat().st_mode & 0o777, 0o700)
        self.assertEqual(run_dir.parent, Path(f"/tmp/review-and-plan-{os.geteuid()}"))
        self.assertEqual(run_dir.parent.stat().st_mode & 0o7777, 0o700)
        # Submission/wait is a separate agent step, never hidden in the launcher.
        self.assertFalse(any(c[:3] == ["herdr", "agent", "prompt"] for c in calls))

    def test_forks_only_a_small_conversation(self):
        def native_args(result):
            self.assertEqual(result.returncode, 0, result.stderr)
            launch = [c for c in self.calls() if c[:3] == ["herdr", "pane", "run"]][-1]
            command = shlex.split(launch[4])
            return json.loads(result.stdout), command[command.index("--") + 3 :]

        data, native = native_args(self.run_script())  # small session: auto forks
        self.assertTrue(data["forked"])
        self.assertIn("--fork", native)
        # A long session would start over the reviewer's context window.
        self.session.write_text('{"type":"message"}\n' * 30000)
        data, native = native_args(self.run_script())
        self.assertFalse(data["forked"])
        self.assertNotIn("--fork", native)
        self.assertFalse((Path(data["run_dir"]) / "parent.jsonl").exists())
        # --fork never needs no session at all.
        self.env.pop("PI_SESSION_FILE")
        data, native = native_args(self.run_script("--fork", "never"))
        self.assertFalse(data["forked"])

    def use_rex(self):
        for key in ("HERDR_ENV", "HERDR_PANE_ID"):
            self.env.pop(key)
        self.env["REX_BLOCK"] = "block:parent"
        self.env["SHELL"] = "/bin/zsh"

    def test_rex_launches_exact_fork_on_left_without_focus_change(self):
        self.use_rex()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        calls = self.calls()
        self.assertFalse(any(c[0] == "herdr" for c in calls))
        split = next(c for c in calls if c[0] == "rex" and "split" in c)
        self.assertEqual(split[split.index("-b") + 1], "block:parent")
        # Targeting must reach rex, not the launched command after "--".
        self.assertLess(split.index("-b"), split.index("--"))
        self.assertLess(split.index("-s"), split.index("--"))
        self.assertIn("--split=left", split)
        self.assertIn("--focus=false", split)
        self.assertEqual(os.path.realpath(split[split.index("-c") + 1]), os.path.realpath(self.root))
        self.assertIn("--interactive", split)
        wrapper = split[split.index("--") + 1 :]
        # argv passes through unquoted; the pane keeps a shell after the agent exits.
        self.assertEqual(wrapper[:2], ["bash", "-c"])
        self.assertIn('exec "${SHELL:-/bin/bash}" -il', wrapper[2])
        command = wrapper[4:]
        self.assertEqual(command[:3], ["run-agent", "--profile", "indigo"])
        self.assertIn("--no-update", command)
        native = command[command.index("--") + 3 :]
        snapshot = Path(native[native.index("--fork") + 1])
        self.assertEqual(snapshot.read_bytes(), self.session.read_bytes())
        self.assertEqual(native[native.index("--model") + 1], "openai/gpt-6.2-sol")
        self.assertEqual(data["pane_id"], "block:new")
        self.assertEqual(data["parent_pane_id"], "block:parent")
        self.assertEqual(data["backend"], "rex")
        # The reviewer is labelled for reuse, and reviewer.json records its cwd (Rex
        # reports none) for find-reviewer.sh.
        run_id = Path(data["run_dir"]).name.removeprefix("run.")
        # The label is applied by the split itself, before the reviewer starts.
        self.assertEqual(split[split.index("--label") + 1], f"review-and-plan {run_id}")
        self.assertLess(split.index("--label"), split.index("--"))
        self.assertFalse(any(c[:3] == ["rex", "block", "rename"] for c in calls))
        reviewer = json.loads((Path(data["run_dir"]) / "reviewer.json").read_text())
        self.assertEqual((reviewer["pane_id"], reviewer["backend"], reviewer["workspace_id"]),
                         ("block:new", "rex", "session:s1"))
        self.assertEqual(reviewer["cwd"], str(self.root))
        self.assertFalse(any(c[0] == "rex" and "send" in c for c in calls))

    def test_swap_failure_still_reports_pane(self):
        self.env["FAIL_SWAP"] = "1"
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("reviewer pane=w1:p2", result.stderr)
        calls = self.calls()
        self.assertFalse(any(c[:3] == ["herdr", "pane", "run"] for c in calls))
        self.assertFalse(any("close" in c for c in calls))
        for line in result.stderr.splitlines():
            if line.startswith("run_dir="):
                shutil.rmtree(line.removeprefix("run_dir="))

    def test_rename_failure_launches_nothing(self):
        self.env["FAIL_RENAME"] = "1"
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("reviewer pane=w1:p2", result.stderr)
        self.assertFalse(any(c[:3] == ["herdr", "pane", "run"] for c in self.calls()))
        for line in result.stderr.splitlines():
            if line.startswith("run_dir="):
                shutil.rmtree(line.removeprefix("run_dir="))

    def test_rex_start_failure_reports_run_dir(self):
        self.use_rex()
        self.env["FAIL_START"] = "1"
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(sum(c[0] == "rex" and "split" in c for c in self.calls()), 1)
        for line in result.stderr.splitlines():
            if line.startswith("run_dir="):
                shutil.rmtree(line.removeprefix("run_dir="))

    def test_refuses_outside_herdr_and_rex(self):
        self.env.pop("HERDR_ENV")
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not running inside herdr", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_root_validation_failure_prevents_copying_or_pane_creation(self):
        # Deny the real root's mode check without changing a shared live directory.
        find = self.bin / "find"
        find.write_text('#!/bin/bash\nprintf \'["find"]\\n\' >> "$CALL_LOG"\n')
        find.chmod(0o755)
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("0700", result.stderr)
        self.assertNotIn("run_dir=", result.stderr)
        self.assertIn(["find"], self.calls())
        self.assertFalse(any(c[0] == "herdr" for c in self.calls()))

    def test_refuses_outside_herdr(self):
        self.env["HERDR_ENV"] = "0"
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not running inside herdr", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_refuses_missing_exact_session(self):
        self.env.pop("PI_SESSION_FILE")
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("PI_SESSION_FILE", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_refuses_missing_parent_pane(self):
        self.env.pop("HERDR_PANE_ID")
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("HERDR_PANE_ID", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_refuses_unavailable_model_before_splitting(self):
        self.env["NO_MODEL"] = "1"
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no fallback model", result.stderr)
        self.assertFalse(any(c[0] == "herdr" for c in self.calls()))

    def test_refuses_missing_prompt(self):
        self.prompt.unlink()
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--prompt-file", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_refuses_missing_context(self):
        self.context.unlink()
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--context-file", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_start_failure_reports_pane_without_closing_or_retrying(self):
        self.env["FAIL_START"] = "1"
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("w1:p2", result.stderr)
        calls = self.calls()
        self.assertEqual(sum(c[:3] == ["herdr", "pane", "run"] for c in calls), 1)
        self.assertFalse(any("close" in c for c in calls))
        # The diagnostic names the retained run directory for manual recovery.
        for line in result.stderr.splitlines():
            if line.startswith("run_dir="):
                shutil.rmtree(line.removeprefix("run_dir="))

    def test_rejects_unknown_arguments(self):
        result = self.run_script("--bogus")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown argument", result.stderr)
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
