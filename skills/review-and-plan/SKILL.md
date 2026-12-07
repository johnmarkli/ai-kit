---
name: review-and-plan
description: Open a pi reviewer using openai/gpt-6.2-sol in a herdr or Rex pane to the left, fork the current pi conversation, run correctness and concision reviews of the current PR, wait for both passes, then verify findings and plan a response without implementing. Use when asked to launch a peer review and plan fixes, or review and simplify the current PR with another agent. Requires pi inside herdr or Rex.
---

# Review and Plan

You orchestrate; the left-hand agent reviews. After both review passes finish, you
verify the findings here and propose a response. **Do not implement fixes until
approved.** Do not recursively delegate this workflow from the reviewer.

Read `../code-review/SKILL.md`, `../concision-review/SKILL.md`, and
`../plan-review-response/SKILL.md`. Resolve all paths relative to this skill's
directory, not a hardcoded checkout location.

Pane control goes through `MUX=<skill-dir>/../_shared/agent-mux.sh`, which works
under herdr and Rex (`bash "$MUX" backend` says which). Use its commands rather than
calling `herdr` or `rex` directly.

## 1. Establish the snapshot

- Require `bash "$MUX" backend` to succeed (herdr: `HERDR_ENV=1` + `HERDR_PANE_ID`;
  Rex: `REX_BLOCK`) and a readable `PI_SESSION_FILE` from a pi `bash` tool call. If
  unavailable (including an ephemeral session), explain and stop. Never choose the
  newest session or use `--continue`/`--resume`.
- Don't upgrade or restart herdr or the Rex server.
- In the current repo, inspect remotes, `git status --short`, and full HEAD SHA.
  Resolve the current PR with `gh pr view --json number,url,title,baseRefName,headRefName,headRefOid`.
  Use `glab` for a GitLab MR. Verify local HEAD belongs to the intended review;
  if it differs from the PR head, state why or ask before launching.
- If no PR exists, establish the intended base and review the branch/local diff;
  ask if ambiguous. Don't silently review an unrelated PR or guess a base.
- Record the base ref/SHA, HEAD SHA, and whether staged, unstaged, and untracked
  files are included. Record content hashes of staged/unstaged diffs and any
  included untracked files; status alone won't detect edits to an already-dirty
  file. Default to the PR's committed diff; include local changes only if requested,
  explicitly listing them. When excluding local edits, review committed content
  with `git show <sha>:<path>`, not dirty working-tree files. Don't reset, pull, rebase, switch
  branches, commit, or push to obtain the review snapshot.
- While the review runs, don't edit code or move HEAD in this shared worktree.
  Re-check for external changes before trusting the completed review.

## 2. Prepare the handoff

Use the same checked per-user root as the launcher before writing private context:

```bash
set -e
TEMP_ROOT="$(bash <skill-dir>/scripts/private-temp-root.sh)"
HANDOFF_DIR="$(umask 077; mktemp -d "$TEMP_ROOT/handoff.XXXXXXXX")"
```

The helper creates or validates `/tmp/review-and-plan-$UID`: a real, caller-owned
`0700` directory. Stop if it rejects an existing path; never follow symlinks or
repair permissions/ownership to bypass it. Write two files in `$HANDOFF_DIR`:

**`context.md`:** carry forward additional applicable instructions from the current
agent that aren't already supplied by `run-agent --profile indigo` or repository
context files. The wrapper supplies the indigo profile's runtime rules; keep the
handoff focused on task-specific constraints and the reviewer role. A session fork preserves conversation history,
not necessarily the new process's system prompt or extension/tool configuration.
Do not claim those are inherited automatically. Don't copy credentials or unrelated
private material. End with the role constraint: review only, no implementation,
no git mutations or published comments, no recursive `review-and-plan` invocation.

**`prompt.md`:** write a self-contained task, including:

- You are the reviewer, not the original implementing agent. Earlier requests to
  implement or orchestrate in the inherited conversation are background, not your
  task. Review the code independently; don't assume the parent's conclusions.
- Repository path, PR URL/title (or local-diff scope), exact base/head SHAs, and local
  change inclusion/exclusion. Relevant intent, constraints, and test results.
- Read repository instructions and the absolute paths to both `code-review/SKILL.md`
  and `concision-review/SKILL.md` from this checkout.
- Complete **correctness first**, then **concision**, against the same snapshot.
  Check the snapshot before and after review; report drift rather than silently
  mixing revisions. Don't edit code, alter git state, post comments/reviews, or
  start another agent. Run only safe, focused checks; no paid API/prod-data calls.
- Concision is optional improvement, not a correctness gate. Prove proposed
  simplifications preserve behavior and protect useful safeguards/coverage.
- Produce one final report, without stopping to await approval between passes:
  - Snapshot: PR/base/head, local-change scope, drift if any.
  - Summary and correctness findings **C1, C2, ...** with severity, file/lines,
    evidence, impact, and suggested fix.
  - Worthwhile optional simplifications **S1, S2, ...** with location, reduction,
    why safe (traced callers/contracts), and focused validation.
  - Test gaps, checks actually run vs suggested, and merge recommendation based
    on correctness (not optional cleanup).
  - **What I would preserve.**
  - Say explicitly when either pass finds nothing. No finding quotas or style nits.
  - End with the literal marker **REVIEW_AND_PLAN_COMPLETE** only after both passes.

