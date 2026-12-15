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

    def dry_run_command(self, *args, env=None):
        r = subprocess.run(
            ["bash", str(RUN_AGENT), "--dry-run", *args],
            text=True, capture_output=True, check=False, env=env,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        return next(
            line for line in r.stdout.splitlines() if line.startswith("[dry-run] command:")
        )

    def pi_command(self, with_extension, *agent_flags):
        agent_dir = Path(tempfile.mkdtemp(dir=self.root))
        (agent_dir / "extensions").mkdir()
        if with_extension:
            (agent_dir / "extensions/run-agent-context.ts").write_text("")
        env = dict(os.environ, PI_CODING_AGENT_DIR=str(agent_dir))
        args = ["--agent", "pi", "--profile", "indigo", "--", "hi"]
        if agent_flags:
            args += ["--", *agent_flags]
        return self.dry_run_command(*args, env=env)

    def assert_no_profile_text(self, command):
        self.assertNotIn("prefly", command)  # the indigo profile mentions prefly.sh
        self.assertNotIn("AGENTS Core", command)

    def test_pi_with_extension_gets_context_id(self):
        command = self.pi_command(True)
        self.assertRegex(command, r"RUN_AGENT_CONTEXT_ID=[0-9a-f]{16} pi\b")
        # pi repeats --append-system-prompt in its resume report, which Rex won't trust.
        self.assertNotIn("--append-system-prompt", command)
        self.assert_no_profile_text(command)

    def test_appended_context_joins_the_profile_context(self):
        extra = self.root / "extra.md"
        extra.write_text("REVIEWER-ROLE-CANARY\n")
        agent_dir = Path(tempfile.mkdtemp(dir=self.root))
        (agent_dir / "extensions").mkdir()
        (agent_dir / "extensions/run-agent-context.ts").write_text("")
        r = subprocess.run(
            ["bash", str(RUN_AGENT), "--dry-run", "--agent", "pi", "--profile", "indigo",
             "--append-context", str(extra), "--", "hi"],
            text=True, capture_output=True, check=False,
            env=dict(os.environ, PI_CODING_AGENT_DIR=str(agent_dir)),
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("REVIEWER-ROLE-CANARY", r.stdout)  # in the composed context
        command = next(l for l in r.stdout.splitlines() if l.startswith("[dry-run] command:"))
        self.assertRegex(command, r"RUN_AGENT_CONTEXT_ID=[0-9a-f]{16} pi\b")
        self.assertNotIn("REVIEWER-ROLE-CANARY", command)

    def test_pi_without_extension_gets_temp_file_by_path(self):
        command = self.pi_command(False)
        self.assertIn("--append-system-prompt /tmp/agent-context.", command)
        self.assertNotIn("RUN_AGENT_CONTEXT_ID", command)
        self.assert_no_profile_text(command)

    def test_pi_falls_back_to_flag_when_extension_wont_load(self):
        for flags in (["-ne"], ["--no-extensions"], ["--agent-dir", "/elsewhere"], ["--agent-dir=/elsewhere"]):
            with self.subTest(flags=flags):
                command = self.pi_command(True, *flags)
                self.assertIn("--append-system-prompt /tmp/agent-context.", command)
                self.assertNotIn("RUN_AGENT_CONTEXT_ID", command)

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
