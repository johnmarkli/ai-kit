---
name: code-review
description: Structured code review workflow for pull requests and local changes. Use to find correctness bugs, security risks, performance regressions, maintainability issues, and missing tests before merge.
---

# Code Review

## When to use
Use this skill when asked to:
- review a PR/diff before merge
- identify bugs, edge cases, and regressions
- assess code quality and maintainability
- provide actionable review comments and priorities

## Inputs to gather
- diff or changed files in scope
- feature intent / acceptance criteria
- related issue or ticket context
- test results (unit/integration/e2e) and CI status
- constraints (backward compatibility, performance, security)
- repository instructions (`CLAUDE.md`, `AGENTS.md`, `docs/`) and the closest existing
  implementation of the same kind of thing
- other in-flight work touching the same files (e.g. `gh pr list --search <path>`)

If context is missing, ask concise clarifying questions.

## Review workflow

1. Understand intent
- Summarize what the change is supposed to do.
- Confirm assumptions and non-goals.

2. Scan for high-risk areas first
- auth/authz, input validation, data writes, migrations
- concurrency/state management, caching, retries/timeouts
- external API boundaries and error handling

3. Check correctness
- Look for logical errors, edge cases, null/empty handling, off-by-one issues.
- Verify invariants and failure paths, not only happy path.

4. Check security and privacy
- Injection risks, unsafe deserialization, broken access control.
- Secret leakage in logs/config.
- Data exposure in responses/errors.

5. Check performance and reliability
- N+1 queries, unnecessary loops, expensive allocations.
- Blocking I/O in hot paths.
- Retry storms, missing circuit breakers/timeouts.

6. Check tests and observability
- Check that the behaviour that matters and is likely to break is tested, ideally
  through the public entry point. Ask for a test where untested behaviour is high-risk
  (data, security, money, PHI), even if the trigger is rare; for low-risk edge cases
  or races, a one-off verification noted in the PR is enough.
- Flag redundant or disproportionate tests too. Both follow `../tdd/SKILL.md`
  ("What Earns a Test", "Bug Fixes").
- Ensure errors are surfaced with actionable logs/metrics.

7. Evaluate maintainability
- Naming clarity, complexity, cohesion (duplication: see step 8).
- API consistency and backward compatibility.
- Adherence to existing project conventions.

8. Design and judgment
Agents are usually good at correctness; most misses are judgment calls and patterns.
- **Reuse:** does a new component/function/hook/model duplicate or overlap one that
  exists? Search for it. Prefer extending (refactoring if needed) over a one-off.
- **Abstraction:** right size and granularity? A wrapper/boilerplate layer that adds
  nothing, or a one-off that should be general? Names scoped to the concept rather
  than to one caller? (General *names*, not speculative machinery.)
- **Placement:** does the logic live in the right layer, or wherever was convenient
  (call site, open file, entry point)?
- **Rule drift:** copies of the same list/mapping/logic. Consolidate, or add an
  exhaustiveness/drift check if they must stay separate.
- **Implicit side effects:** hidden writes, mutation, I/O, or ordering dependencies.
  Make them explicit in code or remove them.
- **Real scale:** check against real data sizes, traffic and query patterns. Will it
  hold up? Conversely, is it overbuilt for the actual load?
- **Scope:** solves the actual requirement end to end, without dragging in a redesign.
- **Docs:** stale, inconsistent, or duplicated docs/instructions. Code over docs; flag
  repo instructions the change makes stale.

A concrete defect found here (duplication that will drift, a hidden side effect, a
query that won't scale) is a normal finding with severity. A genuine tradeoff with no
clear right answer is a **review point** for a human (see output).

9. Produce prioritized feedback
- Tag each finding by severity: `high`, `medium`, `low`, `nit`.
- Include file path, approximate location, why it matters, and concrete fix suggestion.
- Separate blocking issues from follow-up improvements.

## Output format
Use this structure:

1. **Summary** (2-5 bullets): intent, and **scope**, including what it deliberately
   doesn't cover; size (non-test vs test lines added), noting a natural split if it's
   well past the **Change size** guideline in `AGENTS.core.md` (if loaded; otherwise only
   where a split clearly helps review). Non-blocking
2. **Blocking issues** (if any)
   - Severity, path, issue, suggested fix
3. **Non-blocking improvements**
4. **Review points** (H1, H2, ...): judgment calls that need a human, each with the
   options and your recommendation
5. **Verification**: what was actually run (tests, e2e runs, output), what's left to
   CI, and what remains unverified; plus test gaps
6. **Pattern changes**: departures from existing behavior or conventions
7. **Risk**: who/what it touches, failure modes, blast radius; rollout and revert
   (flags, ramp, how to verify in prod) when relevant
8. **Overlaps**: in-flight work touching the same area; deferred items and why
9. **Merge recommendation** (`approve`, `approve-with-follow-ups`, `request-changes`)

Omit sections 6-8 when empty.

## Guardrails
- Do not invent behavior not present in the diff.
- Do not over-index on style nits when correctness/security issues exist.
- Be specific and actionable; avoid vague comments.
- If uncertain, state uncertainty and what evidence is needed.
- Do not expose secrets from code, logs, or environment.