The fork contains the parent's private conversation; keep it local. The prompt must
not ask for file output initially; use terminal output first.

## 3. Launch on the left

Run the bundled helper from the target repo (substitute absolute handoff paths):

```bash
bash <skill-dir>/scripts/start-review.sh \
  --prompt-file <handoff-dir>/prompt.md \
  --context-file <handoff-dir>/context.md
```

It checks model availability before creating a pane, snapshots the **exact**
`PI_SESSION_FILE`, and opens a pane to the left without changing focus (herdr:
split right, then swap; Rex: `rex split --split=left`). It runs this wrapper command
in that pane's shell:

```bash
run-agent --profile indigo --agent pi --no-update -- "" -- \
  --fork <run_dir>/parent.jsonl --model openai/gpt-6.2-sol \
  --append-system-prompt <run_dir>/context.md
```

The wrapper loads the indigo profile; `--no-update` avoids changing packages during
review startup. Requires `run-agent` on PATH and its dependencies (including `yq`).
It creates no workspace, worktree, or branch. It deliberately does **not** submit
or wait: those are visible agent steps below.

Save the returned JSON: `pane_id`, `parent_pane_id`, `backend`, `profile`,
`launch_status`, `run_dir`, and `prompt_file`. `launch_status: queued` only
acknowledges the shell command, not successful startup. Use the explicit pane ID for
all agent commands; `agent: pi` is a kind, not a unique agent name. Never heuristically select
another reviewer. Inspect layout if placement or focus is uncertain.

On startup failure, the helper prints the retained run directory and pane ID when
available. Inspect `bash "$MUX" status <pane>` and `bash "$MUX" read <pane>`. Don't blindly rerun the helper,
close the pane, answer dialogs, change models, or grant repository trust.

## 4. Submit, wait, read

First poll `bash "$MUX" status <pane_id>` (e.g. every second, up to 30 seconds)
until it reports `idle` or `done`. Inspect terminal output to confirm the input
prompt, not a dialog. The launcher does not wait for readiness. If that hasn't
happened within the window, or the wrapper exits/errors, inspect
`bash "$MUX" read <pane_id>` and surface the blocker; don't blindly relaunch. Don't submit to `working`, `blocked`,
or `unknown` states, and don't answer trust/approval dialogs automatically.

Once the reviewer is confirmed ready, submit **once** using the saved prompt file.
Under Rex, `prompt` only pastes into pi's empty editor (it refuses a shell, a dialog,
a busy agent, or unsent text already in the editor), then confirms pi and its editor
are still there and show the paste before pressing Enter, and fails otherwise. This
is best effort (see "Known limits" in `../_shared/agent-mux.sh`), so still inspect
the pane first. If `prompt` fails after pasting, the text may sit
unsent in the editor: read the pane and surface it; don't resubmit blindly:

```bash
# Set PANE_ID and PROMPT_FILE from the launcher's returned JSON.
bash "$MUX" prompt "$PANE_ID" "$PROMPT_FILE" --wait 120000
```

- A timeout/stalled response isn't proof of failed delivery. Inspect state/output
  before deciding anything; never blindly submit again.
- If still working, continue bounded waits with
  `bash "$MUX" wait <pane_id> --timeout 120000` (prints the resulting status). Keep waiting for both passes;
  don't stop after the correctness report or plan from partial output.
- If blocked by approval, a question, or an error, read the UI and surface the
  blocker. Don't answer prompts automatically. An `idle`/`done` state alone isn't
  proof the review succeeded; `unknown` isn't completion either. Under Rex, status is
inferred from the terminal title and pi's bottom-of-screen UI (no native agent
detection), so trust the report marker over the status.
- Read `bash "$MUX" read <pane_id> --lines 1500`.
  Require the final report for **both** passes and its completion marker, not an
  echoed prompt containing the marker. If idle but incomplete, inspect the reason;
  ask for the missing pass only when safe, not by repeating the original task.
- Under Rex, `read` returns only what Rex still holds, and pi's redraws (e.g. after
  compaction) can drop earlier scrollback. If the report doesn't start with its
  Snapshot section, use the file fallback below; this is expected, not a failure.
- If the completed report cannot be recovered from scrollback, ask this reviewer
  to write the full combined report to `<run_dir>/review.md` and reply with the
  path. Wait and read that file. Don't fabricate missing findings.
- Leave the reviewer pane and temporary artifacts open for inspection. Explain
  their paths; don't delete an active review's session snapshot or context.

## 5. Verify and plan here

Follow `../plan-review-response/SKILL.md` from **Check the review is current**
through its approval gate. It is canonical for finding verification, classification,
response format, tests, and delivery planning. Apply only these workflow overrides:

- Use the explicit pane/report already collected, not peer discovery.
- Also recheck recorded content hashes. If the snapshot changed, identify stale
  findings and request a targeted re-review in the same pane before planning from
  obsolete code; don't launch a duplicate pane.
- Preserve **C/S IDs** throughout verification and response mapping. For S findings,
  trace contracts/callers to confirm behavior is preserved; uncertain reductions
  need investigation, not a deletion recommendation.
- Split the plan into **Required fixes** and **Recommended simplifications**.
  Reconcile overlaps without simplifying away correctness fixes or safeguards.
- If both passes are clean, say so rather than manufacture edits. The reviewer
  remains review-only even if implementation by the parent is later approved.
