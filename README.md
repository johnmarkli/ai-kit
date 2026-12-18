# ai-kit

Minimal, repo-agnostic setup for reusable AI coding-agent context.

## Structure

- `agents/AGENTS.core.md` - core instructions shared across agents
- `agents/AGENTS.tools.md` - tool usage defaults
- `agents/AGENTS.lang.go.md` - Go-specific conventions
- `agents/AGENTS.lang.ts.md` - TypeScript-specific conventions
- `agents/profiles.yaml` - profile-based context composition
- `skills/` - reusable skill packs (`skills/<skill-name>/SKILL.md`)
- `skills/_shared/agent-mux.sh` - pane control for skills that drive other agents; works under herdr or Rex
- `scripts/run-agent.sh` - profile-aware context composer + launcher
- `extensions/pi/run-agent-context.ts` - pi extension that applies run-agent's context and keeps it when a session is resumed

## What `run-agent.sh` does

1. Resolves a profile from `agents/profiles.yaml` (default: `default`)
2. Builds a temporary runtime context file by concatenating profile files
3. Launches the selected agent with that context appended as system prompt (`--append-system-prompt`).
   For `pi` with the `run-agent-context` extension installed, it passes a context ID in
   `RUN_AGENT_CONTEXT_ID` instead, for the file `~/.local/state/run-agent/context-<id>.md`.
   Why: pi repeats `--append-system-prompt` in the resume command it reports to the
   terminal, and Rex only resumes a bare `pi --session <id>` (a pi rule with flags can't
   work either, since pi rewrites its process title). The extension records the ID in the
   session, so a pi that Rex resumes after a restart keeps its context. It falls back to
   the flag when the extension is missing or the agent flags include `--no-extensions`,
   `-ne` or `--agent-dir`.
