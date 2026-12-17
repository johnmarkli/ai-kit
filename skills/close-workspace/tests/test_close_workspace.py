"""close-workspace contract tests: real temp git repos, fake herdr/gh; no live panes."""

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/close-workspace.sh"

# Fake lsof preamble: list the caller's ancestors, as a real listing would.
ANCESTORS = r"""import os as _os, subprocess as _sp
# The caller's ancestors (cwd /): a real listing always includes its own process.
_pid = _os.getppid()
while _pid > 1:
    print(f"p{_pid}\nR0\ncancestor\nfcwd\nn/")
    _out = _sp.run(["ps", "-o", "ppid=", "-p", str(_pid)], capture_output=True, text=True).stdout.strip()
    _pid = int(_out) if _out else 0
"""

FAKE = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
name = Path(sys.argv[0]).name
with open(os.environ['CALL_LOG'], 'a') as f:
    f.write(json.dumps([name, *args]) + '\\n')
cfg = json.loads(Path(os.environ['FAKE_CFG']).read_text())
if name == 'herdr':
    if args[:2] == ['workspace', 'get']:
        print(json.dumps(cfg['workspace']))
    elif args[:2] == ['pane', 'list']:
        if cfg.get('commit_during_check'):  # simulate a shell committing mid-check
            import subprocess
            wt = cfg['workspace']['result']['workspace']['worktree']['checkout_path']
            Path(wt, 'late.txt').write_text('late')
            subprocess.run(['git', '-C', wt, 'add', '.'], check=True)
            subprocess.run(['git', '-C', wt, 'commit', '-qm', 'late'], check=True)
        if cfg.get('ignored_during_check'):  # an ignored scratch file appears mid-check
            wt = cfg['workspace']['result']['workspace']['worktree']['checkout_path']
            Path(wt, '.venv', '..', 'notes.md').write_text('late note')
        print(json.dumps({'result': {'panes': cfg['panes']}}))
    else:
        print('{}')
elif name == 'gh':
    if args[:2] == ['pr', 'list']:
        print(json.dumps(cfg['prs']))
    elif args[:2] == ['pr', 'checks']:
        checks = cfg['checks']
        print(json.dumps(checks))
        sys.exit(8 if any(c['bucket'] != 'pass' for c in checks) else 0)
    elif args[:2] == ['api', 'graphql']:
        print(cfg['threads'])
"""

# Rex: sessions don't know their worktree; blocks show pi screens from the config.
FAKE += r"""elif name == 'rex':
    argv, a, i = args, [], 0
    while i < len(argv):                      # drop -s/-b targeting flags
        if argv[i] in ('-s', '-b'):
            i += 2
            continue
        a.append(argv[i]); i += 1
    border = '\u2500' * 20
    idle = f'{border}\n\n{border}\n~/wt\nstats\n'
    working = f'\u283c Working... (esc to interrupt)\n{idle}'
    if a[:2] == ['session', 'inspect']:
        target = a[2] if len(a) > 2 else ''
        sid = cfg.get('rex_my_session', 'session:mine') if target.startswith('block:') else target
        print(json.dumps({'session_id': sid, 'label': 'TST-1 thing'}))
    elif a[:2] == ['window', 'inspect']:
        if '-s' not in argv:  # real Rex resolves a bare window id only in the caller's session
            sys.exit(2)
        print(json.dumps({'window_id': a[2], 'session_id': argv[argv.index('-s') + 1],
                          'label': 'TST-2 tab'}))
    elif a[:1] == ['ls']:
        print(json.dumps({'sessions': [{'session_id': s} for s in cfg.get('rex_windows', {})]}))
    elif a[:2] == ['window', 'ls']:
        wins = cfg.get('rex_windows', {}).get(argv[argv.index('-s') + 1], [])
        print(json.dumps({'windows': [{'window_id': w} for w in wins]}))
    elif a[:2] == ['block', 'inspect']:
        print(json.dumps({'block': {'window_id': cfg.get('rex_my_window', 'window:elsewhere'),
                                    'host_id': 'host:local'}}))
    elif a[:1] == ['whoami']:
        print(json.dumps({'endpoint': 'unix:///tmp/rex.sock', 'host_id': 'host:local'}))
    elif a[:2] == ['block', 'ls']:
        blocks = cfg['rex_tab_blocks'] if '-w' in argv else cfg['rex_blocks']
        print(json.dumps({'blocks': [{'block_id': b, 'label': 'shell',
                                      'creator_name': 'com.superlogical.terminal'}
                                     for b in blocks]}))
    elif a[:1] == ['capture']:
        state = {**cfg['rex_blocks'], **cfg.get('rex_tab_blocks', {})}[argv[argv.index('-b') + 1]]
        draft = f'{border}\nhalf-typed note\n{border}\n~/wt\nstats\n'
        shell = 'make dev\nserving on :3000\n'
        print({'working': working, 'draft': draft, 'shell': shell}.get(state, idle), end='')
    elif a[:2] == ['do', 'com.superlogical.terminal.title']:
        owner = cfg.get('rex_owners', {}).get(argv[argv.index('-b') + 1], int(os.environ['OWNER_PID']))
        print(json.dumps({'title': '\u03c0 - wt', 'owner': {'pid': owner}}))
    elif a[:3] == ['block', 'call', 'process']:
        root = cfg.get('rex_pane_roots', {}).get(argv[argv.index('-b') + 1])
        if root is None:
            sys.exit(1)
        cwd = cfg.get('rex_pane_cwds', {}).get(argv[argv.index('-b') + 1], '')
        print(json.dumps({'child': {'pid': root, 'name': 'login'}, 'foreground': {'cwd': cwd}}))
    elif a[:3] == ['block', 'call', 'program_resume_records']:
        sid = cfg.get('rex_resume', {}).get(argv[argv.index('-b') + 1])
        print(json.dumps({'records': [{'chosen': True, 'trusted': True,
                                       'command': ['pi', '--session', sid]}] if sid else []}))
    elif a[:1] == ['kill'] or a[:2] == ['window', 'close']:
        if cfg.get('rex_kill_fails'):
            sys.exit(1)
    else:
        sys.exit(2)
