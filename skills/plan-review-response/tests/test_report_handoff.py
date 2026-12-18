"""report-handoff.sh: which report path from a reviewer's pane output may be read."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/report-handoff.sh"
MARKER = "REVIEW_AND_PLAN_COMPLETE"


class ReportHandoffTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="report-handoff-tests-")
        self.addCleanup(temp.cleanup)
        self.tmp = Path(os.path.realpath(temp.name))
        self.root = self.tmp / "review-root"
        self.root.mkdir(mode=0o700)
        self.report = self.handoff("handoff.good", f"## Findings\nC1 ...\n{MARKER}\n")

    def handoff(self, name, text):
        d = self.root / name
        d.mkdir(mode=0o700)
        (d / "review.md").write_text(text)
        return d / "review.md"

    def check(self, *report_lines):
        out = self.tmp / "pane.txt"
        # The echoed prompt names a report path too; only the last line counts.
        out.write_text("Report: /tmp/echoed-prompt/review.md\n...tool calls...\n" +
                       "".join(f" Report: {p}\n Recommendation: approve\n" for p in report_lines))
        r = subprocess.run(["bash", str(SCRIPT), str(out), str(self.root)],
                           text=True, capture_output=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)

    def test_only_a_complete_report_in_a_private_handoff_folder_is_accepted(self):
        self.assertEqual(self.check(self.report), {"report_file": str(self.report), "report_problem": None})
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
                self.assertIn(problem, result["report_problem"])


if __name__ == "__main__":
    unittest.main()
