"""The pi run-agent-context extension, driven through a fake pi API under Node.

Each case runs one pi process: a list of session starts, each followed by one agent
run. Synthetic context files only; no model calls.
"""

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXTENSION = ROOT / "extensions/pi/run-agent-context.ts"
NODE = shutil.which("node")
ID = "0123456789abcdef"
OTHER = "fedcba9876543210"

HARNESS = r"""
const [extension, sessions] = [process.argv[2], JSON.parse(process.argv[3])];
const mod = await import(extension);
const out = [];
for (const branch of sessions) {
  const handlers = {}, appended = [], warnings = [];
  mod.default({ on: (e, h) => (handlers[e] = h), appendEntry: (type, data) => appended.push({ type, data }) });
  handlers.session_start({}, {
    sessionManager: { getBranch: () => branch },
    ui: { notify: (msg, level) => warnings.push(level) },
  });
  const event = { systemPromptOptions: { sections: {} } };
  handlers.before_agent_start(event);
  out.push({ section: event.systemPromptOptions.sections.agent_context ?? null, appended, warnings,
             env: process.env.RUN_AGENT_CONTEXT_ID ?? null });
}
console.log(JSON.stringify(out));
"""


def node_strips_types():
    if not NODE:
        return False
    r = subprocess.run([NODE, "--experimental-strip-types", "--no-warnings", "-e", "1"],
                       capture_output=True, check=False)
    return r.returncode == 0


def entry(data):
    return {"type": "custom", "customType": "run-agent-context", "data": data}


@unittest.skipUnless(node_strips_types(), "needs node with --experimental-strip-types")
class RunAgentContextTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="run-agent-context-tests-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.home = self.root / "home"
        self.cache = self.home / ".local/state/run-agent"
        self.cache.mkdir(parents=True)
        (self.cache / f"context-{ID}.md").write_text("PROFILE")
        (self.cache / f"context-{OTHER}.md").write_text("OTHER")
        self.harness = self.root / "harness.mjs"
        self.harness.write_text(HARNESS)

    def run_pi(self, sessions, launched=None):
        # The state directory ignores XDG_STATE_HOME, which a restarted terminal may lack.
        env = dict(os.environ, HOME=str(self.home), XDG_STATE_HOME=str(self.root / "elsewhere"))
        env.pop("RUN_AGENT_CONTEXT_ID", None)
        if launched:
            env["RUN_AGENT_CONTEXT_ID"] = launched
        r = subprocess.run(
            [NODE, "--experimental-strip-types", "--no-warnings", str(self.harness), str(EXTENSION),
             json.dumps(sessions)],
            env=env, text=True, capture_output=True, check=False,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)

    def test_launch_applies_and_records_the_id(self):
        [run] = self.run_pi([[]], launched=ID)
        self.assertEqual(run["section"], "PROFILE")
        self.assertEqual(run["appended"], [{"type": "run-agent-context", "data": {"id": ID}}])
        self.assertIsNone(run["env"])  # not inherited by programs pi starts

    def test_resume_without_launch_uses_the_record(self):
        [run] = self.run_pi([[entry({"id": ID})]])
        self.assertEqual(run["section"], "PROFILE")
        self.assertEqual(run["appended"], [])

    def test_new_session_after_resume_keeps_the_context(self):
        # Rex ran `pi --session <id>`, then the user started /new in the same process.
        resumed, new = self.run_pi([[entry({"id": ID})], []])
        self.assertEqual(resumed["section"], "PROFILE")
        self.assertEqual(new["section"], "PROFILE")
        self.assertEqual(new["appended"], [{"type": "run-agent-context", "data": {"id": ID}}])

    def test_resume_into_another_session_keeps_its_own_profile(self):
        # /resume from a session with one profile into a session with another.
        first, second = self.run_pi([[entry({"id": ID})], [entry({"id": OTHER})]])
        self.assertEqual(first["section"], "PROFILE")
        self.assertEqual(second["section"], "OTHER")
        self.assertEqual(second["appended"], [])  # its record is left as it was

    def test_launch_into_an_existing_session_records_the_launched_profile(self):
        # run-agent --profile X -- "" -- --session <id> of a session recorded with Y.
        launch, new = self.run_pi([[entry({"id": OTHER})], [entry({"id": OTHER})]], launched=ID)
        self.assertEqual(launch["section"], "PROFILE")
        self.assertEqual(launch["appended"], [{"type": "run-agent-context", "data": {"id": ID}}])
        self.assertEqual(new["section"], "OTHER")  # the launch only applies to its own session

    def test_older_path_record_in_the_state_dir_is_accepted(self):
        [run] = self.run_pi([[entry({"file": str(self.cache / f"context-{ID}.md")})]])
        self.assertEqual(run["section"], "PROFILE")

    def test_records_naming_other_files_are_never_read(self):
        outside = self.root / "outside.txt"
        outside.write_text("SECRET")
        link_id = "1111111111111111"
        (self.cache / f"context-{link_id}.md").symlink_to(outside)
        for data in ({"file": str(outside)}, {"id": "../../outside"}, {"id": link_id},
                     {"file": str(self.cache / "context-x.md")}):
            with self.subTest(data=data):
                [run] = self.run_pi([[entry(data)]])
                self.assertIsNone(run["section"])
                self.assertIn("warning", run["warnings"])

    def test_missing_context_file_is_not_applied(self):
        [run] = self.run_pi([[]], launched="aaaaaaaaaaaaaaaa")
        self.assertIsNone(run["section"])
        self.assertIn("warning", run["warnings"])

    def test_malformed_launch_id_is_ignored(self):
        [run] = self.run_pi([[]], launched="../outside")
        self.assertIsNone(run["section"])
        self.assertEqual(run["appended"], [])


if __name__ == "__main__":
    unittest.main()
