---
name: review-and-plan
description: Reuse this workspace's existing reviewer pane, or open a pi reviewer using openai/gpt-6.2-sol in a herdr or Rex pane to the left (forking the current pi conversation when it's short); run correctness and concision reviews of the current PR, wait for both passes, then verify findings and plan a response without implementing. Use when asked to launch a peer review and plan fixes, or review and simplify the current PR with another agent. Requires pi inside herdr or Rex.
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
  Rex: `REX_BLOCK`). Forking a *new* reviewer from this conversation also needs a
  readable `PI_SESSION_FILE` from a pi `bash` tool call; without it (including an
  ephemeral session), launch with `--fork never` (section 4). Never choose the newest
  session or use `--continue`/`--resume`.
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

## 2. Reuse an existing reviewer

Before launching, look for a reviewer already open in this workspace for this repo.
Reuse it rather than opening another pane, unless the user asks for a fresh one:

```bash
bash <skill-dir>/scripts/find-reviewer.sh   # read-only; run from the repo root
```

It matches only panes labelled `review-and-plan <run-id>` by `start-review.sh`, with
the same cwd and pi running. Unlabelled panes are never adopted heuristically. Rex
doesn't report a pane's cwd, so there the cwd comes from the run dir's `reviewer.json`
and a reviewer whose run dir is gone isn't reused. Under herdr the run dir may be
gone (`/tmp` is cleared at boot while herdr restores panes); then `last_review` is
null. Act on `status`:

- **`reusable`** (idle/done): skip the snapshot fork and launch (section 4). Create
  a handoff dir (section 3) and write only `prompt.md`; there's no `context.md`, since
  the reviewer keeps its original context. The reviewer only knows the conversation
  up to its fork plus its earlier reviews, so make the prompt self-contained:
  - **Same PR and `last_review.head` known:** a re-review following
    `../re-review/SKILL.md` from `last_review.head` to the current HEAD. Restate what
    changed per earlier finding ID and any new intent or decisions since.
  - **Different PR, or no `last_review`:** a full review in the section 3 format,
    stating the new scope and that earlier reviews in its history are background only.
  - Keep the same constraints, report format, report file, completion marker, and
    short summary reply.
  Then continue at section 5 with `pane_id` from the JSON. Skip the readiness poll;
  `prompt` re-checks the pane right before submitting (`bash "$MUX" status <pane_id>`
  must show `idle`/`done`).
- **`busy`** (working/blocked/unknown): don't submit, launch, or answer its dialogs.
  Tell the user which pane is busy and ask whether to wait or launch a fresh reviewer.
- **`none`**: launch a new reviewer (sections 3–4). If `stopped_panes` lists labelled
  panes where pi has exited, mention them; don't restart or close them.

