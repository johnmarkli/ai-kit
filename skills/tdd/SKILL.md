---
name: tdd
description: Use when creating a plan, implementing any feature or bugfix, before writing implementation code
---

# Test-Driven Development (TDD)

## Overview

Write the test first. Watch it fail. Write minimal code to pass.

**Core principle:** if you didn't watch the test fail, you don't know if it tests the
right thing.

**Second principle:** tests have a cost (reading, upkeep, slower changes). Write the
fewest tests that give real confidence in the behaviour that matters, not one per
code path.

## When to Use

Test first for:
- New features and behaviour changes, including behaviour driven by configuration,
  prompts or skills (e.g. an access default)
- Bug fixes that need a lasting guard (see Bug Fixes)
- Refactors of code without coverage, when the refactor is risky

Don't write tests for changes that don't alter behaviour:
- Wording in documentation, skills or prompts; cosmetic configuration
- Generated code and throwaway prototypes
- Trivial wiring, renames, or code an existing test already exercises

## Red-Green-Refactor

```
1. RED: write a failing test for the behaviour (or add a case to an existing test)
2. GREEN: write the minimum code to make it pass
3. REFACTOR: clean up while the tests stay green
4. REPEAT: only for behaviour the tests don't cover yet
```

Write the test before the code. If code came first, write the test and check that it
fails without the change (revert or stub it) before relying on it.

## What Earns a Test

Add a test only when all of these hold:
1. **It protects behaviour someone relies on:** a caller, a user, a documented contract.
2. **It could plausibly break:** real logic, edge cases that occur in practice, past bugs.
3. **No existing test already covers it.**

Prefer:
- **The highest boundary that's still fast:** test through the public entry point (CLI,
  script, API, component) rather than each helper. One test there often covers what
  several unit tests would.
- **Cases over copies:** extend an existing test with a case (table, subtest,
  parametrize) instead of a near-duplicate test.
- **One happy path plus the edge cases that matter**, not every combination.
- **One layer per rule:** test a rule where it lives (or at the boundary that
  exercises it). Don't re-check it in model, service and component tests as well.
- **Small, synthetic fixtures:** build test data with small builder/factory helpers or
  inline minimal values. For contract tests, copy a real payload's shape (field names
  and types, trimmed to what the code reads) with made-up values; never commit real
  data.

Don't test:
- Exact error or log message wording (check the outcome; match a key phrase at most)
- Behaviour of fakes, mocks, or third-party libraries
- Implementation details a refactor would change without changing behaviour
- Low-risk rare races and unlikely interleavings that need elaborate fixtures; reason
  about them, verify once, and note it in the PR instead (see Bug Fixes)

## Bug Fixes

Reproduce the bug first (a failing test or a quick scripted reproduction). Risk, not
rarity or test size, decides what happens next:
- **Consequential failures** (data loss or corruption, security or access control,
  money, PHI): keep the smallest lasting regression test, even if the trigger is rare
  or the setup is larger than usual. If no reliable test is feasible, say so in the PR
  and name the remaining risk.
- **Likely to recur:** keep a short regression test.
- **Otherwise verify once and say so in the PR:** how it was reproduced and that the fix
  resolves it. Low-risk rare edge cases and races usually belong here.

The same applies to review findings: a finding is fixed and verified; it doesn't
automatically earn a permanent test.

## Budget

As a rough guide, a change's tests should be **about half the size of its non-test code
or less** (around a third is typical). This is a prompt to look, not a cap: if the test
diff is larger, check for near-duplicate tests to merge into cases, tests that re-check
what another covers (including at another layer), oversized fixtures, and low-risk
rare-case checks that a one-off verification would do. Tests that earn their place stay,
even when they outweigh a small fix.

## Anti-Patterns

- Testing mock behaviour instead of real behaviour
- Adding test-only methods or flags to production code
- Mocking without understanding the dependency
- A new test per review finding or per code path
- Re-testing the same rule at several layers
- Fixtures more complex than the code under test
