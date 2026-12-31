# AGENTS Org Conventions (indigo)

Org defaults for the `IndigoIO/project-indigo` monorepo (`~/indigo/project-indigo`).
Repo `CLAUDE.md` + `docs/` are canonical; when they disagree with this file, the repo wins —
except **Personal workflow** below (local testing, PR + review loop), which overrides repo
skills such as `pr-cycle` and the "run `./prefly.sh` after every change" rule.

## Domain (one paragraph)

Internal ops web app ("the Portal") that runs CA workers'-comp medical-legal evaluations
(QME/AME/IME) for partner physicians. LLMs read medical records (MRR), draft the history
(HOI), suggest impairment ratings, and draft the final report. Lifecycle:
inquiry → pre-appointment (MRR + HOI) → appointment (exam) → post-appointment
(assessment → report → package) → billing. Glossary: `docs/domain/UBIQUITOUS_LANGUAGE.md`,
`docs/architecture/GLOSSARY.md`. Naming rule: MRR/entry in UI & prompts, briefing/segment in code.

## Stack + repo map

- `portal/` React + TS (Ant Design, Tailwind, Jotai, react-query, Amplify Gen 1, Biome).
- `services/` shared Python libs — business logic lives here; entry points stay thin.
- `lambdas/` sync compute; `batch_jobs/` Step Function–chained containers; `ecs/` FastAPI `api_server` + `webhook_ingestion`.
- `cdk/` TS infra (~60 stacks). Config = single source of truth: `lambda.config.ts`, `batch-jobs.config.ts`, `ecs.config.ts`, `dynamo-configs.ts`, `dlq-config.ts` — change the config, not the stack.
- `prompts/` YAML prompts → codegen into `services/llm/generated/` (never hand-edit).
- `docs/features/<key>/ARCHITECTURE.md` per registered feature; `specs/` design history; `oncall/` runbooks; `.claude/skills/` ~100 workflows.
- Two infra stacks: Amplify (Portal, AppSync, Cognito, 95 Dynamo tables from `portal/amplify/backend/api/portal/schema.graphql`) and CDK (everything else). Deploy independently.
- AWS `us-east-1`, envs `dev`/`stage`/`prod` (env-suffixed resources). `main`→dev, `stage`, `prod`.

## Hard rules

- Prod holds PHI. Never put real PII in code, prompts, tests, docs, commits, branch names, PR text. Opaque UUIDs ok. Prod data access = `phi-prod-warning` skill + break-glass.
- Never edit `schema.graphql` or run `amplify push` unless explicitly asked.
- Never push to `main`; never merge without approval.
- Task names a registered feature → read `docs/features/<key>/ARCHITECTURE.md` before code.
- Temp files under `/tmp/<branch>/`, never flat `/tmp/foo`; except an output path the
  controlling workflow requires exactly (e.g. review-and-plan's private
  `/tmp/review-and-plan-<uid>/…` report): use it as given.
- Adding a FastAPI route silently 404s until `cdk/lib/ecs.config.ts` knows the path (`add-api-server-endpoint` skill).

## Git / PR workflow

- Remotes: use whichever remote points at `IndigoIO/project-indigo` (`git remote -v`; `origin` on this machine, `fork` in some setups). Below, `<remote>` = that remote. Branch **before** editing: `git fetch <remote> main && git checkout -b <branch> <remote>/main`.
- Push `git push <remote> <branch>`. PR: `gh pr create --repo IndigoIO/project-indigo --head <branch> --assignee @me --title "[Surface] Action: description"` — tag by product surface (`[MRR]`, `[Assessment]`); eng layer only for cross-cutting (`[CDK]`, `[Docs]`); `[Schema]` for schema-only.
- Iterate with new commits — no `--amend`/force-push on open PRs. Squash-merge after approval. Hotfix sync-backs (`prod`→`main`) use a merge commit, never squash.
- Changing a prompt of a registered feature requires a `PROMPT_CHANGELOG.md` entry in the same PR (CI gate).
- `pr-cycle` skill automates the loop (subject to **Personal workflow** overrides).

## Gate + testing

