"""Rex launch-failure contract for start-task-agent; stub rex/run-agent, real git."""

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
        (bin_dir / "run-agent").write_text('#!/bin/sh\necho default\n')
        (bin_dir / "rex").write_text('#!/bin/sh\necho "rex: server unavailable" >&2\nexit 1\n')
        for name in ("run-agent", "rex"):
            (bin_dir / name).chmod(0o755)
        self.prompt = root / "prompt.md"
        self.prompt.write_text("do the thing\n")
        self.wt_root = root / "worktrees"
        self.env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}",
                        REX_BLOCK="block:self", WORKTREE_ROOT=str(self.wt_root))
        for key in ("HERDR_ENV", "HERDR_PANE_ID"):
            self.env.pop(key, None)

    def run_script(self):
        return subprocess.run(
            ["bash", str(SCRIPT), "--repo", str(self.repo), "--branch", "me/get-1-demo",
             "--prompt-file", str(self.prompt)],
            env=self.env, text=True, capture_output=True, check=False)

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
        self.assertIn(f"rex new GET-1\\ demo -c {wt}", retry.stderr)
        self.assertNotIn("herdr worktree open", retry.stderr)


if __name__ == "__main__":
    unittest.main()
