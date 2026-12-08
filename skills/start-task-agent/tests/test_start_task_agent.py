"""Rex launch, record and resume contract for start-task-agent; stub rex/run-agent, real git."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/start-task-agent.sh"

# rex: record argv; fail everything unless REX_OK is set, and tab/session creation with
# REX_LAUNCH_FAIL. Sessions/tabs for `ls` / `window ls` come from REX_WINDOWS (JSON).
FAKE_REX = r"""#!/usr/bin/env python3
import json, os, sys
a = sys.argv[1:]
open(os.environ["REX_LOG"], "a").write(json.dumps(a) + "\n")
if not os.environ.get("REX_OK"):
    sys.stderr.write("rex: server unavailable\n"); sys.exit(1)
wins = json.loads(os.environ.get("REX_WINDOWS", "{}"))
if a[:1] == ["new"] or a[:2] == ["window", "new"]:
    if os.environ.get("REX_LAUNCH_FAIL"): sys.exit(1)
    # A gated task launch: the tab's wrapper reports its pid into the gate dir.
    if "agent-mux" in a and os.path.isdir(a[a.index("agent-mux") + 1]):
        open(os.path.join(a[a.index("agent-mux") + 1], "pid"), "w").write("999999")
    if a[:1] == ["new"]:
        print(json.dumps({"session_id": "session:t1",
                          "initial_windows": [{"window_id": "window:n1", "block_ids": ["block:t1"]}]}))
    else:
        print(json.dumps({"window_id": os.environ.get("REX_NEW_WINDOW", "window:w1"),
                          "block_ids": ["block:w1"]}))
elif a[:2] == ["session", "inspect"]:
    if a[2] == "missing": sys.exit(1)
    print(json.dumps({"session_id": a[2] if a[2].startswith("session:") else "session:shared",
                      "label": a[2]}))
elif a[:1] == ["ls"]:
    print(json.dumps({"sessions": [{"session_id": s} for s in wins]}))
elif a[:2] == ["window", "ls"]:
    print(json.dumps({"windows": [{"window_id": w} for w in wins[a[a.index("-s") + 1]]]}))
elif a[:2] == ["block", "ls"] and os.environ.get("OLD_TAB_PI"):
    # The old tab holds one pi pane in state OLD_TAB_PI (working / idle).
    print(json.dumps({"blocks": [{"block_id": "block:old", "label": "",
                                  "creator_name": "com.superlogical.terminal"}]}))
elif a[:1] == ["capture"]:
    border = "\u2500" * 20
    ui = f"{border}\n\n{border}\n~/wt\nstats\n"
    print(("\u283c Working... (esc to interrupt)\n" if os.environ["OLD_TAB_PI"] == "working" else "") + ui, end="")
elif a[:1] == ["do"] and "com.superlogical.terminal.title" in a:
    print(json.dumps({"title": "\u03c0 - wt", "owner": {"pid": int(os.environ["OWNER_PID"])}}))
elif a[:1] == ["whoami"]:
    print(json.dumps({"endpoint": "unix:///tmp/rex.sock", "host_id": "h"}))
elif a[:2] == ["block", "inspect"]:
    target = a[-2] if a[-1] == "--json" else a[-1]
    if target in os.environ.get("GONE_BLOCKS", "").split(",") or (
            target == "block:w1" and os.path.exists(os.environ["REX_LOG"] + ".closed")):
        sys.stderr.write(f'Error: block target "{target}" not found\n'); sys.exit(3)
    print(json.dumps({"block": {"host_id": "h", "window_id": "window:self"}}))
"""


# lsof -FpRcn listing PROCS ([[pid, ppid, command, cwd], ...] JSON); none once the fake
# rex has closed a tab (the old agent went with it).
FAKE_LSOF = r"""#!/usr/bin/env python3
import json, os
import os as _os, subprocess as _sp
# The caller's ancestors (cwd /): a real listing always includes its own process.
_pid = _os.getppid()
while _pid > 1:
    print(f"p{_pid}\nR0\ncancestor\nfcwd\nn/")
    _out = _sp.run(["ps", "-o", "ppid=", "-p", str(_pid)], capture_output=True, text=True).stdout.strip()
    _pid = int(_out) if _out else 0
