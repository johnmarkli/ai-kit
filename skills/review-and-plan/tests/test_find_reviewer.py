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


# Rex: labelled blocks from FAKE_BLOCKS; every pane shows an idle pi editor whose
# title is owned by a live, non-shell process.
FAKE_REX = r"""#!/usr/bin/env python3
import json, os, sys
argv = sys.argv[1:]
args, i = [], 0
while i < len(argv):          # drop -s/-b targeting
    if argv[i] in ('-s', '-b'):
        i += 2
        continue
    args.append(argv[i]); i += 1
if args[:2] == ['block', 'ls']:
    print(json.dumps({'blocks': json.load(open(os.environ['FAKE_BLOCKS']))}))
elif args[:1] == ['capture']:
    border = '\u2500' * 20
    print(f'{border}\n\n{border}\n~/repo\nstats\n', end='')
elif args[:2] == ['do', 'com.superlogical.terminal.title']:
    title = os.environ.get('PI_TITLE', '\u03c0 - repo')
    print(json.dumps({'title': title, 'owner': {'pid': int(os.environ['OWNER_PID'])}}))
elif args[:2] == ['session', 'inspect']:
    print(json.dumps({'session_id': 'session:s1'}))
elif args[:1] == ['whoami']:  # a local server; every pane runs on its host
    print(json.dumps({'endpoint': 'unix:///tmp/rex.sock', 'host_id': 'host:local'}))
elif args[:2] == ['block', 'inspect']:
    print(json.dumps({'block': {'host_id': 'host:local'}}))
else:
    sys.exit(2)
"""


class FindReviewerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="find-reviewer-tests-")
        self.addCleanup(self.temp.cleanup)
        # Resolve symlinks (macOS /var -> /private/var): bash reports the physical $PWD.
        self.root = Path(self.temp.name).resolve()
        self.repo = self.root / "repo"
        self.repo.mkdir()
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        for name, fake in (("herdr", FAKE_HERDR), ("rex", FAKE_REX)):
            (bin_dir / name).write_text(fake)
            (bin_dir / name).chmod(0o755)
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
            OWNER_PID=str(os.getpid()),
        )
        # Tests may run inside Rex; the herdr cases opt out of it explicitly.
        self.env.pop("REX_BLOCK", None)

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

    def find_rex(self, blocks):
        self.env.pop("HERDR_ENV")
        self.env.pop("HERDR_PANE_ID")
        self.env.update(REX_BLOCK="block:self", FAKE_BLOCKS=str(self.root / "blocks.json"))
        (self.root / "blocks.json").write_text(json.dumps(
            [{"block_id": b, "label": l, "creator_name": "com.superlogical.terminal"}
             for b, l in blocks]))
        r = subprocess.run(["bash", str(SCRIPT)], env=self.env, cwd=self.repo,
                           text=True, capture_output=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)

    def rex_reviewer(self, run_id, pane, **overrides):
        d = self.run_dir(run_id, reviews=[{"head": "abc"}])
        meta = {"pane_id": pane, "backend": "rex", "workspace_id": "session:s1",
                "cwd": str(self.repo), **overrides}
        (d / "reviewer.json").write_text(json.dumps(meta))
        return d

    def test_rex_reuses_reviewer_whose_identity_matches(self):
        self.rex_reviewer("RexOurs1", "block:ours")
        self.rex_reviewer("RexOther1", "block:other", cwd=str(self.root / "elsewhere"))
        out = self.find_rex([("block:self", "shell"),
                             ("block:other", "review-and-plan RexOther1"),
                             ("block:ours", "review-and-plan RexOurs1")])
        self.assertEqual((out["status"], out["pane_id"], out["agent_status"]),
                         ("reusable", "block:ours", "idle"))
        self.assertEqual(out["last_review"], {"head": "abc"})

    def test_rex_rejects_copied_or_mismatched_identity(self):
        # R3: the label alone proves nothing; reviewer.json must name this exact pane,
        # backend and session.
        for run_id, overrides in (("RexCopy1", {"pane_id": "block:original"}),
                                  ("RexBack1", {"backend": "herdr"}),
                                  ("RexSess1", {"workspace_id": "session:other"})):
            with self.subTest(run_id=run_id):
                self.rex_reviewer(run_id, "block:ours", **overrides)
                out = self.find_rex([("block:ours", f"review-and-plan {run_id}")])
                self.assertEqual((out["status"], out["pane_id"]), ("none", None))
                self.env.update(HERDR_ENV="1", HERDR_PANE_ID="w1:p1")  # reset for find_rex

    def test_rex_accepts_named_pi_session_title(self):
        # T2: pi titles a named session "π - <name> - <folder>".
        self.rex_reviewer("RexNamed1", "block:ours")
        self.env["PI_TITLE"] = "\u03c0 - review of PR 8 - repo"
        out = self.find_rex([("block:ours", "review-and-plan RexNamed1")])
        self.assertEqual((out["status"], out["pane_id"]), ("reusable", "block:ours"))

    def test_rex_rejects_pi_titled_for_another_folder(self):
        # A repurposed block: pi now runs elsewhere, under the old label.
        self.rex_reviewer("RexMoved1", "block:ours")
        self.env["PI_TITLE"] = "\u03c0 - some-other-repo"
        out = self.find_rex([("block:ours", "review-and-plan RexMoved1")])
        self.assertEqual((out["status"], out["pane_id"]), ("none", None))

    def test_rex_skips_reviewer_whose_run_dir_is_gone(self):
        out = self.find_rex([("block:gone", "review-and-plan RexGone1")])
        self.assertEqual((out["status"], out["pane_id"]), ("none", None))

    def test_herdr_pane_without_cwd_is_not_eligible(self):
        # reviewer.json is a Rex-only fallback; herdr must report the pane's cwd.
        d = self.run_dir("NoCwd1")
        (d / "reviewer.json").write_text(json.dumps({"cwd": str(self.repo)}))
        pane = self.pane("w1:p4", "review-and-plan NoCwd1")
        pane["cwd"] = None
        out = self.find(pane)
        self.assertEqual((out["status"], out["pane_id"]), ("none", None))

    def test_refuses_outside_herdr(self):
        self.env["HERDR_ENV"] = "0"
        r = subprocess.run(["bash", str(SCRIPT)], env=self.env, cwd=self.repo,
                           text=True, capture_output=True, check=False)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("not running inside herdr", r.stderr)


if __name__ == "__main__":
    unittest.main()
