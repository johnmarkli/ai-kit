"""Agent launches keep prompt and profile text out of argv (dry runs only).

Inlined text in argv lets a stray `pkill -f <word>` in any workspace match and kill
an agent session; this happened with a prompt mentioning prefly.sh.
"""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RUN_AGENT = ROOT / "scripts/run-agent.sh"
START_TASK = ROOT / "skills/start-task-agent/scripts/start-task-agent.sh"
MARKER = "argv-canary-prefly.sh"


@unittest.skipUnless(shutil.which("yq"), "run-agent needs yq")
class AgentArgvTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="agent-argv-tests-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.prompt = self.root / "prompt.md"
        self.prompt.write_text(f"Task: run {MARKER} and report.\n")

    def dry_run_command(self, *args):
        r = subprocess.run(
            ["bash", str(RUN_AGENT), "--dry-run", *args],
            text=True, capture_output=True, check=False,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        return next(
            line for line in r.stdout.splitlines() if line.startswith("[dry-run] command:")
        )

    def test_pi_gets_context_by_path_not_contents(self):
        command = self.dry_run_command("--agent", "pi", "--profile", "indigo", "--", "hi")
        self.assertIn("--append-system-prompt /tmp/agent-context.", command)
        self.assertNotIn("prefly", command)  # the indigo profile mentions prefly.sh
        self.assertNotIn("AGENTS Core", command)

    def test_start_task_agent_passes_prompt_by_reference(self):
        repo = self.root / "repo"
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        (bin_dir / "run-agent").symlink_to(RUN_AGENT)
        env = dict(os.environ, HERDR_ENV="1", PATH=f"{bin_dir}:{os.environ['PATH']}")
        if not shutil.which("herdr", path=env["PATH"]):
            (bin_dir / "herdr").write_text("#!/bin/sh\nexit 0\n")
            (bin_dir / "herdr").chmod(0o755)
        for agent, expected in (("pi", f"@{self.prompt}"), ("claude", "Read\\ ")):
            r = subprocess.run(
                ["bash", str(START_TASK), "--repo", str(repo), "--branch", "t/argv-test",
                 "--prompt-file", str(self.prompt), "--agent", agent, "--dry-run"],
                env=env, text=True, capture_output=True, check=False,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            run = next(line for line in r.stdout.splitlines() if line.startswith("run:"))
            self.assertIn(expected, run)
            self.assertNotIn(MARKER, run)


if __name__ == "__main__":
    unittest.main()
