"""find-reviewer contract tests: fake herdr, real private temp root; no live panes."""

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
SCRIPT = SCRIPTS / "find-reviewer.sh"

FAKE_HERDR = """#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
with open(os.environ['CALL_LOG'], 'a') as f:
    f.write(json.dumps(['herdr', *args]) + '\\n')
if args[:2] == ['pane', 'list']:
    print(json.dumps({'result': {'panes': json.load(open(os.environ['FAKE_PANES']))}}))
else:
    sys.exit(2)
"""


class FindReviewerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="find-reviewer-tests-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        (bin_dir / "herdr").write_text(FAKE_HERDR)
        (bin_dir / "herdr").chmod(0o755)
        self.log = self.root / "calls.jsonl"
        self.panes_file = self.root / "panes.json"
        temp_root = subprocess.run(
            ["bash", str(SCRIPTS / "private-temp-root.sh")],
            text=True, capture_output=True, check=True,
        ).stdout.strip()
        self.temp_root = Path(temp_root)
        self.env = dict(
            os.environ,
            PATH=f"{bin_dir}:{os.environ['PATH']}",
            HERDR_ENV="1",
            HERDR_WORKSPACE_ID="w1",
            HERDR_PANE_ID="w1:p1",
            CALL_LOG=str(self.log),
            FAKE_PANES=str(self.panes_file),
        )

    def run_dir(self, run_id, reviews=()):
        d = self.temp_root / f"run.{run_id}"
        d.mkdir(mode=0o700)
        self.addCleanup(shutil.rmtree, d)
        (d / "reviewer.json").write_text("{}")
        if reviews:
            (d / "reviews.jsonl").write_text("".join(json.dumps(r) + "\n" for r in reviews))
        return d

    def pane(self, pane_id, label, status="idle", cwd=None, agent="pi"):
        return {"pane_id": pane_id, "label": label, "cwd": str(cwd or self.repo),
                "agent": agent, "agent_status": status, "workspace_id": "w1"}

    def find(self, *panes):
        self.panes_file.write_text(json.dumps(list(panes)))
        r = subprocess.run(["bash", str(SCRIPT)], env=self.env, cwd=self.repo,
                           text=True, capture_output=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)

    def test_idle_labelled_reviewer_is_reusable_with_last_review(self):
        d = self.run_dir("Abc123", reviews=[{"head": "aaa"}, {"head": "bbb", "pr": "u"}])
        data = self.find(self.pane("w1:p1", None), self.pane("w1:p3", "review-and-plan Abc123"))
        self.assertEqual(data["status"], "reusable")
        self.assertEqual(data["pane_id"], "w1:p3")
        self.assertEqual(data["run_dir"], str(d))
        self.assertEqual(data["last_review"], {"head": "bbb", "pr": "u"})
        # Read-only: only lists panes.
        calls = [json.loads(l) for l in self.log.read_text().splitlines()]
        self.assertEqual(calls, [["herdr", "pane", "list", "--workspace", "w1"]])

    def test_working_reviewer_is_busy_not_reusable(self):
        self.run_dir("Busy1")
        data = self.find(self.pane("w1:p3", "review-and-plan Busy1", status="working"))
        self.assertEqual(data["status"], "busy")
        self.assertEqual(data["agent_status"], "working")

    def test_reusable_preferred_over_busy(self):
        self.run_dir("Busy2")
        self.run_dir("Idle2")
        data = self.find(self.pane("w1:p3", "review-and-plan Busy2", status="working"),
                         self.pane("w1:p4", "review-and-plan Idle2", status="done"))
        self.assertEqual((data["status"], data["pane_id"]), ("reusable", "w1:p4"))

    def test_ignores_unlabelled_other_repo_and_bad_run_id(self):
        self.run_dir("Other3")
        data = self.find(
            self.pane("w1:p2", None),
            self.pane("w1:p3", "review-and-plan Other3", cwd=self.root / "elsewhere"),
            self.pane("w1:p5", "review-and-plan ../../etc"),
            self.pane("w1:p6", "my notes"),
        )
        self.assertEqual(data["status"], "none")
        self.assertIsNone(data["pane_id"])
        self.assertIsNone(data["last_review"])

    def test_run_dir_wiped_at_boot_still_reusable_without_history(self):
        data = self.find(self.pane("w1:p4", "review-and-plan Gone99"))
        self.assertEqual((data["status"], data["pane_id"]), ("reusable", "w1:p4"))
        self.assertEqual(data["run_dir"], str(self.temp_root / "run.Gone99"))
        self.assertIsNone(data["last_review"])

    def test_pane_without_running_pi_is_reported_as_stopped(self):
        self.run_dir("Stop4")
        data = self.find(self.pane("w1:p3", "review-and-plan Stop4", agent=None, status="unknown"))
        self.assertEqual(data["status"], "none")
        self.assertEqual(data["stopped_panes"], ["w1:p3"])

    def test_refuses_outside_herdr(self):
        self.env["HERDR_ENV"] = "0"
        r = subprocess.run(["bash", str(SCRIPT)], env=self.env, cwd=self.repo,
                           text=True, capture_output=True, check=False)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("not running inside herdr", r.stderr)


if __name__ == "__main__":
    unittest.main()