"""


def git(cwd, *args):
    return subprocess.run(
        ["git", "-C", str(cwd), *args], check=True, capture_output=True, text=True
    ).stdout.strip()


class CloseWorkspaceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="close-workspace-tests-")
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        for name in ("herdr", "gh", "rex"):
            path = self.bin / name
            path.write_text(FAKE)
            path.chmod(0o755)
        self.log = root / "calls.jsonl"
        self.cfg_path = root / "cfg.json"

        # origin (bare) <- repo (main checkout) + linked worktree on a feature branch
        self.origin = root / "origin.git"
        git(root, "init", "-q", "--bare", "-b", "main", str(self.origin))
        self.repo = root / "repo"
        git(root, "clone", "-q", str(self.origin), str(self.repo))
        for k, v in (("user.email", "t@example.com"), ("user.name", "t")):
            git(self.repo, "config", k, v)
        (self.repo / ".gitignore").write_text(".venv/\n")
        git(self.repo, "add", ".")
        git(self.repo, "commit", "-qm", "init")
        git(self.repo, "push", "-q", "origin", "main")
        self.branch = f"tester/cw-{os.getpid()}-{id(self)}"
        self.wt = root / "wt"
        git(self.repo, "worktree", "add", "-q", "-b", self.branch, str(self.wt))
        (self.wt / "f.txt").write_text("change\n")
        git(self.wt, "add", ".")
        git(self.wt, "commit", "-qm", "feat")
        git(self.wt, "push", "-q", "origin", self.branch)
        (self.wt / ".venv").mkdir()  # ignored files must not block removal
        (self.wt / ".venv" / "x").write_text("x")
        self.head = git(self.wt, "rev-parse", "HEAD")

        self.tmpdir = Path("/tmp") / self.branch.replace("/", "-")
        self.tmpdir.mkdir(exist_ok=True)
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.tmpdir)]))
        (self.tmpdir / "prompt.md").write_text("task\n")

        self.cfg = {
            "workspace": {
                "result": {
                    "workspace": {
                        "workspace_id": "w9",
                        "label": "TST-1 thing",
                        "worktree": {
                            "checkout_path": str(self.wt),
                            "is_linked_worktree": True,
                            "repo_root": str(self.repo),
                        },
                    }
                }
            },
            "panes": [
                {"pane_id": "w9:p1", "agent": "pi", "agent_status": "working"},
                {"pane_id": "w9:p2", "agent": "pi", "agent_status": "idle"},
            ],
            "prs": [self.pr("MERGED")],
            "checks": [{"bucket": "pass"}],
            "threads": "0 false",
        }
        self.env = dict(
            os.environ,
            PATH=f"{self.bin}:{os.environ['PATH']}",
            HERDR_ENV="1",
            HERDR_WORKSPACE_ID="w9",
            HERDR_PANE_ID="w9:p1",
            CALL_LOG=str(self.log),
            FAKE_CFG=str(self.cfg_path),
        )
        # Herdr cases must not pick up a surrounding Rex session.
        self.env.pop("REX_BLOCK", None)

    def pr(self, state, head=None):
        return {
            "number": 42,
            "state": state,
            "url": "https://github.com/acme/widgets/pull/42",
            "headRefOid": head or self.head,
            "mergedAt": None,
        }

    def run_script(self, *extra):
        self.cfg_path.write_text(json.dumps(self.cfg))
        r = subprocess.run(
            ["bash", str(SCRIPT), *extra],
            env=self.env, cwd=self.wt, text=True, capture_output=True, check=False,
        )
        data = json.loads(r.stdout) if r.stdout.strip() else None
        return r, data

    def calls(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def assert_untouched(self):
        self.assertTrue(self.wt.exists())
        self.assertIn(self.branch, git(self.repo, "branch", "--list", self.branch))
        self.assertTrue(self.tmpdir.exists())
        self.assertFalse(any(c[1:3] == ["workspace", "close"] for c in self.calls()))

    def assert_blocked(self, needle):
        r, data = self.run_script("--execute")
        self.assertEqual(r.returncode, 3, r.stderr)
        self.assertEqual(data["status"], "blocked")
        self.assertTrue(any(needle in b for b in data["blockers"]), data["blockers"])
        self.assert_untouched()
        return data

    def test_check_only_by_default(self):
        r, data = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(data["status"], "ready")
        self.assertEqual(data["blockers"], [])
        self.assertEqual(data["actions"][-1], "herdr workspace close w9")
        self.assertFalse(any("rm " in a for a in data["actions"]))
        self.assert_untouched()

    def test_execute_cleans_up_and_closes_workspace_last(self):
        r, data = self.run_script("--execute")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(data["status"], "closed")
        self.assertFalse(self.wt.exists())
        self.assertEqual(git(self.repo, "branch", "--list", self.branch), "")
        # Temp dirs may be shared across workspaces: listed, never deleted.
        self.assertTrue((self.tmpdir / "prompt.md").exists())
        self.assertTrue(any(str(self.tmpdir) in n and "not deleted" in n for n in data["notes"]))
        self.assertEqual(self.calls()[-1], ["herdr", "workspace", "close", "w9"])

    def test_dirty_worktree_blocks(self):
        (self.wt / "new.txt").write_text("wip\n")
        self.assert_blocked("uncommitted")

    def test_branch_stash_blocks(self):
        (self.wt / "f.txt").write_text("stashed\n")
        git(self.wt, "stash", "push", "-qm", "later")
        self.assert_blocked("stash")

    def test_commit_after_pr_head_blocks(self):
        (self.wt / "g.txt").write_text("more\n")
        git(self.wt, "add", ".")
        git(self.wt, "commit", "-qm", "after merge")
        self.assert_blocked("not in PR #42")

    def test_open_pr_with_failing_ci_and_threads_blocks(self):
        self.cfg["prs"] = [self.pr("OPEN")]
        self.cfg["checks"] = [{"bucket": "fail"}, {"bucket": "pending"}]
        self.cfg["threads"] = "2 false"
        data = self.assert_blocked("failing CI")
        joined = " ".join(data["blockers"])
        self.assertIn("still running", joined)
        self.assertIn("2 unresolved review thread", joined)

    def test_open_pr_green_and_resolved_keeps_branch(self):
        self.cfg["prs"] = [self.pr("MERGED", head="0" * 40), self.pr("OPEN")]
        r, data = self.run_script("--execute")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(data["pr"]["state"], "OPEN")
        self.assertFalse(self.wt.exists())
        self.assertEqual(git(self.repo, "rev-parse", self.branch), self.head)
        self.assertTrue(any("PR still open" in n for n in data["notes"]))

    def test_open_pr_without_checks_blocks(self):
        self.cfg["prs"] = [self.pr("OPEN")]
        self.cfg["checks"] = []
        self.assert_blocked("no CI checks")

    def test_more_than_one_page_of_threads_blocks(self):
        self.cfg["prs"] = [self.pr("OPEN")]
        self.cfg["threads"] = "0 true"
        self.assert_blocked("over 100 review threads")

    def test_unreadable_threads_block(self):
        self.cfg["prs"] = [self.pr("OPEN")]
        self.cfg["threads"] = "error"
        self.assert_blocked("couldn't read review threads")

    def test_non_disposable_ignored_file_blocks(self):
        (self.wt / ".gitignore").write_text(".venv/\nnotes.md\n")
        git(self.wt, "add", ".")
        git(self.wt, "commit", "-qm", "ignore notes")
        self.head = git(self.wt, "rev-parse", "HEAD")
        self.cfg["prs"] = [self.pr("MERGED")]
        (self.wt / "notes.md").write_text("scratch\n")
        self.assert_blocked("notes.md")

    def test_ignored_dir_with_only_build_output_is_ready(self):
        cache = self.wt / "pkg" / "leftover" / "__pycache__"
        cache.mkdir(parents=True)
        (cache / "m.cpython-312.pyc").write_text("x")
        (self.wt / ".gitignore").write_text(".venv/\n__pycache__/\n")
        git(self.wt, "add", ".gitignore")
        git(self.wt, "commit", "-qm", "ignore pycache")
        self.head = git(self.wt, "rev-parse", "HEAD")
        self.cfg["prs"] = [self.pr("MERGED")]
        r, data = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(data["blockers"], [])

    def test_commit_after_check_aborts_before_removal(self):
        self.cfg["commit_during_check"] = True
        r, _ = self.run_script("--execute")
        self.assertEqual(r.returncode, 1)
        self.assertIn("HEAD moved", r.stderr)
        self.assert_untouched()

    def test_ignored_files_in_generic_build_dir_block(self):
        (self.wt / ".gitignore").write_text(".venv/\nbuild/\n")
        git(self.wt, "add", ".")
        git(self.wt, "commit", "-qm", "ignore build")
        self.head = git(self.wt, "rev-parse", "HEAD")
        self.cfg["prs"] = [self.pr("MERGED")]
        (self.wt / "docs" / "build").mkdir(parents=True)
        (self.wt / "docs" / "build" / "scratch.md").write_text("s")
        self.assert_blocked("docs/build/scratch.md")

    def test_env_file_inside_collapsed_tool_dir_blocks(self):
        # Only a nested .env: .venv/ is collapsed by git, so this needs its own scan.
        (self.wt / ".venv" / ".env.local").write_text("S=1")
        self.assert_blocked(".venv/.env.local")

    def test_root_env_file_blocks(self):
        (self.wt / ".gitignore").write_text(".venv/\n.env\n")
        git(self.wt, "add", ".gitignore")
        git(self.wt, "commit", "-qm", "ignore env")
        self.head = git(self.wt, "rev-parse", "HEAD")
        self.cfg["prs"] = [self.pr("MERGED")]
        (self.wt / ".env").write_text("S=1")
        self.assert_blocked(".env")

    def test_worktree_listing_failure_keeps_branch(self):
        real_git = shutil.which("git")
        wrapper = self.bin / "git"
        wrapper.write_text(
            "#!/bin/sh\n"
            'case " $* " in *" worktree list "*) exit 1 ;; esac\n'
            f'exec {real_git} "$@"\n'
        )
        wrapper.chmod(0o755)
        r, data = self.run_script("--execute")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.wt.exists())
        self.assertEqual(git(self.repo, "rev-parse", self.branch), self.head)
        self.assertTrue(any("couldn't list worktrees" in n for n in data["notes"]))

    def test_exact_build_output_path_is_ready(self):
        (self.wt / ".gitignore").write_text(".venv/\ndist/\n")
        git(self.wt, "add", ".")
        git(self.wt, "commit", "-qm", "ignore dist")
        self.head = git(self.wt, "rev-parse", "HEAD")
        self.cfg["prs"] = [self.pr("MERGED")]
        out = self.wt / "lambdas" / "email" / "dist"
        out.mkdir(parents=True)
        (out / "index.js").write_text("x")
        r, data = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(data["blockers"], [])

    def test_ignored_file_written_mid_check_aborts(self):
        (self.wt / ".gitignore").write_text(".venv/\nnotes.md\n")
        git(self.wt, "add", ".")
        git(self.wt, "commit", "-qm", "ignore notes")
        self.head = git(self.wt, "rev-parse", "HEAD")
        self.cfg["prs"] = [self.pr("MERGED")]
        self.cfg["ignored_during_check"] = True
        r, _ = self.run_script("--execute")
        self.assertEqual(r.returncode, 1)
        self.assertIn("ignored files changed", r.stderr)
        self.assert_untouched()
        self.assertTrue((self.wt / "notes.md").exists())

    def test_branch_checked_out_elsewhere_is_kept(self):
        other = Path(self.temp.name) / "other-wt"
        git(self.repo, "worktree", "add", "-q", "--force", str(other), self.branch)
        r, data = self.run_script("--execute")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse(self.wt.exists())
        self.assertEqual(git(self.repo, "rev-parse", self.branch), self.head)
        self.assertEqual(git(other, "rev-parse", "HEAD"), self.head)
        self.assertTrue(any("another worktree" in n for n in data["notes"]))

    def test_no_pr_and_not_on_main_blocks(self):
        self.cfg["prs"] = []
        self.assert_blocked("no PR")

    def test_no_pr_but_merged_into_main_is_ready(self):
        self.cfg["prs"] = []
        git(self.repo, "merge", "-q", "--ff-only", self.branch)
        git(self.repo, "push", "-q", "origin", "main")
        r, data = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(data["status"], "ready")

    def test_busy_agent_in_other_pane_blocks(self):
        self.cfg["panes"][1]["agent_status"] = "blocked"
        self.assert_blocked("w9:p2")

    def test_refuses_main_checkout(self):
        self.cfg["workspace"]["result"]["workspace"]["worktree"]["is_linked_worktree"] = False
        r, _ = self.run_script("--execute")
        self.assertEqual(r.returncode, 1)
        self.assertIn("main checkout", r.stderr)
        self.assert_untouched()


    # --- Rex ----------------------------------------------------------------

    def use_rex(self, blocks=None, record=True, worktree=None, branch=None):
        # A task tab window:t1 in shared session:s9; the caller sits in session:mine.
        for key in ("HERDR_ENV", "HERDR_WORKSPACE_ID", "HERDR_PANE_ID"):
            self.env.pop(key)
        state = Path(self.temp.name) / "state"
        self.env.update(REX_BLOCK="block:self", OWNER_PID=str(os.getpid()),
                        XDG_STATE_HOME=str(state))
        # Other tabs of the session are busy; only the task tab's panes count.
        self.cfg["rex_blocks"] = {"block:self": "working", "block:other": "working",
                                  "block:peer": "idle"}
        self.cfg["rex_tab_blocks"] = blocks or {"block:self": "working", "block:peer": "idle"}
        self.cfg["rex_windows"] = {"session:mine": ["window:m1"], "session:s9": ["window:t1"]}
        self.record = state / "ai-kit" / "rex-sessions" / "window_t1.json"
        self.record.parent.mkdir(parents=True, mode=0o700)
        if record:  # what a task launch (new-tab/new-session --worktree) records
            self.record.write_text(json.dumps(
                {"session_id": "session:s9", "window_id": "window:t1",
                 "worktree": os.path.realpath(worktree or self.wt),
                 "branch": branch or self.branch}))

    def run_rex(self, *extra, cwd=None, workspace="window:t1"):
        self.cfg_path.write_text(json.dumps(self.cfg))
        ws = ["--workspace", workspace] if workspace else []
        r = subprocess.run(["bash", str(SCRIPT), *ws, *extra], env=self.env, cwd=cwd or self.wt,
                           text=True, capture_output=True, check=False)
        out = json.loads(r.stdout) if r.stdout.strip().startswith("{") else None
        return r, out

    def rex_calls(self):
        return [c for c in self.calls() if c[0] == "rex"]

    def fake_lsof(self, procs):
        # The OS view of who's working where: [[pid, ppid, command, cwd], ...].
        lsof = self.bin / "lsof"
        lsof.write_text("#!/usr/bin/env python3\n" + ANCESTORS +
                        f"for pid, ppid, cmd, cwd in {procs!r}:\n"
                        "    print(f'p{pid}\\nR{ppid}\\nc{cmd}\\nfcwd\\nn{cwd}')\n")
        lsof.chmod(0o755)

    def use_tab_only(self, peer_procs, peer_root=200):
        # An ad hoc tab (no record): the caller's pane runs pi (this test process, which
        # runs the script); the peer pane's pi is 203 under run-agent, in the main checkout.
        if "REX_BLOCK" not in self.env:
            self.use_rex(record=False)
        self.cfg["rex_pane_roots"] = {"block:self": 100, "block:peer": peer_root}
        self.cfg["rex_owners"] = {"block:self": 100, "block:peer": 203}
        self.cfg["rex_pane_cwds"] = {"block:peer": str(self.repo)}
        self.cfg["rex_resume"] = {"block:peer": "s-123"}
        self.cfg["rex_windows"]["session:s9"] = ["window:t1"]  # its session's last tab
        procs = {100: (1, "login"), 101: (100, "-zsh"), os.getpid(): (101, "pi"),
                 200: (1, "login"), 201: (200, "-zsh"),
                 202: (201, "bash /home/u/.local/bin/run-agent --profile x"),
                 203: (202, "pi"), 204: (203, "node mcp-server.js"),
                 210: (201, "-zsh"), **peer_procs}  # 210: zsh's idle prompt worker
        ps = self.bin / "ps"  # the process table, incl. agent-mux's pi checks, is faked
        ps.write_text("#!/usr/bin/env python3\nimport os, sys\n"
                      f"procs = {procs!r}\nargs = sys.argv[1:]\n"
                      "if args == ['-A', '-o', 'pid=,ppid=,args=']:\n"
                      "    [print(p, pp, c) for p, (pp, c) in procs.items()]\n"
                      "elif '-p' in args and int(args[args.index('-p') + 1]) in procs:\n"
                      "    pp, c = procs[int(args[args.index('-p') + 1])]\n"
                      "    o = args[args.index('-o') + 1]\n"
                      "    print('S' if o == 'stat=' else pp if o == 'ppid=' else c)\n"
                      "else:\n    os.execv('/bin/ps', ['ps', *args])\n")
        ps.chmod(0o755)

    def test_rex_tab_only_closes_just_the_tab(self):
        self.use_tab_only({})
        # A recorded tab goes through the normal close; an unreadable record is refused too.
        for record, error in (({"window_id": "window:t1", "worktree": os.path.realpath(self.wt),
                                "branch": self.branch}, "has a recorded worktree"),
                              ("{", "can't tell")):
            with self.subTest(record=record):
                self.record.write_text(record if isinstance(record, str) else json.dumps(record))
                r, _ = self.run_rex("--tab-only", "--execute", cwd=self.repo)
                self.assertIn(error, r.stderr)
                self.assert_rex_untouched()
        # No records at all (nor their folder): nothing to look up or clean up.
        shutil.rmtree(self.record.parent)
        refs = git(self.repo, "for-each-ref")
        r, out = self.run_rex("--tab-only", "--execute", cwd=self.repo)
        self.assertEqual((r.returncode, out["status"]), (0, "closed"), r.stderr)
        self.assertEqual(self.rex_calls()[-1], ["rex", "window", "close", "-s", "session:s9", "window:t1"])
        self.assertFalse(self.record.parent.exists())
        # No git changes: worktree, branches and refs as they were.
        self.assertTrue(self.wt.exists())
        self.assertEqual(git(self.repo, "for-each-ref"), refs)
        notes = " ".join(out["notes"])
        self.assertIn(f"{os.path.realpath(self.repo)} (left as is): main", notes)
        self.assertIn("'pi' '--session' 's-123'", notes)
        self.assertIn("session stays open", notes)

    def test_rex_tab_only_blocks_on_what_the_close_would_end(self):
        for procs, root, owners, blocker in (
            ({205: (201, "bash ./long-job.sh")}, 200, {}, "runs process 205 bash"),  # a shell job
            ({205: (201, "pi")}, 200, {}, "runs process 205 pi"),  # only the pane's own pi is exempt
            ({}, 999, {}, "process 999 isn't running here"),
            # A stale title naming a wrapper that outlived pi exempts nothing.
            ({205: (200, "bash -c pi; close"), 206: (205, "sleep 600")}, 200, {"block:peer": 205},
             "runs process 206 sleep"),
            # The caller's pane skips the idle check and ignores its title: only the pi
            # running the script is exempt, not a job or another pi beside it.
            ({105: (101, "sleep 600"), 106: (100, "bash -c pi"), 107: (106, "pi")}, 200,
             {"block:self": 106}, "runs process 105 sleep|runs process 107 pi"),
        ):
            with self.subTest(blocker=blocker):
                self.use_tab_only(procs, peer_root=root)
                self.cfg["rex_owners"].update(owners)
                r, out = self.run_rex("--tab-only", "--execute", cwd=self.repo)
                self.assertEqual(r.returncode, 3, r.stderr)
                for b in blocker.split("|"):
                    self.assertIn(b, " ".join(out["blockers"]))
                self.assert_rex_untouched()

    def test_rex_anything_else_working_in_the_worktree_blocks(self):
        # Tab records can't see an agent in a moved tab or a dev server; the OS can.
        self.use_rex()
        wt = os.path.realpath(self.wt)
        self.cfg["rex_pane_roots"] = {"block:self": 100, "block:peer": 200}
        self.fake_lsof([[1, 0, "launchd", "/"],
                        [100, 1, "login", "/"], [101, 100, "pi", wt],    # this tab's panes:
                        [200, 1, "login", "/"], [201, 200, "zsh", wt],   # expected
                        [300, 1, "login", "/"], [301, 300, "node", wt],  # an agent elsewhere
                        [400, 1, "vite", wt + "/portal"]])               # a dev server
        r, out = self.run_rex("--execute")
        self.assertEqual(r.returncode, 3, r.stderr)
        blockers = " ".join(out["blockers"])
        self.assertIn("process 301 (node) is working in the worktree", blockers)
        self.assertIn("process 400 (vite)", blockers)
        self.assertNotIn("process 101", blockers)
        self.assertNotIn("process 201", blockers)
        self.assert_rex_untouched()
        # Once they're gone, the close goes ahead.
        self.fake_lsof([[1, 0, "launchd", "/"], [100, 1, "login", "/"], [101, 100, "pi", wt]])
        r, out = self.run_rex("--execute")
        self.assertEqual((r.returncode, out["status"]), (0, "closed"), r.stderr)

    def test_rex_unreadable_process_list_blocks(self):
        # C10: no trustworthy process list means "can't tell", never "unused".
        self.use_rex()
        lsof = self.bin / "lsof"
        lsof.write_text("#!/bin/sh\nexit 2\n")
        lsof.chmod(0o755)
        r, out = self.run_rex("--execute")
        self.assertEqual(r.returncode, 3, r.stderr)
        self.assertIn("couldn't check which processes are working", " ".join(out["blockers"]))
        self.assert_rex_untouched()

    def test_rex_pane_whose_processes_cant_be_read_blocks(self):
        # No process tree for a tab pane: its shell in the worktree isn't excused.
        self.use_rex()
        wt = os.path.realpath(self.wt)
        self.cfg["rex_pane_roots"] = {"block:self": 100}  # block:peer unknown
        self.fake_lsof([[1, 0, "launchd", "/"], [200, 1, "login", "/"], [201, 200, "zsh", wt]])
        r, out = self.run_rex("--execute")
        self.assertEqual(r.returncode, 3, r.stderr)
        self.assertIn("process 201 (zsh)", " ".join(out["blockers"]))

    def assert_rex_untouched(self):
        self.assertTrue(self.wt.exists())
        self.assertFalse(any(c[:2] == ["rex", "kill"] or c[1:3] == ["window", "close"]
                             for c in self.rex_calls()))

    def test_rex_ready_uses_the_recorded_worktree(self):
        self.use_rex()
        r, out = self.run_rex(cwd=self.bin)  # the caller's cwd doesn't matter
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((out["status"], out["workspace_id"], out["label"]),
                         ("ready", "window:t1", "TST-2 tab"))
        self.assertEqual(os.path.realpath(out["worktree"]), os.path.realpath(self.wt))
        self.assertEqual(out["actions"][-1], "rex window close window:t1")
        self.assertFalse(any(c[0] == "herdr" for c in self.calls()))

    def test_rex_execute_closes_only_the_tab(self):
        self.use_rex()
        r, out = self.run_rex("--execute")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(out["status"], "closed")
        self.assertFalse(self.wt.exists())
        self.assertFalse(self.record.exists())
        calls = self.rex_calls()
        self.assertEqual(calls[-1], ["rex", "window", "close", "-s", "session:s9", "window:t1"])
        self.assertIn(["rex", "window", "inspect", "-s", "session:s9", "window:t1", "--json"], calls)
        self.assertFalse(any(c[:2] == ["rex", "kill"] for c in calls))

    def test_rex_never_closes_a_session(self):
        self.use_rex()
        for target in ("session:s9", "inquiry review"):
            with self.subTest(target=target):
                r, _ = self.run_rex("--execute", workspace=target)
                self.assertEqual(r.returncode, 1)
                self.assertIn("Rex sessions are never closed", r.stderr)
                self.assert_rex_untouched()

    def test_rex_defaults_to_the_current_tab(self):
        self.use_rex()
        self.cfg["rex_my_window"] = "window:t1"
        r, out = self.run_rex(workspace=None)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(out["workspace_id"], "window:t1")

    def test_rex_unrecorded_current_tab_prints_the_record_command(self):
        # GET-5030: a tab opened by hand in a multi-tab session. Never fall back to the
        # session; suggest recording the caller's own worktree for this tab.
        self.use_rex(record=False)
        self.cfg["rex_my_window"] = "window:t1"
        r, _ = self.run_rex("--execute", workspace=None)
        self.assertEqual(r.returncode, 1)
        self.assertIn("window:t1", r.stderr)
        self.assertIn("confirm with the user", r.stderr)
        self.assertIn(f"register-session session:s9 {os.path.realpath(self.wt)} --window window:t1",
                      r.stderr)
        self.assert_rex_untouched()
        # Running the printed command as-is makes the tab closable.
        subprocess.run(["bash", "-c", r.stderr.strip().splitlines()[-1]],
                       env=self.env, check=True, capture_output=True)
        r, out = self.run_rex(workspace=None)
        self.assertEqual((r.returncode, out["status"]), (0, "ready"), r.stderr)

    def test_rex_printed_record_command_survives_spaces(self):
        # C4: a legitimate checkout path with spaces must paste as one argument.
        spaced = Path(self.temp.name) / "dir with spaces" / "wt b"
        spaced.parent.mkdir()
        git(self.repo, "worktree", "add", "-q", "-b", f"{self.branch}-sp", str(spaced))
        self.use_rex(record=False)
        self.cfg["rex_my_window"] = "window:t1"
        r, _ = self.run_rex(workspace=None, cwd=spaced)
        self.assertEqual(r.returncode, 1)
        subprocess.run(["bash", "-c", r.stderr.strip().splitlines()[-1]],
                       env=self.env, check=True, capture_output=True)
        self.assertEqual(json.loads(self.record.read_text())["worktree"], os.path.realpath(spaced))

    def test_rex_unrecorded_other_tab_doesnt_guess_a_worktree(self):
        # The caller's cwd says nothing about a tab it isn't running in.
        self.use_rex(record=False)
        r, _ = self.run_rex("--execute")
        self.assertEqual(r.returncode, 1)
        self.assertIn("register-session session:s9 <WORKTREE> --window window:t1", r.stderr)
        self.assertIn("append the worktree path", r.stderr)
        self.assert_rex_untouched()

    def test_rex_refuses_worktree_that_disagrees_with_the_record(self):
        # R1: from worktree A, never remove A while closing tab B (recorded for C).
        other = Path(self.temp.name) / "other-wt"
        git(self.repo, "worktree", "add", "-q", "-b", f"{self.branch}-other", str(other))
        self.use_rex(worktree=other, branch=f"{self.branch}-other")
        r, _ = self.run_rex("--worktree", str(self.wt), "--execute")
        self.assertEqual(r.returncode, 1)
        self.assertIn("doesn't match", r.stderr)
        self.assert_rex_untouched()
        self.assertTrue(other.exists())

    def test_rex_task_that_moved_to_a_new_branch_is_checked_on_its_current_branch(self):
        # An earlier branch of the same ticket, merged and deleted on the remote, and
        # another ticket's whose key only starts the same.
        key = self.branch.rsplit("-", 1)[0]
        earlier, other = key + "-earlier", key + "1-other"
        for b in (earlier, other):
            git(self.repo, "branch", b, "main")
            git(self.repo, "push", "-q", "-u", "origin", b)
            git(self.repo, "push", "-q", "origin", "--delete", b)
        git(self.repo, "fetch", "-q", "--prune")
        self.use_rex(branch=earlier)
        r, out = self.run_rex("--execute", cwd=self.repo)
        self.assertEqual((r.returncode, out["status"]), (0, "closed"), r.stderr)
        notes = " ".join(out["notes"])
        self.assertIn(f"recorded for branch {earlier}; the worktree is now on {self.branch}", notes)
        self.assertIn(f"branch {earlier} may be an earlier", notes)
        self.assertNotIn(other, notes)
        # The checked (current) branch is deleted; the recorded one is left alone.
        heads = git(self.repo, "branch", "--format=%(refname:short)").split()
        self.assertNotIn(self.branch, heads)
        self.assertIn(earlier, heads)

    def test_rex_refuses_detached_checkout(self):
        git(self.wt, "checkout", "-q", "--detach")
        self.use_rex()
        r, _ = self.run_rex("--execute")
        self.assertEqual(r.returncode, 1)
        self.assertIn("detached HEAD", r.stderr)
        self.assert_rex_untouched()
        self.assertTrue(self.record.exists())

    def test_rex_matching_worktree_flag_is_accepted(self):
        self.use_rex()
        r, out = self.run_rex("--worktree", str(self.wt))
        self.assertEqual((r.returncode, out["status"]), (0, "ready"), r.stderr)

    def test_rex_refuses_recorded_main_checkout(self):
        self.use_rex(worktree=self.repo, branch="main")
        r, _ = self.run_rex("--execute")
        self.assertEqual(r.returncode, 1)
        self.assertIn("main checkout", r.stderr)
        self.assert_rex_untouched()

    def test_rex_any_pane_in_the_tab_but_an_idle_pi_blocks(self):
        # R2: Rex can't see what a shell or non-pi pane runs, or an unsent draft.
        # Busy panes in the session's other tabs don't count.
        self.use_rex()
        for state in ("working", "draft", "shell"):
            with self.subTest(state=state):
                self.log.unlink(missing_ok=True)
                self.cfg["rex_tab_blocks"] = {"block:self": "working", "block:peer": state}
                r, out = self.run_rex("--execute")
                self.assertEqual(r.returncode, 3, r.stderr)
                self.assertTrue(any("block:peer" in b for b in out["blockers"]), out["blockers"])
                self.assertFalse(any("block:other" in b for b in out["blockers"]))
                self.assert_rex_untouched()

    def test_rex_failed_close_keeps_record_and_a_rerun_finishes(self):
        # T4: the worktree is gone but the tab lives; the record must survive.
        self.use_rex()
        self.cfg["rex_kill_fails"] = True
        r, out = self.run_rex("--execute")
        self.assertNotEqual(r.returncode, 0)
        self.assertIsNone(out)  # no "closed" report
        self.assertIn("re-run to finish", r.stderr)
        self.assertFalse(self.wt.exists())
        self.assertTrue(json.loads(self.record.read_text())["closing"])
        self.assertTrue(json.loads(self.record.read_text())["removed"])
        # A new checkout at the removed path isn't this tab's: never removed by a re-run.
        self.cfg["rex_kill_fails"] = False
        git(self.repo, "worktree", "add", "-q", "-b", f"{self.branch}-new", str(self.wt))
        r, _ = self.run_rex("--execute", cwd=self.repo)
        self.assertEqual(r.returncode, 1)
        self.assertIn("checkout there again", r.stderr)
        self.assertTrue(self.wt.exists())
        git(self.repo, "worktree", "remove", str(self.wt))
        # Re-run: checks panes again, closes the tab, drops the record.
        self.log.unlink()
        r, out = self.run_rex("--execute", cwd=self.repo)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(out["status"], "closed")
        self.assertIn("already removed", " ".join(out["notes"]))
        self.assertFalse(self.record.exists())
        self.assertEqual(self.rex_calls()[-1],
                         ["rex", "window", "close", "-s", "session:s9", "window:t1"])

    def test_rex_resume_honours_worktree_assertion(self):
        # U1: an interrupted close (worktree gone) must still refuse another --worktree.
        self.use_rex()
        self.cfg["rex_kill_fails"] = True
        self.run_rex("--execute")
        self.assertFalse(self.wt.exists())
        self.cfg["rex_kill_fails"] = False
        self.log.unlink()
        r, _ = self.run_rex("--worktree", str(self.repo), "--execute", cwd=self.repo)
        self.assertEqual(r.returncode, 1)
        self.assertIn("doesn't match", r.stderr)
        self.assertFalse(any(c[1:3] == ["window", "close"] for c in self.rex_calls()))
        self.assertTrue(json.loads(self.record.read_text())["closing"])
        # The recorded (now missing) path itself is accepted.
        r, out = self.run_rex("--worktree", str(self.wt), "--execute", cwd=self.repo)
        self.assertEqual((r.returncode, out["status"]), (0, "closed"), r.stderr)

    def test_rex_own_tab_failed_close_is_not_reported_closed(self):
        # U3: the pre-close report for our own tab says "closing", not "closed".
        self.use_rex()
        self.cfg.update(rex_my_window="window:t1", rex_kill_fails=True)
        r, out = self.run_rex("--execute")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(out["status"], "closing")
        self.assertIn("re-run to finish", r.stderr)
        self.assertTrue(json.loads(self.record.read_text())["closing"])

    def test_rex_own_tab_reports_before_closing_itself(self):
        self.use_rex()
        self.cfg["rex_my_window"] = "window:t1"
        r, out = self.run_rex("--execute")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(out["status"], "closing")
        # Closing our own tab ends this process, so the record (marked closing) is
        # still there, with positive evidence that the worktree was removed (H1), so a
        # later registration can prune it.
        rec = json.loads(self.record.read_text())
        self.assertTrue(rec["closing"] and rec["removed"])
        self.assertEqual(self.rex_calls()[-1],
                         ["rex", "window", "close", "-s", "session:s9", "window:t1"])


if __name__ == "__main__":
    unittest.main()
