---
name: close-workspace
description: Check a herdr worktree workspace or Rex task tab for outstanding work (uncommitted or unpushed changes, stashes, open PR with failing/pending CI or unresolved threads, busy agents, unfinished plans, open ticket) and stop if any; otherwise remove the worktree and local branch, then close the herdr workspace / Rex tab (never a Rex session). With --tab-only, closes just an ad hoc Rex tab (no task worktree), changing no files. Use when the user says "close this workspace", "close this tab", "clean up this workspace", "wrap up GET-1234", "we're done here", or asks to close off finished task workspaces. Requires herdr (HERDR_ENV=1) or Rex (REX_BLOCK).
---

# Close Workspace

Close a finished task workspace (as created by `start-task-agent`) **only when nothing is
outstanding**. If anything is, report it and stop: no cleanup, no prompting to force it.

The mechanical checks and cleanup live in `scripts/close-workspace.sh` next to this
file. Your job is the judgment checks the script can't see, and the report.

## 0. Preconditions
- `MUX=~/dev/ai-kit/skills/_shared/agent-mux.sh`; `bash "$MUX" backend` must print
  `herdr` or `rex`, else say so and stop.
- **herdr target:** the current workspace (`bash "$MUX" workspace`) unless the user names
  one (ID or label; resolve labels with `herdr workspace list`). Several matches → ask.
- **Rex target: a task tab, never a session.** Each task runs in a tab recorded with its
  worktree at launch (`start-task-agent`). For the current task, omit `--workspace`: the
  script uses the current tab (`bash "$MUX" tab`, also for the judgment checks). For
  another, pass `--workspace window:…` (find it with `rex window ls -s <session>` by tab
  label; the ID works even if the tab moved sessions). A session ID or label is refused.
  Only the tab's panes are checked and only the tab is closed (`rex window close`); its
  session stays, even if that was its last tab.
- **Rex, unrecorded tab** (opened by hand, not by `start-task-agent`): the script stops
  and prints the record command, suggesting the caller's own worktree when run from
  inside that tab. Show the user the tab, worktree and branch; only after they confirm
  the pair, run the printed `bash "$MUX" register-session <session> <worktree> --window
  <tab>` and re-run the checks. Never guess a worktree for a tab you aren't running in.
- **Rex, ad hoc tab** (no task worktree of its own, e.g. an investigation in the main
  checkout): once the user confirms, add `--tab-only` to both commands below. It
  closes only the tab: no worktree removal, branch deletion, fetch or record changes,
  and never the session. It blocks on panes that aren't idle pi and on any process in
  a pane besides its pi, pi's children and the shells leading to it (e.g. a dev server
  or script started from the pane's shell). A job whose shell already exited has left
  the pane and isn't seen; it survives the close, which is why the user confirms.
  `notes` (never blockers) give the state of each checkout the panes work in (it may be
  other tabs' work) and the command to resume each pi conversation: pass both on to
  the user before closing, especially when closing your own tab. A recorded tab is
  refused (close it normally), and so is one whose record can't be read.
- A tab closed by hand leaves its record behind (harmless); remove it with
  `bash "$MUX" unregister-session window:…` if the user wants it tidied.
- **Rex** can't see what a non-pi pane is running, so any other pane that isn't pi with
  an empty editor (plain shells included) blocks; the user closes those first.
- Without `--tab-only`, only linked-worktree workspaces: the script refuses the main
  checkout and `main`/`master`; don't work around that (an ad hoc tab uses `--tab-only`).

## 1. Mechanical checks (read-only)
```bash
<skill-dir>/scripts/close-workspace.sh --workspace <ws> [--worktree <path>] [--gh-repo <owner/name>]
<skill-dir>/scripts/close-workspace.sh --tab-only [--workspace window:…]   # Rex, ad hoc tab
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
- **Rex:** any process working in the worktree (its cwd is inside it) outside this tab
  and this agent: an agent in another or moved tab, a dev server, an editor. Read from
  the OS in one snapshot, so tab records or tab moves can't hide it.

An open PR with green CI, resolved threads, and nothing local is **not** a blocker,
but the local branch is kept until the PR closes (easy to resume). `notes` in the JSON
lists anything deliberately kept.

A task may move on to new branches in its worktree (one PR after another). The tab and
worktree identify it; the checks apply to the branch it's on now (Rex refuses a
detached HEAD), and `notes` names the recorded branch. `notes` also lists possible
earlier branches of the same ticket (a best-effort match on the first key in the branch
name) whose remote branch is gone. Gone doesn't prove merged: mention them so the user
can check and delete them; don't delete them yourself.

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
- **`--tab-only`:** an open ticket isn't outstanding by itself (an investigation hands
  off to tickets); what matters is that the tab's outcome is recorded somewhere (ticket,
  PR, notes) and the conversation has nothing unfinished.

## 3. Decide
- **Anything outstanding:** stop. Report the list (script blockers + judgment items),
  each with the concrete next step. Change nothing.
- **Nothing outstanding:** show the `actions` list in one short message, then run:
```bash
<skill-dir>/scripts/close-workspace.sh --workspace <ws> [--worktree <path>] [--gh-repo <owner/name>] --execute
<skill-dir>/scripts/close-workspace.sh --tab-only [--workspace window:…] --execute   # only closes the tab
```
  It re-runs every check and re-verifies the branch, HEAD, a clean tree, and ignored files just
  before acting, then
  removes the worktree (no `--force`), deletes the local branch only if the PR isn't
  open, it isn't checked out elsewhere, and it still points at the checked commit,
  prunes remotes, and closes the workspace (Rex: `rex window close <tab>`) **last**. Temp dirs (`/tmp/<branch>`,
  `/tmp/<branch-with-dashes>`) are never deleted, since they can be shared across
  workspaces; they're listed in `notes`. Mention them to the user rather than
  deleting them yourself.

## 4. Report
Give the closed workspace label, branch, PR (number + state), and what was removed.
- **Closing your own workspace/tab:** the final close (`herdr workspace close` /
  `rex window close`) ends this agent, so send the summary *before* running
  `--execute`, and make `--execute` your last tool call. Under Rex its JSON then says
  `status: closing` (the tab closes right after); if closing fails, the script exits
  non-zero and a re-run finishes the close.
- **On failure** (e.g. `git worktree remove` refuses): report the error and the state
  left behind. Don't retry with `--force`, `rm -rf` the worktree, or close the
  workspace by hand.

## Rules
- Never use `--force`, `git branch -D` outside the script, `herdr workspace close
  --group`, `rex kill` (never end a Rex session) / `rex window close` by hand, or manual `rm -rf` of a worktree to get past a blocker.
- Only close workspaces the user asked to close.
- No PHI or secrets in the report; refer to IDs.
