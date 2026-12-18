"""wait-review.sh: when an orchestrator stops waiting for a reviewer."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/wait-review.sh"
MARKER = "REVIEW_AND_PLAN_COMPLETE"

# A fake agent-mux: `status` plays the next scripted status (the last one repeats) and,
# on the step named in WRITE_AT, the reviewer finishes the report.
FAKE_MUX = r"""
import os, sys
cmd = sys.argv[1]
if cmd == "read":
    print("Report: /tmp/elsewhere/review.md\nRecommendation: approve")
    sys.exit(0)
seq = os.environ["STATUSES"].split()
step_file = os.environ["STEP_FILE"]
step = int(open(step_file).read() or 0) if os.path.exists(step_file) else 0
open(step_file, "w").write(str(step + 1))
if os.environ.get("WRITE_AT") == str(step):
    open(os.environ["REPORT"], "w").write("findings\n" + os.environ["MARKER"] + "\n")
print(seq[min(step, len(seq) - 1)])
"""


class WaitReviewTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="wait-review-tests-")
        self.addCleanup(temp.cleanup)
        self.tmp = Path(temp.name)
        (self.tmp / "mux.py").write_text(FAKE_MUX)
        (self.tmp / "mux.sh").write_text(f'exec python3 {self.tmp / "mux.py"} "$@"\n')
        self.report = self.tmp / "review.md"

    def wait(self, statuses, write_at=None, timeout="60", report=None):
        self.report.unlink(missing_ok=True)
        if report is not None:
            self.report.write_text(report)
        env = dict(os.environ, MUX=str(self.tmp / "mux.sh"), STATUSES=statuses,
                   STEP_FILE=str(self.tmp / "step"), REPORT=str(self.report), MARKER=MARKER,
                   WRITE_AT="" if write_at is None else str(write_at))
        r = subprocess.run(["bash", str(SCRIPT), "block:rev", str(self.report),
                            "--interval", "0", "--timeout", timeout],
                           env=env, text=True, capture_output=True, check=False)
        (self.tmp / "step").unlink(missing_ok=True)
        return r.returncode, r.stdout

    def test_outcomes(self):
        # Finishes while working: done as soon as the report is complete.
        self.assertEqual(self.wait("working", write_at=2)[0], 0)
        # Goes idle without the report (e.g. wrote it elsewhere): stop.
        rc, out = self.wait("idle working working idle idle")
        self.assertEqual(rc, 3)
        self.assertIn("idle-without-report", out)
        # A report finished as the pane goes away still counts.
        self.assertEqual(self.wait("working gone", write_at=1)[0], 0)
        # Idle right after submitting isn't the end yet: status can lag.
        self.assertEqual(self.wait("idle idle idle working", write_at=5)[0], 0)
        self.assertEqual(self.wait("blocked")[0], 4)
        self.assertEqual(self.wait("unknown")[0], 4)
        self.assertEqual(self.wait("working", timeout="0")[0], 2)
        # A report without the marker isn't complete.
        self.assertEqual(self.wait("working idle idle", report="findings\n")[0], 3)


if __name__ == "__main__":
    unittest.main()
