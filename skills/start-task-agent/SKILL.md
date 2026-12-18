---
name: start-task-agent
description: Hand a task off to a fresh agent in its own git worktree + herdr workspace or Rex tab (in an existing session that fits the task, else a new session), launched via `run-agent --profile <p>` and seeded with a written context/plan prompt; also relaunches a crashed task agent in its existing worktree (Rex `--resume`). Use when the user says "spin up an agent for this", "start an agent on GET-1234", "new worktree and workspace for this ticket", "hand this off to another agent", asks to kick off a ticket in parallel, or to relaunch/resume a task agent after a crash. Requires running inside herdr (HERDR_ENV=1) or Rex (REX_BLOCK).
---

# Start Task Agent

This skill turns a task into an isolated, running agent session:

- a new branch and git worktree based on the latest remote default branch
- a herdr workspace for that worktree, or under Rex a tab named for the task: in an existing session that fits the task, else in a new session
- `run-agent --profile <p>` launched in the workspace's pane with a prompt file you write

The mechanical part is `scripts/start-task-agent.sh`, next to this file. Your job is the **prompt**: the new agent starts cold, so good context decides the outcome.

## 0. Preconditions
- `bash ~/dev/ai-kit/skills/_shared/agent-mux.sh backend` must print `herdr` or `rex`.
  If it fails, say you aren't in herdr or Rex, and stop. Below, `MUX` is that script.
- The user explicitly asked for a separate worktree, workspace, or agent. Don't use this skill for ordinary in-place work.
- **Always go through this skill's script** to open a task's worktree and tab, including
  relaunching after a crash (`--resume`, step 3). Never hand-roll `git worktree add` +
  `rex window new`: such tabs aren't recorded, so `close-workspace` refuses them.

