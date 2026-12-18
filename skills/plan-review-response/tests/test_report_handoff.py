"""report-handoff.sh: which report path from a reviewer's pane output may be read."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/report-handoff.sh"
MARKER = "REVIEW_AND_PLAN_COMPLETE"
PANE, LABEL = "block:reviewer", "review-and-plan Run1"


class ReportHandoffTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="report-handoff-tests-")
        self.addCleanup(temp.cleanup)
        self.tmp = Path(os.path.realpath(temp.name))
        self.root = self.tmp / "review-root"
        self.root.mkdir(mode=0o700)
        # What start-review.sh and review-and-plan record for this reviewer.
        self.run = self.root / "run.Run1"
        self.run.mkdir(mode=0o700)
        (self.run / "reviewer.json").write_text(json.dumps({"pane_id": PANE}))
        self.report = self.handoff("handoff.good", f"## Findings\nC1 ...\n{MARKER}\n")
        self.record(self.report)

    def handoff(self, name, text):
        d = self.root / name
        d.mkdir(mode=0o700)
        (d / "review.md").write_text(text)
        return d / "review.md"

    def record(self, report):
        with open(self.run / "reviews.jsonl", "a") as f:
            f.write(json.dumps({"report": str(report)}) + "\n")

    def check(self, *report_lines, pane=PANE, label=LABEL):
        out = self.tmp / "pane.txt"
        # The echoed prompt names a report path too; only the last line counts.
        out.write_text("Report: /tmp/echoed-prompt/review.md\n...tool calls...\n" +
                       "".join(f" Report: {p}\n Recommendation: approve\n" for p in report_lines))
        r = subprocess.run(["bash", str(SCRIPT), str(out), pane, label, str(self.root)],
                           text=True, capture_output=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)

    def test_only_the_recorded_complete_report_of_a_verified_reviewer_is_read(self):
        self.assertEqual(self.check(self.report),
                         {"report_file": str(self.report), "report_candidate": None, "report_problem": None})
        # Valid but not the run's recorded review (e.g. another request's): ask first.
        other = self.handoff("handoff.other", f"x\n{MARKER}\n")
        self.assertEqual(self.check(other)["report_candidate"], str(other))
        # Not a verified reviewer (no label, or a label whose run names another pane):
        # Report: lines mean nothing, so ordinary prose reviews keep working.
        none = {"report_file": None, "report_candidate": None, "report_problem": None}
        self.assertEqual(self.check(self.report, label="shell"), none)
        self.assertEqual(self.check(self.report, pane="block:copied-label"), none)
        # ...nor a run dir that's a symlink to metadata elsewhere.
        self.run.rename(self.tmp / "planted-run")
        self.run.symlink_to(self.tmp / "planted-run")
        self.assertEqual(self.check(self.report), none)

    def test_rejected_paths(self):
        outside = self.tmp / "elsewhere/review.md"
        outside.parent.mkdir()
        outside.write_text(f"x\n{MARKER}\n")
        (self.root / "handoff.link").symlink_to(self.report.parent)
        unfinished = self.handoff("handoff.partial", "## Findings\nC1 ...\n")
        for path, problem in ((outside, "isn't a review.md in a handoff folder"),
                              (self.root / "handoff.good/../handoff.good/review.md", "isn't a review.md"),
                              (self.root / "handoff.link/review.md", "isn't a real directory"),
                              (unfinished, "doesn't end with")):
            with self.subTest(path=path):
                result = self.check(path)
                self.assertIsNone(result["report_file"])
                self.assertIsNone(result["report_candidate"])
                self.assertIn(problem, result["report_problem"])


if __name__ == "__main__":
    unittest.main()