## 3. Prepare the handoff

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
  - Title: `# Review: [PR #<number>: <title>](<PR URL>)` (pi shows just the text,
    clickable; local diff: the branch and base instead).
  - Snapshot: PR/base/head, local-change scope, drift if any.
  - Summary (incl. scope and what it deliberately doesn't cover) and correctness
    findings **C1, C2, ...** with severity, file/lines, evidence, impact, and
    suggested fix. Concrete design defects from code-review's design-and-judgment
    step are C findings.
  - Review points **H1, H2, ...**: genuine judgment calls for a human, with options
    and a recommendation.
  - Verification (checks run vs left to CI vs unverified, plus test gaps), pattern
    changes, risk/blast radius, and overlaps with in-flight work, per code-review's
    output format.
  - Worthwhile optional simplifications **S1, S2, ...** with location, reduction,
    why safe (traced callers/contracts), and focused validation.
  - Merge recommendation based on correctness (not optional cleanup).
  - **What I would preserve.**
  - Say explicitly when either pass finds nothing. No finding quotas or style nits.
  - End with the literal marker **REVIEW_AND_PLAN_COMPLETE** only after both passes.

Write `prompt.md` so it works without the conversation: a long session starts the
reviewer fresh (section 4), so scope, SHAs, intent and decisions must all be in it. A
fork contains the parent's private conversation; keep it local. The prompt must
ask the reviewer to write the final report to `<handoff-dir>/review.md` (absolute
path), ending with the completion marker, and then reply with a short summary instead
of the report. Say the path is required exactly as given (repo or profile temp-file
rules, such as indigo's `/tmp/<branch>/`, don't apply to it), and that if it can't
write there it should say so in its reply rather than choose another path:

```text
[PR #<number>: <title>](<PR URL>)
Report: <handoff-dir>/review.md
Recommendation: <approve / approve with follow-ups / request changes>
- C1 (<severity>): <one line, file:line>
- H1: <decision needed, one line>
- S1: <one line>
```

At most ~10 lines, one line per finding ("No findings" when both passes are clean),
in fresh words: no evidence, fixes or sentences copied from the report. The cap wins:
with more findings, end with "+N more in the report". Why: the file is what you read
(herdr scrollback from a narrow pane is often unreadable, and under Rex pi's redraws,
e.g. after compaction, can drop it), and re-printing a long report right after writing
it is where OpenAI's usage-policy flag has hit reviewers.

## 4. Launch on the left (only when no reviewer was reused)

Run the bundled helper from the target repo (substitute absolute handoff paths):

```bash
bash <skill-dir>/scripts/start-review.sh \
  --prompt-file <handoff-dir>/prompt.md \
  --context-file <handoff-dir>/context.md
```

`--fork auto` (the default) forks this conversation only when its session file is
under ~400 KB (~100k tokens); a longer, multi-topic session would start the reviewer
over its context window, where compaction can fail outright. Then the reviewer starts
fresh with only `prompt.md` and `context.md`. `--fork always` / `--fork never`
override. The JSON's `forked` says which happened.

It checks model availability before creating a pane, snapshots the **exact**
`PI_SESSION_FILE` when forking, opens a pane to the left without changing focus (herdr: split
right, then swap; Rex: `rex split --split=left`), labels it `review-and-plan <run-id>`
(its identity for reuse; `reviewer.json` in the run dir records it), and runs this
wrapper command in that pane's shell:

```bash
run-agent --profile indigo --agent pi --no-update \
  --append-context <run_dir>/context.md -- "" -- \
  [--fork <run_dir>/parent.jsonl] --model openai/gpt-6.2-sol
```

`context.md` joins the profile context, which the `run-agent-context` pi extension
keeps in the session (by ID; the text stays in `~/.local/state/run-agent/`), so a
reviewer that Rex resumes after a restart keeps its role. Without the extension
(`scripts/install.sh` links it), run-agent falls back to the flag and Rex won't resume it.
pi's own `--append-system-prompt` would stop Rex from resuming it at all.

The wrapper loads the indigo profile; `--no-update` avoids changing packages during
review startup. Requires `run-agent` on PATH and its dependencies (including `yq`).
It creates no workspace, worktree, or branch. It deliberately does **not** submit
or wait: those are visible agent steps below.

Save the returned JSON: `pane_id`, `parent_pane_id`, `backend`, `label`, `profile`, `forked`,
`launch_status`, `run_dir`, and `prompt_file`. `launch_status: queued` only
acknowledges the shell command, not successful startup. Use the explicit pane ID for
all agent commands; `agent: pi` is a kind, not a unique agent name. Select existing
reviewers only through `find-reviewer.sh`, never heuristically. Inspect layout if
placement or focus is uncertain.

On startup failure, the helper prints the retained run directory and pane ID when
available. Inspect `bash "$MUX" status <pane>` and `bash "$MUX" read <pane>`. Don't blindly rerun the helper,
close the pane, answer dialogs, change models, or grant repository trust.

## 5. Submit, wait, read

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
# New reviewer: PANE_ID/RUN_DIR/PROMPT_FILE from the launcher's JSON.
# Reused reviewer: PANE_ID/RUN_DIR from find-reviewer.sh; PROMPT_FILE=<handoff-dir>/prompt.md.
bash "$MUX" prompt "$PANE_ID" "$PROMPT_FILE" --wait 120000
```

Then wait with the bundled helper rather than your own loop, which would miss a
reviewer that stopped without writing the report (e.g. wrote it elsewhere, or hit an
error):

```bash
bash <skill-dir>/scripts/wait-review.sh "$PANE_ID" <handoff-dir>/review.md [--timeout 1800]
```

It checks the report and the reviewer's status every 10 s and prints only the
outcome. Exit 0: the report is complete. Exit 3 (`idle-without-report`): the reviewer
went idle without a complete report; the missing-report rule below applies (read the
pane there: its short reply usually says why). Exit 4: blocked, gone, or status
unknown/remote for 6 checks; read the pane and surface it. Exit 2: deadline reached
without an outcome; run it again (bounded) or ask the user. Status detection can lag (herdr: `agent_prompt_stalled`; Rex: inferred
from the screen), so it ignores early idles and treats the report marker as the
completion signal.

- A timeout/stalled `prompt` response isn't proof of failed delivery. Inspect
  state/output before deciding anything; never blindly submit again.
- Keep waiting for both passes; don't stop after the correctness report or plan from
  partial output.
- If blocked by approval, a question, or an error, read the UI and surface the
  blocker. Don't answer prompts automatically. An `idle`/`done` state alone isn't
  proof the review succeeded; `unknown` isn't completion either. Under Rex, status is
  inferred from the terminal title and pi's bottom-of-screen UI (no native agent
  detection), so trust the report marker over the status.
- Read `<handoff-dir>/review.md`: plan from the file, never from the pane's summary.
  Require the final report for **both** passes and its completion marker, not an
  echoed prompt containing the marker. If idle but incomplete, inspect the reason;
  ask for the missing pass only when safe, not by repeating the original task.
- If the report file is missing or incomplete, read the pane (`bash "$MUX" read
  <pane_id>`) for the reason. Only if the reviewer is `idle`/`done` with an empty
  editor (no dialog, error to surface, or work still running), ask it once to write
  the full report to that path and reply with the short summary. If it's still missing
  or incomplete after a bounded wait, report the blocker: don't plan or record the run,
  and don't fabricate missing findings.
- Only once the report has **both** passes and its completion marker, record it so
  the next run can re-review from this head. Never record a request that didn't
  finish: find-reviewer uses the last row as the re-review baseline.
  ```bash
  mkdir -p -m 700 "$RUN_DIR"   # may have been wiped at boot
  jq -nc --arg pr "<pr-url>" --arg base "<base-sha>" --arg head "<head-sha>" \
    --arg report "<handoff-dir>/review.md" \
    '{at: (now | todate), pr: $pr, base: $base, head: $head, report: $report}' \
    >> "$RUN_DIR/reviews.jsonl"
  ```
- Leave the reviewer pane and temporary artifacts open for inspection. Explain
  their paths; don't delete an active review's session snapshot or context.

## 6. Verify and plan here

Follow `../plan-review-response/SKILL.md` from **Check the review is current**
through its approval gate. It is canonical for finding verification, classification,
response format, tests, and delivery planning. Apply only these workflow overrides:

- Use the explicit pane/report already collected, not peer discovery.
- Also recheck recorded content hashes. If the snapshot changed, identify stale
  findings and request a targeted re-review in the same pane before planning from
  obsolete code; don't launch a duplicate pane.
- Preserve **C/S/H IDs** throughout verification and response mapping. H points go
  under **Decisions needed** with the reviewer's and your recommendation. For S findings,
  trace contracts/callers to confirm behavior is preserved; uncertain reductions
  need investigation, not a deletion recommendation.
- Check CI (`gh pr checks`, read-only) and fold failures into **Required fixes**
  as **CI1, CI2, ...** with the failing log excerpt and cause; wait for approval
  like any other fix.
- Check the size against the **Change size** triggers in `AGENTS.core.md` (past ~250
  non-test lines, or tests past 1:2, from the PR's base). Past either, the plan says what
  happens: tests to fold or a safe split where there is one, otherwise one line on why
  it stays ("cohesive" alone isn't a reason; tests that earn their place are).
- A finding doesn't automatically earn a test: fix and verify it, and add one only as
  `../tdd/SKILL.md` **Bug Fixes** says.
- Split the plan into **Required fixes** and **Recommended simplifications**.
  Reconcile overlaps without simplifying away correctness fixes or safeguards.
- If both passes are clean, say so rather than manufacture edits. The reviewer
  remains review-only even if implementation by the parent is later approved.