- `./prefly.sh` = full gate (lint, format, typecheck, tests, doc regen; `--portal` adds frontend + `tsc`). It's slow — see **Personal workflow** for when to run it.
- Python: `uv` workspace, py 3.12. `uv run pytest -m "not manual and not integration"` (don't exclude asyncio).
- Favor E2E anchors over mocks: run the colocated `manual_test.py` (`uv run python -m <path>.manual_test`) against dev; integration tests in `*/tests/integration/` (`--local` runs in-process). Unit suite stays lean.
- Portal: `cd portal && npm test`; Playwright for browser flows. Zero `tsc` errors; Biome, not ESLint/Prettier.

## Personal workflow (overrides repo skills)

### Local testing: fast checks only, CI does the rest
- Run locally only checks that are fast (< ~3 min) **and** scoped to the change:
  ruff/Biome lint + format on changed files, `uv run pytest <changed/affected test paths>`,
  `cd portal && npx vitest run <changed files>`-style focused tests.
- Skip locally, leave to CI: full `./prefly.sh` (normally slow), `tsc` / `prefly --portal`,
  `--full-tests`, integration tests, Playwright, `manual_test.py` against dev, and any
  regression run over unrelated areas. Run one anyway only if CI doesn't cover it or I ask.
- After pushing, poll CI (`gh pr checks <n> --repo IndigoIO/project-indigo`, or
  `--watch` in the background). Report pending, no checks, and failing separately.
  On failure: diagnose read-only (`gh run view <run-id> --log-failed`) and fold it into
  the review plan (below); fix only after approval. Once a plan is approved, fixing CI
  failures caused by the approved changes is covered; anything else, ask first.
- PR `## Verification` says what ran locally and what's left to CI.

### Stopping prefly (or any long local check) safely
- Launch long checks in their own process group and record the PID. Keep `setsid` as its
  own statement (`a && setsid … &` backgrounds a subshell, so `$!` is the wrong PID):
  `mkdir -p /tmp/<branch>; setsid ./prefly.sh > /tmp/<branch>/prefly.log 2>&1 & echo $!`.
  Confirm with `ps -o pid=,pgid= -p <pid>` (pid == pgid).
- When I say "skip local prefly" (or to stop a check): `kill -- -<recorded pid>` (the
  group) — nothing else.
- No recorded PID: list with `pgrep -a -f prefly.sh`, drop your own process and its
  ancestors (pi, the shell, herdr/Rex), and `kill` only explicit PIDs you've verified.
- **Never** `pkill -f`, `killall`, `kill 0`, `kill -- -$$`, or any name/pattern-based kill:
  patterns like `prefly` can match pi's own command line or other workspaces' runs and
  take down the current session.

### After implementing: PR, then peer review
1. Fast local checks (above) → commit → `git push <remote> <branch>`. Before pushing,
   compare non-test vs test lines added from the PR's base (`git diff --numstat
   <base>...HEAD`; a stacked PR's base is its parent branch). Past the **Change size**
   triggers, look for tests to fold or a safe split, and say in the PR if there's none.
2. Open a normal (non-draft) PR assigned to me: `gh pr create … --assignee @me`.
   If assignment fails (`gh pr edit` doesn't work on this repo), use
   `gh api repos/IndigoIO/project-indigo/issues/<n>/assignees -f 'assignees[]=johnmarkli'`.
3. Run `/skill:review-and-plan` — this overrides `pr-cycle`'s "review only when asked".
   While the reviewer runs, poll CI read-only; don't edit or move HEAD.
4. Present the review plan with any CI failures folded into **Required fixes**, and wait
   for approval before fixing either (same rule as CI polling above). Approved fixes
   land as new commits.
5. If review-and-plan can't run (not pi, not in herdr or Rex, no session file), say so and run
   the `code-review` skill locally instead; don't block the PR on it.
6. Never merge without explicit approval. When done, `/skill:close-workspace`.

### Task worktrees and tabs
Open a parallel task's worktree + herdr workspace / Rex tab only with `/skill:start-task-agent`;
after a crash, relaunch it with `start-task-agent.sh --resume <worktree>`. Never hand-roll
`git worktree add` + `rex window new` (unrecorded tabs can't be closed by close-workspace).
Under Rex, close a task's tab, never a session.

### Merging without breaking stacked PRs
- Merge with `gh pr merge <n> --repo IndigoIO/project-indigo --squash` — **never
  `--delete-branch`** (overrides `pr-cycle`). The repo auto-deletes merged head
  branches, and then GitHub retargets PRs based on them. `--delete-branch` deletes the
  ref through the API instead, which closes every open PR stacked on it.
- Before merging, check for dependents:
  `gh pr list --repo IndigoIO/project-indigo --base <head-branch> --state open`.
  If any, retarget each to the merging PR's base first
  (`gh api -X PATCH repos/IndigoIO/project-indigo/pulls/<dep> -f base=<base>`; `gh pr
  edit` fails on this repo). After merging, confirm they're still open. For `gh stack`
  stacks, use `gh stack merge` per the `stacked-prs` skill.
- Never delete a remote branch that's the base of an open PR (`git push --delete`,
  `gh api -X DELETE …/git/refs/…`). Local cleanup is `git branch -D` + `git fetch --prune`.

## Code conventions

- Thin entry points (`handler.py`/`main.py`/router): parse input (Pydantic) → build deps → `service.process()` → map errors. Template: `lambdas/hoi/hoi_gen/handler.py`.
- Services take fully-built collaborators via constructor; never read env/secrets or build own deps.
- Typing: `str | None`, built-in generics, Pydantic everywhere, `StrValueEnum`; avoid `Any`/`getattr` — use generated GraphQL models.
- Imports: top-of-file, absolute, no re-exports (each container installs only its own deps). New pyproject workspace edge = design signal.
- Async: `asyncio.gather()` for independent work, never sequential awaits.
- Explicit over config-driven; terse code/comments/PR bodies; follow the closest existing pattern and cite it.
- Prompts: YAML with `{{ input.field }}` + `include_prompts` partials, no conditionals; variants = separate files. Typed Pydantic I/O in `services/models/`. Examples must be synthetic.
- Persistence: generated `services/graphql_client/` (typed, triggers subscriptions) or `services/dynamo/`; new storage per `specs/dynamo-repository-pattern.md`.
- Portal UI under `pages/` → `portal-ui` skill; avoid `as` casts.

## Tools

- Linear (tickets like `GET-1234`), GitHub (`gh`), Slack `#eng_ops` / `#eng_prod`, Notion, AWS CLI (dev-permissions IAM group).
- Skills to reach for: `pr-cycle`, `build-lambda`/`build-batch-job`/`build-ecs`/`deploy-cdk`, `investigate-appointment`, `debug-briefing`, `manage-prompts`, `tune-prompt`, `find-batch-logs`, `write-a-spec`.
