"""Rex launch-failure contract for start-task-agent; stub rex/run-agent, real git."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/start-task-agent.sh"


def git(*args, cwd):
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True)


class StartTaskAgentRexTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="start-task-agent-tests-")
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        origin, self.repo = root / "origin.git", root / "demo"
        git("init", "--bare", "-b", "main", str(origin), cwd=root)
        git("clone", "-q", str(origin), str(self.repo), cwd=root)
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty",
            "-m", "init", cwd=self.repo)
        git("push", "-q", "origin", "main", cwd=self.repo)
        git("remote", "set-head", "origin", "main", cwd=self.repo)
        bin_dir = root / "bin"
        bin_dir.mkdir()
        # run-agent: list profiles, or record the argv it was launched with.
        (bin_dir / "run-agent").write_text(
            '#!/usr/bin/env python3\nimport json, os, sys\n'
            'if sys.argv[1:] == ["--list-profiles"]: print("default"); sys.exit()\n'
            'json.dump(sys.argv[1:], open(os.environ["AGENT_LOG"], "w"))\n')
        # rex: record argv; fail session creation unless REX_OK is set.
        (bin_dir / "rex").write_text(
            '#!/usr/bin/env python3\nimport json, os, sys\n'
            'open(os.environ["REX_LOG"], "a").write(json.dumps(sys.argv[1:]) + "\\n")\n'
            'if not os.environ.get("REX_OK"):\n'
            '    sys.stderr.write("rex: server unavailable\\n"); sys.exit(1)\n'
            'if sys.argv[1:2] == ["new"]:\n'
            '    print(json.dumps({"session_id": "session:t1",\n'
            '                      "initial_windows": [{"block_ids": ["block:t1"]}]}))\n')
        for name in ("run-agent", "rex"):
            (bin_dir / name).chmod(0o755)
        self.prompt = root / "prompt.md"
        self.prompt.write_text("do the thing\nsecond line with 'quotes' and $HOME\n")
        self.wt_root = root / "worktrees"
        self.env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}",
                        REX_BLOCK="block:self", WORKTREE_ROOT=str(self.wt_root),
                        REX_LOG=str(root / "rex.jsonl"), AGENT_LOG=str(root / "agent.json"))
        for key in ("HERDR_ENV", "HERDR_PANE_ID"):
            self.env.pop(key, None)

    def run_script(self):
        return subprocess.run(
            ["bash", str(SCRIPT), "--repo", str(self.repo), "--branch", "me/get-1-demo",
             "--prompt-file", str(self.prompt)],
            env=self.env, text=True, capture_output=True, check=False)

    def test_rex_launch_records_session_worktree(self):
        # R1: close-workspace only ends a Rex session together with its recorded worktree.
        state = Path(self.temp.name) / "state"
        self.env.update(REX_OK="1", XDG_STATE_HOME=str(state))
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        out = json.loads(result.stdout)
        self.assertEqual(out["workspace_id"], "session:t1")
        record = json.loads((state / "ai-kit/rex-sessions/session_t1.json").read_text())
        self.assertEqual(record["session_id"], "session:t1")
        self.assertEqual(record["worktree"], os.path.realpath(out["worktree"]))
        self.assertEqual(record["branch"], "me/get-1-demo")

    def test_failed_rex_launch_keeps_worktree_and_explains_recovery(self):
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        wt = self.wt_root / "demo" / "me-get-1-demo"
        self.assertTrue((wt / ".git").exists(), "worktree must be kept for recovery")
        self.assertIn(f"kept worktree {wt} on branch me/get-1-demo", result.stderr)
        self.assertIn("rex ls", result.stderr)
        self.assertIn("rex new", result.stderr)

        # A retry hits the existing branch and points at the Rex recovery, not herdr.
        retry = self.run_script()
        self.assertNotEqual(retry.returncode, 0)
        self.assertIn("branch already exists", retry.stderr)
        self.assertNotIn("herdr worktree open", retry.stderr)
        recover = retry.stderr.split("start the agent there with: ", 1)[1].rstrip(")\n")
        self.assertEqual(recover, result.stderr.split("start the agent with: ", 1)[1].strip())

        # The recovery command launches exactly like the normal path...
        Path(self.env["REX_LOG"]).unlink()
        subprocess.run(["bash", "-c", recover], env={**self.env, "REX_OK": "1"}, check=True)
        rex_args = json.loads(Path(self.env["REX_LOG"]).read_text().splitlines()[0])
        self.assertEqual(rex_args[:5], ["new", "GET-1 demo", "-c", str(wt), "--interactive"])
        launched = rex_args[rex_args.index("--") + 1 :]
        # ...and what Rex would run hands run-agent the prompt by reference (@file),
        # never its contents, which would land in argv (see #8).
        subprocess.run(launched, env={**self.env, "SHELL": "/usr/bin/true"}, check=True)
        agent_args = json.loads(Path(self.env["AGENT_LOG"]).read_text())
        self.assertEqual(agent_args[:5], ["--agent", "pi", "--profile", "default", "--"])
        self.assertEqual(os.path.realpath(agent_args[5].removeprefix("@")),
                         os.path.realpath(self.prompt))
        self.assertTrue(agent_args[5].startswith("@"))
        self.assertNotIn("do the thing", " ".join(agent_args))


if __name__ == "__main__":
    unittest.main()