4. For `pi`, relies on native skills discovery from `~/.pi/agent/skills`
5. For `claude`, relies on native skills discovery from `~/.claude/skills`
6. For `omp`, relies on native skills discovery from `~/.omp/agent/skills`
7. Auto-creates a missing skills symlink and warns if it is misconfigured
8. Cleans up the temp file automatically (pi's kept copy is private and named by its contents: one file per distinct context)

This keeps instructions out of target repos and injects context only at runtime.

## Usage

```bash
chmod +x scripts/run-agent.sh
```

Requirements:
- `bash` 3+
- `yq` v4 (used for parsing `agents/profiles.yaml`)

### Install as a CLI command (recommended)

Install `run-agent` as a first-class command for the current user (symlinked into `~/.local/bin`), and link the pi extension into `~/.pi/agent/extensions/`:

```bash
./scripts/install.sh
```

Then run it from anywhere:

```bash
run-agent --list-profiles
run-agent --agent pi -- "help me fix this"
```

Options:

```bash
./scripts/install.sh --name foo       # custom command name
./scripts/install.sh --bin-dir DIR    # custom user-writable install dir
./scripts/install.sh --uninstall      # remove the installed command
./scripts/install.sh --uninstall-pi-extension  # remove the pi extension link (shared by all aliases)
```

The installer warns if the target dir is not on your `PATH`. The script resolves
the repo root through the symlink, so `run-agent` works regardless of the current
directory.

Manual alternative (no installer):

```bash
alias run-agent="$(pwd)/scripts/run-agent.sh"   # add to ~/.zshrc or ~/.bashrc
```

### Pi (default)

```bash
./scripts/run-agent.sh -- "help me fix this"
# equivalent: ./scripts/run-agent.sh --agent pi -- "help me fix this"
```

### Claude

```bash
./scripts/run-agent.sh --agent claude -- "find root cause"
```

### Omp

```bash
./scripts/run-agent.sh --agent omp -- "review this diff"
```

### Select a profile

```bash
./scripts/run-agent.sh --agent pi --profile go -- "fix failing go tests"
```

### List profiles

```bash
./scripts/run-agent.sh --agent pi --list-profiles
```

### Profile inheritance (`extends`)

Profiles can inherit other profiles and append files in order.

```yaml
profiles:
  default:
    files:
      - agents/AGENTS.core.md
      - agents/AGENTS.tools.md

  ph:
    extends: default
    files:
      - agents/AGENTS.org.ph.md

  ph-ts:
    extends: ph
    files:
      - agents/AGENTS.lang.ts.md
```

In this example, `ph-ts` resolves to: core + tools + org + typescript.

### Dry run (no launch)

```bash
./scripts/run-agent.sh --agent pi --profile go --dry-run -- "help me fix this"
```

Shows:
- resolved context files from the selected profile
- resolved skills symlink paths
- exact command that would run
- composed runtime context


### Pass-through flags to underlying agent

Use a second `--` to pass flags directly to `pi` or `claude`:

```bash
./scripts/run-agent.sh --agent pi -- "help me fix this" -- --model openai/gpt-4o --print
./scripts/run-agent.sh --agent claude -- "review this diff" -- --model sonnet --print
```

If you want pass-through flags without a prompt, provide an empty prompt before the second `--`:

```bash
./scripts/run-agent.sh --agent pi --profile ph-ts -- "" -- --model claude-opus-4-6
```

Precedence note:
- The wrapper always injects the composed context (for pi with the extension, by ID; see above).
- `--append-context <file>` (repeatable) adds a task-specific file to that context.
  With pi and the extension it travels by ID and survives a resume; prefer it over
  passing pi `--append-system-prompt` yourself. Without the extension pi gets the flag
  (not resumable), and claude/omp get the text in argv. The pi copy stays in
  `~/.local/state/run-agent/` after the source file is gone; deleting it means a resumed
  session comes back without that context.
- Your pass-through flags are appended after that.
- If you pass conflicting flags, the underlying CLI's own argument resolution rules apply.

## Skills symlink setup (shared source of truth)

Point all three tools to this repo's `skills/`:

```bash
mkdir -p ~/.pi/agent ~/.claude ~/.omp/agent
ln -sfn "$(pwd)/skills" ~/.pi/agent/skills
ln -sfn "$(pwd)/skills" ~/.claude/skills
ln -sfn "$(pwd)/skills" ~/.omp/agent/skills
```

If you use a custom Pi agent dir, set `PI_CODING_AGENT_DIR` and symlink there instead.
If you use a custom Omp agent dir, set `OMP_CODING_AGENT_DIR` and symlink there instead.

## Peer review and response planning (pi + herdr or Rex)

From a persistent pi session running inside herdr or Rex:

```text
/skill:review-and-plan
```

Starts a pi reviewer through `run-agent --profile indigo`, using
`openai/gpt-6.2-sol` in a pane to the left, without taking focus. It forks the exact
current conversation when that's short (under ~100k tokens), else starts fresh from the
self-contained review prompt (`start-review.sh --fork auto|always|never`). The reviewer
runs correctness **and** behavior-preserving concision passes on the current PR.
The original agent waits for both, verifies each finding, then proposes fixes and
optional simplifications for approval. Neither agent implements or publishes the
review automatically. The reviewer pane stays open for inspection.

If this workspace already has a reviewer for the same repo (a pane labelled
`review-and-plan <run-id>`, found by `scripts/find-reviewer.sh`), it's reused instead
of opening a new pane: a re-review from the last reviewed head for the same PR, or a
full review for a different one. Each request writes its report to a file; completed
reviews are logged in the run dir's `reviews.jsonl`.

Requires `herdr` or `rex`, `pi`, `jq`, `run-agent` (and its `yq` dependency), an available
`openai/gpt-6.2-sol` model, and `gh` (`glab` for GitLab). Conversation snapshots and handoffs remain local under
`/tmp/review-and-plan-$UID/`, a validated caller-owned `0700` directory. Existing
symlink, foreign-owned, or non-private roots are rejected rather than repaired.
These artifacts may contain private context. A session fork carries
history; the skill also hands off runtime/profile rules explicitly, since system
prompts and extension configuration aren't necessarily inherited.

Launcher checks (mocked commands; no live panes or paid model calls):

```bash
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s skills/review-and-plan/tests -v
bash -n skills/review-and-plan/scripts/start-review.sh
bash -n skills/review-and-plan/scripts/find-reviewer.sh
bash -n skills/review-and-plan/scripts/private-temp-root.sh
bash -n skills/review-and-plan/scripts/wait-review.sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s skills/plan-review-response/tests -v
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s skills/_shared/tests -v
```

Pane control goes through `skills/_shared/agent-mux.sh`, which works under herdr and
Rex. Rex has no agent detection, so its readiness checks are best effort; see
"Known limits" at the top of that script.

## Close a finished workspace (herdr or Rex)

```text
/skill:close-workspace
```

Checks the current (or named) herdr worktree workspace or Rex task tab for outstanding work
(under Rex, only tabs recorded with their worktree at launch by `start-task-agent`; Rex
sessions are never closed, and an unrecorded tab gets the exact command to record it):
uncommitted/untracked changes, non-build ignored files, branch stashes, local commits
not in the PR, an open PR with failing/pending/missing CI or unresolved threads, busy
agents, unfinished plans, and an open Linear ticket. If anything is outstanding it
reports and stops. Otherwise it removes the worktree (no `--force`), deletes the local
branch (kept while the PR is open or checked out elsewhere), prunes remotes, and
closes the workspace (Rex: just the tab) last. Temp dirs under `/tmp` are listed, never deleted (they can
be shared across workspaces). The script is check-only unless passed `--execute`.
For an ad hoc Rex tab with no task worktree (e.g. working in the main checkout),
`--tab-only` checks its panes and shell jobs and closes just the tab, changing no files.

```bash
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s skills/close-workspace/tests -v
bash -n skills/close-workspace/scripts/close-workspace.sh
```

Covered launches keep text out of argv: pi gets the profile context as a file path,
and `start-task-agent` passes prompts by reference (`@<file>` for pi/omp). Claude/omp
profile text and prompts passed directly to `run-agent` are still literal arguments,
so the "no pattern-based kills" rule (indigo profile) is the real protection:

```bash
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s scripts/tests -v
```

## Notes

- `pi`, `claude`, and `omp` all use native skills discovery via symlinked skills directories.
- Add more skills under `skills/<skill-name>/SKILL.md`.
