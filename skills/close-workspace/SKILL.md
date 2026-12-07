---
name: close-workspace
description: Check a herdr worktree workspace or Rex session for outstanding work (uncommitted or unpushed changes, stashes, open PR with failing/pending CI or unresolved threads, busy agents, unfinished plans, open ticket) and stop if any; otherwise remove the worktree and local branch, then close the workspace / end the Rex session. Use when the user says "close this workspace", "clean up this workspace", "wrap up GET-1234", "we're done here", or asks to close off finished task workspaces. Requires herdr (HERDR_ENV=1) or Rex (REX_BLOCK).
---

# Close Workspace

Close a finished task workspace (as created by `start-task-agent`) **only when nothing is
outstanding**. If anything is, report it and stop: no cleanup, no prompting to force it.

The mechanical checks and cleanup live in `scripts/close-workspace.sh` next to this
file. Your job is the judgment checks the script can't see, and the report.

## 0. Preconditions
- `MUX=~/dev/ai-kit/skills/_shared/agent-mux.sh`; `bash "$MUX" backend` must print
  `herdr` or `rex`, else say so and stop.
- Target: the current workspace (`bash "$MUX" workspace`) unless the user names one
  (herdr: ID or label, resolve labels with `herdr workspace list`; Rex: session ID or
  label, see `rex ls`, or a task tab's `window:…` ID). Several matches → ask.
  **Rex, current workspace:** omit `--workspace`; the script then picks the current
  tab if it's a recorded task tab, else the session. Passing the session ID would skip
  the tab. For the judgment checks, the tab is `bash "$MUX" tab`.
- **Rex** doesn't know a session's worktree, so `start-task-agent` records it per session
  and the script only closes sessions with that record (`--worktree`, if given, must
  match it). Other sessions are refused: tell the user to close them by hand, or record
  one with `bash "$MUX" register-session <session> <worktree>` after confirming the pair.
- **Rex tabs:** a task started in an existing session is a tab, recorded by its window
  id. Target it with `--workspace window:…` (find it with `rex window ls -s <session>`,
  matching the tab label; tabs can be moved between sessions, the ID still works); run
  from inside that tab without `--workspace`, the script picks it by default.
  Only that tab's panes are checked and only the tab is closed (`rex window close`);
  the shared session stays. Ending a session that still holds task tabs is blocked.
  A tab closed by hand leaves its record behind (harmless); remove it with
  `bash "$MUX" unregister-session window:…` if the user wants it tidied.
- **Rex** can't see what a non-pi pane is running, so any other pane that isn't pi with
  an empty editor (plain shells included) blocks; the user closes those first.
- Only linked-worktree workspaces. The script refuses the main checkout and
  `main`/`master`; don't work around that.

## 1. Mechanical checks (read-only)
```bash
<skill-dir>/scripts/close-workspace.sh --workspace <ws> [--worktree <path>] [--gh-repo <owner/name>]
```
Use `--gh-repo IndigoIO/project-indigo` for indigo. Exit 3 = blocked; JSON lists
`blockers`, the `pr`, and the exact `actions` it would take. It blocks on:
- uncommitted/untracked changes or stashes for the branch
- ignored files that aren't build output: `git worktree remove` deletes ignored files,
  so only tool-owned paths (`.venv`, `node_modules`, caches, `__pycache__`,
  `*.egg-info`, ...) anywhere, and build output at exact indigo paths (e.g.
  `lambdas/*/dist/`, `portal/public/wasm/`), pass. `.env*` files always block
- local commits not in the PR head (or, with no PR, commits not on `main`)
- open PR with failing/cancelled or still-running CI, or unresolved review threads
- an open PR with no CI checks reported, or over 100 review threads (can't verify)
- an agent in another pane of the workspace that's `working` or `blocked`

An open PR with green CI, resolved threads, and nothing local is **not** a blocker,
but the local branch is kept until the PR closes (easy to resume). `notes` in the JSON
lists anything deliberately kept.

## 2. Judgment checks (the script can't see these)
Treat each as a blocker when it applies:
- **Unfinished conversation:** if running inside the target workspace, scan your own
  context: unchecked plan/todo items, a review plan awaiting approval, unanswered
  questions, promised follow-ups not done. From outside, read each agent pane's recent
  output (`bash "$MUX" read <pane> --lines 300`) for the same.
- **Ticket:** if the branch/label names one (e.g. `GET-1234`), fetch it
  (`linear_get_issue`). Any completed-type state counts as done, including **Pending
  Deploy**: the code is merged and only waiting on a deploy, so the workspace is safe
  to close. Canceled counts as done too. Any other state while the PR is merged or
  absent → report as outstanding (work not finished, or ticket needs updating).
  Don't change ticket state unless asked.
- **Follow-ups:** deferred items from the review plan or PR "Notes" that have no ticket
  yet.

## 3. Decide
- **Anything outstanding:** stop. Report the list (script blockers + judgment items),
  each with the concrete next step. Change nothing.
- **Nothing outstanding:** show the `actions` list in one short message, then run:
```bash
<skill-dir>/scripts/close-workspace.sh --workspace <ws> [--worktree <path>] [--gh-repo <owner/name>] --execute
```
  It re-runs every check and re-verifies HEAD, a clean tree, and ignored files just
  before acting, then
  removes the worktree (no `--force`), deletes the local branch only if the PR isn't
  open, it isn't checked out elsewhere, and it still points at the checked commit,
  prunes remotes, and closes the workspace (Rex: `rex kill <session>`, or
  `rex window close <window>` for a task tab) **last**. Temp dirs (`/tmp/<branch>`,
  `/tmp/<branch-with-dashes>`) are never deleted, since they can be shared across
  workspaces; they're listed in `notes`. Mention them to the user rather than
  deleting them yourself.

## 4. Report
Give the closed workspace label, branch, PR (number + state), and what was removed.
- **Closing your own workspace:** the final close (`herdr workspace close` / `rex kill` /
  `rex window close`) ends this session,
  so send the summary *before* running `--execute`, and make `--execute` your last
  tool call. Under Rex its JSON then says `status: closing` (the session ends right
  after); if ending fails, the script exits non-zero and a re-run finishes the close.
- **On failure** (e.g. `git worktree remove` refuses): report the error and the state
  left behind. Don't retry with `--force`, `rm -rf` the worktree, or close the
  workspace by hand.

## Rules
- Never use `--force`, `git branch -D` outside the script, `herdr workspace close
  --group`, `rex kill` / `rex window close` by hand, or manual `rm -rf` of a worktree to get past a blocker.
- Only close workspaces the user asked to close.
- No PHI or secrets in the report; refer to IDs.
