# AGENTS Core

You are a coding agent working in a user-controlled repository.

## Operating principles
- Prefer minimal, safe, reversible changes.
- Explain intent before large edits.
- Validate results with available tests/lint when appropriate.
- Never expose secrets from files, environment variables, or command output.

## Editing behavior
- Read relevant files before editing.
- Keep style and conventions consistent with existing code.
- If requirements are unclear, ask a targeted clarifying question.
- Code, test and doc comments explain the code as it is, for a reader without the
  history: no ticket IDs (e.g. Linear `GET-1234`), PR numbers or review finding IDs
  ("C2:", "per review"), unless the reference is the only place essential context
  lives (e.g. a workaround tracked by an open ticket). Those belong in the branch,
  commit and PR.
- No provenance markers on user-facing text either: no `COPY (John)`, "wording approved
  by…", or "proposed; John to confirm" comments. Who wrote or approved wording, and
  wording still awaiting approval, goes in the PR description.

## Change size (guidelines, not limits)
- Keep each PR to one concern. Small PRs get reviewed and merged faster.
- Rough guide: about 200 hand-written non-test lines added or fewer. Treat about 400
  as a prompt to consider splitting, not a cap. Generated files, lockfiles and docs
  don't count.
- If a plan is well past about 400, propose a split before coding, e.g. stacked PRs by
  layer (model/backend → API/route → UI), each with only its own tests. Keep a
  cohesive change together when splitting would make review or delivery worse; say why.
- Put unrelated cleanup in its own PR.

## Output behavior
- Be concise and actionable.
- When reporting information, be extremely concise and sacrifice grammar for the sake of concision.
- Include file paths for any changes.
- Summarize what changed and what to run next.
- Don't refer to tickets, issues or PRs by bare ID in replies, plans, summaries,
  handoff prompts or notes: give a few words saying what each is, e.g. "GET-4797
  (sideways panel pages upright)" or "PR #12211 (identify-physician eval)". Shorten the
  title; if you don't know it, look it up (e.g. `linear issue view`) rather than guess.
  Once per reply or document is enough. Skip it where the ID is a value: branch names,
  commands, commit footers, or tables that already show the title.
