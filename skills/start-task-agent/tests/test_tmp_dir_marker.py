"""claim_tmp_dir never takes over a temp dir claimed by another live worktree."""

import subprocess
import tempfile
import unittest
from pathlib import Path

HELPER = Path(__file__).resolve().parents[1] / "scripts/tmp-dir-marker.sh"


class ClaimTmpDirTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="tmp-dir-marker-tests-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.dir = self.root / "jli-get-1-thing"
        self.wt = self.root / "wt-new"
        self.wt.mkdir()
        self.marker = self.dir / ".workspace"

    def claim(self):
        return subprocess.run(
            ["bash", "-c", 'source "$0"; claim_tmp_dir "$1" "$2"',
             str(HELPER), str(self.dir), str(self.wt)],
            text=True, capture_output=True, check=False,
        )

    def test_new_dir_is_claimed(self):
        r = self.claim()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.marker.read_text(), f"{self.wt}\n")

    def test_unmarked_dir_with_prompt_is_claimed(self):
        self.dir.mkdir()
        (self.dir / "prompt.md").write_text("task")
        self.assertEqual(self.claim().returncode, 0)
        self.assertEqual(self.marker.read_text(), f"{self.wt}\n")

    def test_dir_of_another_live_worktree_is_not_taken(self):
        other = self.root / "wt-other"
        other.mkdir()
        self.dir.mkdir()
        self.marker.write_text(f"{other}\n")
        r = self.claim()
        self.assertEqual(r.returncode, 1)
        self.assertIn("belongs to", r.stderr)
        self.assertEqual(self.marker.read_text(), f"{other}\n")

    def test_marker_of_removed_worktree_is_replaced(self):
        self.dir.mkdir()
        self.marker.write_text(f"{self.root / 'gone'}\n")
        self.assertEqual(self.claim().returncode, 0)
        self.assertEqual(self.marker.read_text(), f"{self.wt}\n")

    def test_symlinked_dir_is_declined(self):
        target = self.root / "elsewhere"
        target.mkdir()
        self.dir.symlink_to(target)
        self.assertEqual(self.claim().returncode, 1)
        self.assertFalse((target / ".workspace").exists())


if __name__ == "__main__":
    unittest.main()
