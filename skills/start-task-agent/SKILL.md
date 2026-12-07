---
name: start-task-agent
description: Hand a task off to a fresh agent in its own git worktree + herdr workspace or Rex session, launched via `run-agent --profile <p>` and seeded with a written context/plan prompt. Use when the user says "spin up an agent for this", "start an agent on GET-1234", "new worktree and workspace for this ticket", "hand this off to another agent", or asks to kick off a ticket in parallel. Requires running inside herdr (HERDR_ENV=1) or Rex (REX_BLOCK).
---

# Start Task Agent

This skill turns a task into an isolated, running agent session:

- a new branch and git worktree based on the latest remote default branch
- a herdr workspace (or Rex session) for that worktree
- `run-agent --profile <p>` launched in the workspace's pane with a prompt file you write

The mechanical part is `scripts/start-task-agent.sh`, next to this file. Your job is the **prompt**: the new agent starts cold, so good context decides the outcome.

## 0. Preconditions
- `bash ~/dev/ai-kit/skills/_shared/agent-mux.sh backend` must print `herdr` or `rex`.
  If it fails, say you aren't in herdr or Rex, and stop. Below, `MUX` is that script.
- The user explicitly asked for a separate worktree, workspace, or agent. Don't use this skill for ordinary in-place work.

## 1. Pin down the task
- **Repo:** usually the cwd. Resolve it with `git rev-parse --show-toplevel`.
- **Profile:** use the user's choice, or pick from `run-agent --list-profiles` by matching the repo (e.g. `~/indigo/*` → `indigo`). If it's unclear, ask.
- **Source material:** fetch the ticket in full (Linear `linear_get_issue`, `gh issue view`, Slack thread, etc.). Include the comments, not just the title.
- **Branch name:** follow the repo convention. For a Linear ticket, use its `branchName`, or a shorter `<user>/<ticket-lower>-<slug>`. Check that it doesn't already exist.
- **Workspace label:** `<TICKET-ID> <3-5 word desc>`, e.g. `GET-4050 fix appt dedupe`. This is the herdr workspace / Rex session name, so keep it short (≤ ~40 chars), lowercase the description, and keep the ticket ID uppercase. With no ticket, use just the short description.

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
2. Share a short plan with me before editing.   ← keep this checkpoint unless the user says go straight through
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
- `--focus` (switch to the new workspace)
- `--dry-run` (print what would run, including the resolved label)
- `--label` is optional: it defaults to a name built from the branch (`johnli/get-4050-fix-appt-dedupe` → `GET-4050 fix appt dedupe`). Pass it explicitly when the branch slug reads badly.

The script prints JSON with `backend`, `workspace_id`, `label`, `pane_id`, `worktree`, `branch`, and `base_sha`.

Under herdr, `herdr worktree create` makes the worktree. Under Rex, the script runs
`git worktree add` into the same layout herdr uses
(`~/.herdr/worktrees/<repo>/<branch with / as ->`), then opens a Rex session there.

## 4. Check startup
```bash
sleep 10; bash "$MUX" read <pane_id> --lines 40
```
- **Trust prompt** (pi's "Trust project folder?" on a new worktree path): **don't answer it yourself.** Tell the user the options and let them choose:
  - Trust this folder
  - Trust parent `~/.herdr/worktrees/<repo>`, which covers future worktrees
  - Trust for this session only

  If they pick one, read the pane first (`bash "$MUX" read <pane_id> --lines 20`) to see
  which option is highlighted. Send only the arrow keys needed to reach their choice
  (e.g. `bash "$MUX" keys <pane_id> down`), read again to confirm the highlight, then
  `bash "$MUX" keys <pane_id> enter`.
- **Agent working** (status line visible, tool calls running): done.
- **Error / shell prompt back:** read the output, fix it, and relaunch with `bash "$MUX" run <pane_id> '<cmd>'`.
- **Rex launch failed:** the script keeps the worktree and prints a recovery command.
  Check `rex ls` for the session first; don't recreate the worktree or delete it. A
  session started by hand isn't recorded for `close-workspace`; record it with
  `bash "$MUX" register-session <session> <worktree>` once the user confirms the pair.

## 5. Report
Briefly give the user:
- the workspace ID and label, the pane, the worktree path, and the branch @ base SHA
- a one-line summary of what the agent was told, including the checkpoint where it stops for approval

## Cleanup (when the user asks)
Use `../close-workspace/SKILL.md` (herdr or Rex): it refuses while work is outstanding,
then removes the worktree and branch (kept while the PR is open) and closes the
workspace or Rex session. Temp dirs are listed, not deleted.