if not os.path.exists(os.environ["REX_LOG"] + ".closed"):
    for pid, ppid, cmd, cwd in json.loads(os.environ.get("PROCS", "[]")):
        print(f"p{pid}\nR{ppid}\nc{cmd}\nfcwd\nn{cwd}")
"""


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
        # run-agent: list profiles, or record the argv it was launched with.
        (bin_dir / "run-agent").write_text(
            '#!/usr/bin/env python3\nimport json, os, sys\n'
            'if sys.argv[1:] == ["--list-profiles"]: print("default"); sys.exit()\n'
            'json.dump(sys.argv[1:], open(os.environ["AGENT_LOG"], "w"))\n')
        (bin_dir / "rex").write_text(FAKE_REX)
        (bin_dir / "lsof").write_text(FAKE_LSOF)
        for name in ("run-agent", "rex", "lsof"):
            (bin_dir / name).chmod(0o755)
        self.prompt = root / "prompt.md"
        self.prompt.write_text("do the thing\nsecond line with 'quotes' and $HOME\n")
        self.wt_root = root / "worktrees"
        self.wt = self.wt_root / "demo" / "me-get-1-demo"
        self.state = root / "state"
        self.env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}",
                        REX_BLOCK="block:self", WORKTREE_ROOT=str(self.wt_root),
                        XDG_STATE_HOME=str(self.state),
                        REX_LOG=str(root / "rex.jsonl"), AGENT_LOG=str(root / "agent.json"))
        for key in ("HERDR_ENV", "HERDR_PANE_ID"):
            self.env.pop(key, None)

    def run_script(self, *extra, new=True):
        args = ["--repo", str(self.repo), "--branch", "me/get-1-demo"] if new else []
        return subprocess.run(
            ["bash", str(SCRIPT), *args, "--prompt-file", str(self.prompt), *extra],
            env=self.env, text=True, capture_output=True, check=False)

    def rex_calls(self):
        return [json.loads(line) for line in Path(self.env["REX_LOG"]).read_text().splitlines()]

    def record(self, window):
        path = self.state / f"ai-kit/rex-sessions/{window.replace(':', '_')}.json"
        return json.loads(path.read_text()) if path.exists() else None

    def test_new_session_records_its_tab(self):
        self.env["REX_OK"] = "1"
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        out = json.loads(result.stdout)
        self.assertEqual((out["workspace_id"], out["window_id"], out["recorded"]),
                         ("session:t1", "window:n1", True))
        new = next(c for c in self.rex_calls() if c[:1] == ["new"])
        self.assertEqual(new[new.index("--window") + 1], "GET-1 demo")  # C5
        record = self.record("window:n1")
        self.assertEqual((record["session_id"], record["worktree"], record["branch"]),
                         ("session:t1", os.path.realpath(out["worktree"]), "me/get-1-demo"))

    def test_session_opens_a_named_tab_and_records_it(self):
        self.env["REX_OK"] = "1"
        result = self.run_script("--session", "scheduling indy")
        self.assertEqual(result.returncode, 0, result.stderr)
        out = json.loads(result.stdout)
        self.assertEqual((out["workspace_id"], out["window_id"], out["pane_id"], out["label"]),
                         ("session:shared", "window:w1", "block:w1", "GET-1 demo"))
        calls = self.rex_calls()
        self.assertFalse(any(c[:1] == ["new"] for c in calls), "must not create a session")
        tab = next(c for c in calls if c[:2] == ["window", "new"])
        self.assertEqual(tab[2:5], ["GET-1 demo", "-s", "session:shared"])
        self.assertEqual(self.record("window:w1")["session_id"], "session:shared")

    def test_refused_record_fails_the_launch_without_starting_the_agent(self):
        # C1/C3: the tab opened but couldn't be recorded, so its agent never started.
        self.env["REX_OK"] = "1"
        (self.state / "ai-kit/rex-sessions").mkdir(parents=True)
        (self.state / "ai-kit/rex-sessions").chmod(0o755)  # not private: registration refuses
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("agent was not started", result.stderr)
        self.assertIn("its agent didn't start", result.stderr)
        self.assertIn("--resume", result.stderr)
        self.assertTrue((self.wt / ".git").exists())

    def test_resume_refuses_while_a_close_is_in_progress(self):
        # C7: never close or replace a tab close-workspace is still closing.
        self.env["REX_OK"] = "1"
        self.run_script("--session", "session:shared")
        rec = self.state / "ai-kit/rex-sessions/window_w1.json"
        rec.write_text(json.dumps({**json.loads(rec.read_text()), "closing": True}))
        Path(self.env["REX_LOG"]).unlink()
        result = self.run_script("--resume", str(self.wt), "--close-old-tab", new=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is being closed", result.stderr)
        calls = self.rex_calls() if Path(self.env["REX_LOG"]).exists() else []
        self.assertFalse(any(c[:2] in (["window", "close"], ["window", "new"]) or c[:1] == ["new"]
                             for c in calls))

    def test_unknown_session_is_refused(self):
        self.env["REX_OK"] = "1"
        result = self.run_script("--session", "missing")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no such Rex session", result.stderr)
        self.assertFalse(self.wt.exists())

    def test_failed_launch_keeps_worktree_and_recovers_with_resume(self):
        self.env.update(REX_OK="1", REX_LAUNCH_FAIL="1")
        for extra, launched in (([], ["new"]), (["--session", "scheduling indy"], ["window", "new"])):
            with self.subTest(extra=extra):
                result = self.run_script(*extra)
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue((self.wt / ".git").exists(), "worktree must be kept for recovery")
                self.assertIn(f"kept worktree {self.wt} on branch me/get-1-demo", result.stderr)
                recover = result.stderr.split("relaunch the agent with: ", 1)[1].strip()
                self.assertIn("--resume", recover)
                # A retry hits the existing branch and points at the same recovery.
                retry = self.run_script(*extra)
                self.assertIn("branch already exists", retry.stderr)
                self.assertIn(recover, retry.stderr)
                # The recovery relaunches into a (recorded) tab without recreating anything.
                Path(self.env["REX_LOG"]).unlink()
                ok = subprocess.run(["bash", "-c", recover], env={**self.env, "REX_LAUNCH_FAIL": ""},
                                    text=True, capture_output=True)
                self.assertEqual(ok.returncode, 0, ok.stderr)
                out = json.loads(ok.stdout)
                self.assertEqual(self.record(out["window_id"])["worktree"], os.path.realpath(self.wt))
                calls = self.rex_calls()
                self.assertTrue(any(c[:len(launched)] == launched for c in calls))
                # ...and hands run-agent the prompt by reference (@file), never its contents.
                launch = next(c for c in calls if c[:len(launched)] == launched)
                subprocess.run(launch[launch.index("--") + 1:],
                               env={**self.env, "SHELL": "/usr/bin/true"}, check=True)
                agent_args = json.loads(Path(self.env["AGENT_LOG"]).read_text())
                self.assertEqual(agent_args[:5], ["--agent", "pi", "--profile", "default", "--"])
                self.assertTrue(agent_args[5].startswith("@"))
                self.assertNotIn("do the thing", " ".join(agent_args))
                subprocess.run(["git", "-C", str(self.repo), "worktree", "remove", str(self.wt)],
                               check=True)
                subprocess.run(["git", "-C", str(self.repo), "branch", "-D", "me/get-1-demo"],
                               check=True, capture_output=True)
                for f in (self.state / "ai-kit/rex-sessions").glob("*.json"):
                    f.unlink()

    def test_resume_returns_to_the_previous_tabs_session_and_moves_the_record(self):
        self.env["REX_OK"] = "1"
        self.assertEqual(self.run_script("--session", "session:shared").returncode, 0)
        self.assertEqual(self.record("window:w1")["session_id"], "session:shared")
        # The agent crashed and its tab was closed; the session it was in still exists.
        self.env["REX_WINDOWS"] = json.dumps({"session:shared": [], "session:other": []})
        self.env["GONE_BLOCKS"] = "block:w1"
        Path(self.env["REX_LOG"]).unlink()
        self.env["REX_NEW_WINDOW"] = "window:w2"
        result = self.run_script("--resume", str(self.wt), new=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        tab = next(c for c in self.rex_calls() if c[:2] == ["window", "new"])
        self.assertEqual(tab[2:5], ["GET-1 demo", "-s", "session:shared"])
        self.assertFalse(any(c[:2] == ["worktree", "add"] for c in self.rex_calls()))
        # One tab per worktree: the record moved to the new tab.
        self.assertIsNone(self.record("window:w1"))
        self.assertEqual(self.record("window:w2")["session_id"], "session:shared")
        self.assertEqual(json.loads(result.stdout)["window_id"], "window:w2")

    def test_resume_refuses_while_the_worktree_is_in_use(self):
        # The old agent (in its tab, even if that tab moved) still works in the worktree.
        self.env["REX_OK"] = "1"
        self.run_script("--session", "session:shared")
        self.env["REX_WINDOWS"] = json.dumps({"session:shared": [], "session:other": ["window:w1"]})
        self.env["REX_NEW_WINDOW"] = "window:w2"
        self.env["PROCS"] = json.dumps([[1, 0, "launchd", "/"], [500, 1, "pi", os.path.realpath(self.wt)]])
        Path(self.env["REX_LOG"]).unlink()
        result = self.run_script("--resume", str(self.wt), new=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("still in use by: 500 pi", result.stderr)
        self.assertIn("old agent's tab window:w1", result.stderr)
        self.assertFalse(any(c[:2] in (["window", "new"], ["window", "close"]) for c in self.rex_calls()))
        # A busy pi there is never stopped, even with --close-old-tab.
        self.env.update(OLD_TAB_PI="working", OWNER_PID=str(os.getpid()))
        result = self.run_script("--resume", str(self.wt), "--close-old-tab", new=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("busy or holds unsent text", result.stderr)
        self.assertFalse(any(c[:2] == ["window", "close"] for c in self.rex_calls()))
        # An idle (or crashed) agent's tab is closed, the worktree is free, the new tab starts.
        self.env["OLD_TAB_PI"] = "idle"
        rex = Path(self.env["PATH"].split(":")[0]) / "rex"
        rex.write_text(rex.read_text().replace(
            'wins = json.loads(os.environ.get("REX_WINDOWS", "{}"))',
            'wins = json.loads(os.environ.get("REX_WINDOWS", "{}"))\n'
            'closed = os.environ["REX_LOG"] + ".closed"\n'
            'if a[:2] == ["window", "close"]: open(closed, "w").close()\n'
            'if os.path.exists(closed): wins = {s: [w for w in ws if w != "window:w1"] for s, ws in wins.items()}'))
        result = self.run_script("--resume", str(self.wt), "--close-old-tab", new=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(["window", "close", "-s", "session:other", "window:w1"], self.rex_calls())
        new = [c for c in self.rex_calls() if c[:2] == ["window", "new"]][-1]
        self.assertEqual(new[2:5], ["GET-1 demo", "-s", "session:other"])
        self.assertIsNone(self.record("window:w1"))
        self.assertEqual(self.record("window:w2")["session_id"], "session:other")

    def test_resume_refuses_while_something_else_uses_the_worktree(self):
        # A dev server (or anything) in the worktree blocks even with no old tab open.
        self.env["REX_OK"] = "1"
        self.run_script("--session", "session:shared")
        self.env["REX_WINDOWS"] = json.dumps({"session:shared": []})
        self.env["PROCS"] = json.dumps([[1, 0, "launchd", "/"], [600, 1, "vite", os.path.realpath(self.wt)]])
        result = self.run_script("--resume", str(self.wt), "--close-old-tab", new=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("still in use by: 600 vite; stop or close them first", result.stderr)

    def test_resume_refuses_non_task_checkouts(self):
        self.env["REX_OK"] = "1"
        result = self.run_script("--resume", str(self.repo), new=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("main checkout", result.stderr)
        result = self.run_script("--resume", str(self.repo))
        self.assertIn("drop --repo/--branch", result.stderr)


if __name__ == "__main__":
    unittest.main()