## 1. Pin down the task
- **Repo:** usually the cwd. Resolve it with `git rev-parse --show-toplevel`.
- **Profile:** use the user's choice, or pick from `run-agent --list-profiles` by matching the repo (e.g. `~/indigo/*` → `indigo`). If it's unclear, ask.
- **Source material:** fetch the ticket in full (Linear `linear_get_issue`, `gh issue view`, Slack thread, etc.). Include the comments, not just the title.
- **Branch name:** follow the repo convention. For a Linear ticket, use its `branchName`, or a shorter `<user>/<ticket-lower>-<slug>`. Check that it doesn't already exist.
- **Workspace label:** `<TICKET-ID> <3-5 word desc>`, e.g. `GET-4050 fix appt dedupe`. This is the herdr workspace / Rex tab name (and the new Rex session's name when no session fits), so keep it short (≤ ~40 chars), lowercase the description, and keep the ticket ID uppercase. With no ticket, use just the short description.
- **Rex only: reuse a session?** Run `rex ls --json` and check whether an existing session
  fits the task. Sessions are often named for an area or project (e.g. `scheduling indy`,
  `physician comms`), and a ticket in that area belongs there as a new tab. Rules:
  - One clear match (session label names the ticket's area, project, or feature) → use it
    with `--session <session_id>`. The tab gets the workspace label.
  - Several plausible matches, or a weak one → ask the user (list the candidates plus
    "new session").
  - No match → omit `--session`; a new session named with the label is created and the
    agent runs in its first tab.
  - The user naming a session (or "new session") always wins.
  - Either way only the tab belongs to the task: `close-workspace` closes the tab and
    never a session (an emptied session stays for the user to reuse or remove).
  - herdr has no equivalent; it always gets a new workspace.

## 2. Write the prompt file
Write it to `/tmp/<branch-with-slashes-as-dashes>/prompt.md`. Use this template and keep it tight:

```markdown
<TICKET-ID>: <title>
Branch `<branch>` is already checked out in this worktree, based on latest <remote>/<base>.
<Any repo/remote quirk you discovered, e.g. "origin = upstream; there is no fork remote">

Start by pulling the full ticket (<how: linear tools / gh issue view ...>). Summary:

## Problem
<what's wrong, with evidence and impact>

## Cause / pointers
<files, functions, hypotheses: anything you already know that saves the agent exploration>

## Proposed approach
<preferred fix, alternatives, explicit out-of-scope items>

## Plan
1. Read <files> and confirm the root cause.
2. Share a short plan with me before editing; if a split would make it easier to review, propose one.   ← keep this checkpoint unless the user says go straight through
3. Implement (<repo conventions/skills to follow>).
4. Validate (<exact test/lint commands>).
5. Open a PR (<skill/title convention>). Don't merge.
```

For the `indigo` profile, replace steps 4–5 with: "4. Validate with fast, scoped checks
only; leave slow suites to CI. 5. Open a non-draft PR assigned to me, then run
`/skill:review-and-plan`; present the plan plus any CI failures and wait for approval.
Don't merge." Details live in **Personal workflow** in `agents/AGENTS.org.indigo.md`;
reference it rather than restating slow-check lists.

Don't put secrets or PHI in the file. Refer to IDs, not patient data.

## 3. Launch
The script passes the prompt by reference (`@<file>` for pi/omp), never inline: inlined
text ends up in the agent's command line, where a stray `pkill -f <word>` from any
workspace can kill the session. Keep the prompt file until the agent has started.

```bash
~/dev/ai-kit/skills/start-task-agent/scripts/start-task-agent.sh \
  --repo "$REPO" --branch "$BRANCH" --label "<TICKET-ID> <short desc>" \
  --profile "$PROFILE" --prompt-file "$PROMPT_FILE"
```
Options:
- `--agent pi|claude|omp` (default `pi`)
- `--remote` (default: `fork` if that remote exists, else `origin`)
- `--base <ref>` (default: `<remote>/<default-branch>`)
- `--session <id|label>` (Rex only: open the tab in that existing session instead of a new session; see step 1)
- `--focus` (switch to the new workspace; with `--session`, make the tab active and show the session)
- `--dry-run` (print what would run, including the resolved label)
- `--label` is optional: it defaults to a name built from the branch (`johnli/get-4050-fix-appt-dedupe` → `GET-4050 fix appt dedupe`). Pass it explicitly when the branch slug reads badly.

The script prints JSON with `backend`, `workspace_id`, `window_id` (Rex, else null), `label`, `pane_id`, `worktree`, `branch`, and `base_sha`.

Under herdr, `herdr worktree create` makes the worktree. Under Rex, the script runs
`git worktree add` into `~/worktrees/<repo>/<branch with / as ->`
(`WORKTREE_ROOT` overrides `~/worktrees`), then opens the tab there. The tab is
recorded with its worktree (by window id) as part of the launch, so `close-workspace`
can close it later.

**Relaunch after a crash (Rex):** the agent died or its tab was closed, but the worktree
is fine. Write a short resume prompt (what was done, what's next), then:
```bash
~/dev/ai-kit/skills/start-task-agent/scripts/start-task-agent.sh \
  --resume "$WORKTREE" --profile "$PROFILE" --prompt-file "$RESUME_PROMPT" [--session <id|label>]
```
No fetch, branch or worktree is created. The new tab goes into the session of the task's
previous tab (unless `--session` says otherwise), and the record moves to the new tab;
one worktree has one task tab. A failed launch prints this command ready to run.

`--resume` refuses while any process is still working in the worktree (the old agent, a
shell, a dev server; it lists them). If that's the task's previous tab, check it
(`bash "$MUX" panes <window>`, `read`), tell the user what's there, and only after they
confirm the old agent is gone or may be stopped, re-run with `--close-old-tab`. That
closes the old tab first (never if a pi there is working, in a dialog, holding unsent
text, or on another host), then checks the worktree again. Task launches need the local
Rex server.

## 4. Check startup
```bash
sleep 10; bash "$MUX" read <pane_id> --lines 40
```
- **Trust prompt** (pi's "Trust project folder?" on a new worktree path): **don't answer it yourself.** Tell the user the options and let them choose:
  - Trust this folder
  - Trust parent (e.g. `~/worktrees/<repo>` on Rex), which covers future worktrees
  - Trust for this session only

  If they pick one, read the pane first (`bash "$MUX" read <pane_id> --lines 20`) to see
  which option is highlighted. Send only the arrow keys needed to reach their choice
  (e.g. `bash "$MUX" keys <pane_id> down`), read again to confirm the highlight, then
  `bash "$MUX" keys <pane_id> enter`.
- **Agent working** (status line visible, tool calls running): done.
- **Error / shell prompt back:** read the output, fix it, and relaunch with `bash "$MUX" run <pane_id> '<cmd>'`.
- **Rex launch failed:** the script keeps the worktree and prints a `--resume` command.
  Check `rex window ls -s <session>` (or `rex ls`) for the tab first; don't recreate the
  worktree or delete it.
  The agent only starts once its tab is recorded, so if recording was refused (stderr
  says why, e.g. another open tab already owns the worktree) the tab holds just a shell:
  tell the user, fix the cause, close that tab, then relaunch.

## 5. Report
Briefly give the user:
- the workspace ID and label (Rex: "tab `<label>` in session `<session label>`" plus the window ID), the pane, the worktree path, and the branch @ base SHA
- a one-line summary of what the agent was told, including the checkpoint where it stops for approval

## Cleanup (when the user asks)
Use `../close-workspace/SKILL.md` (herdr or Rex): it refuses while work is outstanding,
then removes the worktree and branch (kept while the PR is open) and closes the
herdr workspace or Rex tab (never a Rex session). Temp dirs are listed, not deleted.
