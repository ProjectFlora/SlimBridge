# Issue Workflow (Issue → Pull Request → Ready to Merge)

This is the entry point for handling development work based on a GitHub Issue. It defines the execution modes, the phases, and how scheduled runs choose their work. Read [common-rules.md](common-rules.md) before any phase.

## Execution modes

- **Manual mode**: I specify the issue or PR number. Ask questions in this session and wait for my answer.
- **Scheduled mode**: Started by an Orca automation. Pick the target yourself; post questions as Issue comments and end the run.

If the request does not explicitly say "scheduled mode", treat it as manual mode.

If the request names no issue or PR number, do not ask for one: choose the target yourself, following "Choosing a target" below. In manual mode, still ask questions and report in this session.

## Phases

The work is split into three phases, so that each can run in its own session, with its own model.

| Phase | Steps | File | Output for the next phase |
|---|---|---|---|
| `plan` | 1–2: understand the issue, decide the approach | [phase-plan.md](phase-plan.md) | A plan comment on the issue |
| `implement` | 3–5: implement, self-review, open the PR | [phase-implement.md](phase-implement.md) | A PR labeled `agent-pr` |
| `pr` | 6–7: handle CI and reviews, final report | [phase-pr.md](phase-pr.md) | A final report |

Read only the files for the phases you run, plus [common-rules.md](common-rules.md). Do not read [design-notes.md](design-notes.md) unless the issue asks you to change these workflow rules.

### Which phases to run

The request names the phases with `Phases: {list}`. Without it, run all phases (`Phases: all`).

- Manual mode examples:
  - `Follow docs/agent-workflows/issue-to-pr.md for Issue #{number}.` → all phases, in order
  - `Phases: plan. Follow docs/agent-workflows/issue-to-pr.md for Issue #{number}.`
  - `Phases: implement. Follow docs/agent-workflows/issue-to-pr.md for Issue #{number}.`
  - `Phases: pr. Follow docs/agent-workflows/issue-to-pr.md for PR #{number}.`
- Scheduled mode examples (one automation per line, each may use a different model):
  - `Scheduled mode. Follow docs/agent-workflows/issue-to-pr.md.` → all phases
  - `Scheduled mode. Phases: plan. Follow docs/agent-workflows/issue-to-pr.md.`
  - `Scheduled mode. Phases: implement. Follow docs/agent-workflows/issue-to-pr.md.`
  - `Scheduled mode. Phases: pr. Follow docs/agent-workflows/issue-to-pr.md.`

### Target order (scheduled mode)

An automation can set the order in which "Choosing a target" checks its lines, with `Order: {list}` in its prompt:

- `Scheduled mode. Order: priority, ready, pr, implement, plan. Follow docs/agent-workflows/issue-to-pr.md.`

| Token | Meaning |
|---|---|
| `pr` | Lines 0 and 1 of "Choosing a target" (reported PRs that regressed, PRs in progress) |
| `stalled` | Line 2 (stalled work) |
| `implement` | Line 3 (`agent-implement`) |
| `ready` | Line 4 (`agent-ready`, end-to-end) |
| `plan` | Line 5 (`agent-plan`) |
| `priority` | Not a line. As the first token, it makes the issue's Priority the first sort key across all lines (see below) |

- Without `Order:`, the order is `pr, stalled, implement, ready, plan`, the line order below
- Line tokens left out of the list follow the listed ones, in that default order
- `Phases:` still applies: lines for phases this run does not handle are skipped, whatever the order says
- State the order you used in the first message of the run (manual mode) or in the claim comment (scheduled mode)

**Priority** is the `Priority` issue field (a GitHub issue field on the issue itself, not a GitHub Projects field; see "How to retrieve results" in [common-rules.md](common-rules.md)), ranked `Urgent` > `High` > `Medium` > `Low` > not set. A PR takes the Priority of its linked issue.

- Within any line, pick the candidate with the highest Priority, and among equal Priorities the oldest. Where a line below says "the oldest", read it this way
- With `priority` as the first token of `Order:`, collect the candidates of every line this run handles, then pick the one with the highest Priority. Among equal Priorities, the line order given by the rest of the list decides, then the oldest
- If the Priority field cannot be retrieved (see "Verification Rules" in [common-rules.md](common-rules.md)), treat every candidate as "not set", so that the line order alone decides, and say so where you state the order

### Priority and Effort filters (scheduled mode)

An automation can limit itself to some values of the issue's `Priority` and `Effort` issue fields (on the issue itself, not in GitHub Projects), so that automations with different models share the work:

| Filter | Values (`none` = field not set) | Applies to |
|---|---|---|
| `Priorities: {list}` | `Urgent`, `High`, `Medium`, `Low`, `none` | Every line of "Choosing a target" |
| `Efforts: {list}` | `Very High`, `High`, `Medium`, `Low`, `Very Low`, `none` | Every line, unless `Implement efforts:` replaces it |
| `Implement efforts: {list}` | Same as `Efforts:` | Replaces `Efforts:` on the implement-only lines: stalled work resumed in the implement phase, and the implement phase (`agent-implement`). Without it, those lines use `Efforts:` |

End-to-end issues (`agent-ready`) are planned and implemented in one run, so their line uses `Efforts:`, not `Implement efforts:`.

- A candidate must match every filter that applies to its line; candidates outside any of them are skipped. A PR uses its linked issue's values
- If a field that a filter uses cannot be retrieved, do not guess: handle nothing in this run, and say so in the run's output. Work must not go to the wrong automation
- The filters are checked when choosing a target. A run that already holds a claim finishes its phase even if a value changes; the next phase goes to the automation that matches the new values
- I may set or change Effort at any time, for example when creating the issue or when approving the plan; the plan's "Effort estimate" (see [phase-plan.md](phase-plan.md)) can help when it is not set yet. Agents do not change the field

### Precheck (scheduled mode)

The automation's precheck (`scripts/agent-precheck.sh`) only decides whether a run starts; it does not change what a run does. How to configure it is in [design-notes.md](design-notes.md).

### Flows

Each issue follows one of two flows. In scheduled mode, its label decides which.

- **End-to-end flow** (`agent-ready`): plan and implement in one run, without waiting for my approval of the plan. The plan comment is still posted as a record
- **Split flow** (`agent-plan`): post the plan and stop. I approve it before implementation starts

In manual mode, the flow follows the phases I request: all phases is end-to-end, and a single phase is one step of a split flow.

---

## Scheduled Mode Rules

### Labels

| Label | Set by | Meaning |
|---|---|---|
| `agent-ready` | Me | End-to-end flow: start or resume the work |
| `agent-plan` | Me | Split flow: start or resume the plan phase |
| `agent-plan-review` | Agent | Split flow: the plan is posted and waits for my approval |
| `agent-implement` | Me | Split flow: the plan is approved; start or resume the implement phase |
| `agent-in-progress` | Agent | The agent is working on it, or its PR is in the PR phase |
| `agent-needs-input` | Agent | Waiting for my answer or decision |
| `agent-done` | Agent | Ready to merge (waiting for my merge) |
| `agent-pr` | Agent | PR created by the agent (applied to PRs) |

### Transitions

| When | Who | Issue label change |
|---|---|---|
| Starting or resuming work | Agent | `agent-ready`, `agent-plan`, or `agent-implement` → `agent-in-progress` |
| Plan posted (split flow) | Agent | `agent-in-progress` → `agent-plan-review` |
| Approving the plan | Me | `agent-plan-review` → `agent-implement` |
| Asking for a revised plan | Me | Comment on the issue, then `agent-plan-review` → `agent-plan` |
| PR opened | Agent | Stays `agent-in-progress` (the PR phase takes over) |
| Pausing for input | Agent | `agent-in-progress` → `agent-needs-input` |
| After answering | Me | `agent-needs-input` → the `resume-label` in the pause comment |
| Final report | Agent | `agent-in-progress` → `agent-done` |
| A reported PR no longer meets the final-report criteria | Agent | `agent-done` → `agent-in-progress` (see "Rechecking reported PRs") |
| Asking for more work after the report | Me | Comment on the PR or the issue, then `agent-done` → `agent-in-progress` (the PR phase picks it up) |

### Choosing a target (handle only one per run)
Check the following lines in the target order (see "Target order" above; by default, the order of the numbers), skipping lines for phases this run does not handle, and handle the first match.

0. **Reported PR that regressed** (needs `pr`): see "Rechecking reported PRs" below
1. **PR phase** (needs `pr`): an open PR labeled `agent-pr` whose linked issue is labeled `agent-in-progress`, and that meets any of the following
   - The issue's last agent-marker comment (ignoring claim lifecycle comments; see [common-rules.md](common-rules.md)) is a `needs-input` marker with `phase=pr` for this PR. Decide from the label changes after that pause comment in the issue's timeline order, not from comments or timestamps (see "Pause or resume" under "Claiming an issue", item 6):
     - The pause is **settled**: a `labeled` entry for any `agent-` label other than `agent-in-progress` follows the pause comment (`agent-needs-input` when the pause completed, or another label when I moved the issue on), and the issue is `agent-in-progress` again because I resumed it. Resume, with or without a comment from me (a label change alone means "continue as is")
     - The pause is not settled (no such entry after the pause comment): the pause was interrupted before its label write. Finish it instead and do not resume, even if I commented in the meantime (the comment is read when I resume). This case takes precedence over every other condition of this line: none of them may resume an interrupted pause
   - The issue or the PR has a comment from me posted after your last agent-marker post on either of them, ignoring claim lifecycle comments (for example, more work requested after the final report)
   - Has unhandled feedback (including new replies on threads you already replied to)
   - Has failing CI
   - Has conflicts with the base branch
   - Meets all final-report criteria, including a [positive review on the current head](phase-pr.md#positive-review-on-the-current-head). This requirement applies only to reporting, not to the other triggers above
   → Follow [phase-pr.md](phase-pr.md) from step 6 (or go to step 7 if only the last condition applies)
2. **Stalled work** (needs `plan` or `implement`, as below): the oldest open issue labeled `agent-in-progress` that has no open PR, and whose claim has expired or whose handoff is unfinished (both defined below)
   - Expired: the latest claim (see "Claiming an issue": the newest claim that won) is marked `claim-won`, not released, and has an `until` in the past, and the latest agent activity (agent-marker comment or commit on its issue branch `issue-{number}-*`) is either before that `until` or more than 2 hours old. Activity just after the deadline only delays recovery by up to 2 hours; it never blocks it
   - An issue with no claim comment (started before claims existed), or with no claim that won (all withdrawn or unmarked), is stalled when its last agent activity is more than 2 hours old
   - **Unfinished handoff**: a run posted its handoff but its label write never happened. The issue's timeline, not the claims, decides whether the label was written: read every page, as in "Pause or resume" under item 6 of "Claiming an issue", and look only at the label entries after the handoff in timeline order. If the order cannot be established, change nothing and report it. A handoff is **settled** when a `labeled` entry for any `agent-` label other than `agent-in-progress` follows it: either its own label (the handoff finished) or a later one (I moved the issue on, for example by approving or resuming it, so the handoff is superseded). Check these first, before any phase recovery below, and if one applies, finish the handoff and end without resuming any phase:
     - The latest `needs-input` pause comment from an agent is not settled (no `agent-needs-input` entry, nor any other such label, after it): change the label to `agent-needs-input`
     - The latest plan comment has `flow=split` and is not settled (a split plan is always followed by `agent-plan-review`, and an approval adds `agent-implement`): change the label to `agent-plan-review`
     - A claim released with a `next-label` other than `agent-in-progress` (a release written before its label by an older version of these rules) is not settled after its claim comment: change the label to that `next-label`
   - **Finishing a handoff** (any case above): claim the issue as usual ("Claiming an issue", items 1–3), then run `handoff` (item 5) with the label above and `--after` set to the ID of the handoff comment you finish (for a release, its claim comment). Edit no other claim
     - The finisher's claim takes `phase` and `flow` from what it finishes, not from another claim (a released claim keeps neither): for a pause, `phase` from the pause marker and `flow` from its `resume-label` (`agent-ready`: end-to-end; `agent-plan` or `agent-implement`: split; `agent-in-progress`: the `flow` of the latest plan comment, or split if none records one); for a split plan or `next-label=agent-plan-review`, `phase=plan` and `flow=split`, since only a split-flow plan is handed over for review. Because the unfinished-handoff checks come before the table below, an expired finisher's `phase=plan` claim is never read as a plan that still needs writing
   - Decide what to resume from the expired claim's `phase` and `flow` (see "Reading plan comments" in [common-rules.md](common-rules.md) for which plan counts):
     | Expired claim | Plan posted after that claim? | Resume |
     |---|---|---|
     | `phase=plan`, `flow=split` | Yes | The plan was not handed over. Change the label to `agent-plan-review` and end; no approval exists yet |
     | `phase=plan`, `flow=split` | No | Plan phase again (needs `plan`) |
     | `phase=plan`, `flow=end-to-end` | Yes | Implement phase (needs `implement`) |
     | `phase=plan`, `flow=end-to-end` | No | Plan phase again (needs `plan`), then implement |
     | `phase=implement` (either flow) | — | Implement phase (needs `implement`), continuing on the existing issue branch. The implement claim itself shows that the plan was approved (split) or did not need approval (end-to-end) |
     | No claim (started before claims existed), or no claim that won (all withdrawn or unmarked) | — | If the issue has a plan, its approval is unknown: change the label to `agent-plan-review` and end. Otherwise, plan phase as the split flow (needs `plan`) |
   - Before resuming, claim the issue (see "Claiming an issue" below) with the same `flow`, and say in the claim's `--note` that the earlier run stalled and you are resuming it
3. **Implement phase** (needs `implement`): the oldest open issue labeled `agent-implement`
   → Follow [phase-implement.md](phase-implement.md)
4. **End-to-end issue** (needs `plan` and `implement`): the oldest open issue labeled `agent-ready`
   - If it has no agent-marker comment: follow [phase-plan.md](phase-plan.md), then [phase-implement.md](phase-implement.md)
   - If its last agent-marker comment (ignoring claim lifecycle comments) is a `needs-input` marker: resume from its `phase` and `step`, continuing its `pr` if one is recorded
   - Otherwise, if it has a linked open `agent-pr`: change the label to `agent-in-progress` and end the run, so that the PR phase picks it up
   - Otherwise: resume from the plan phase, reusing the latest plan comment unless my later comments ask for changes
5. **Plan phase** (needs `plan`): the oldest open issue labeled `agent-plan`
   → Follow [phase-plan.md](phase-plan.md)

If nothing matches, end without doing anything.

### Rechecking reported PRs
A final report can stop being true before I merge: a review arrives late, CI starts failing after `main` moves, or a conflict appears. A run with `pr` checks open PRs labeled `agent-pr` whose linked issue is labeled `agent-done`, by Priority and then oldest first (see "Target order").

- Retrieve the PR state according to "Verification Rules" in [common-rules.md](common-rules.md), and compare it with the final-report criteria (step 7 in [phase-pr.md](phase-pr.md))
- The PR has **regressed** if any of the following is true:
  - The latest report no longer has valid positive review evidence for the current head (including dismissal, withdrawal or deletion without a new post)
  - A check on the current head failed
  - There is unhandled feedback, or an unresolved Orca Bot thread
  - It conflicts with the base branch
  - The head SHA differs from the `head` of the latest final report (see "Markers you write" in [common-rules.md](common-rules.md)), or no final-report comment can be found (the PR changed after the report)
- Pending checks alone are not a regression. Leave the PR for a later run only if nothing else regressed
- If the PR regressed:
  1. Post a PR comment (with an agent marker) listing what no longer holds, with the retrieved evidence
  2. Change the issue label from `agent-done` to `agent-in-progress`
  3. Continue with [phase-pr.md](phase-pr.md) from step 6 in the same run, and post a new final report when the criteria hold again
- If a result cannot be retrieved, change no label. Post a PR comment saying what could not be confirmed, unless you already posted the same note for the same head SHA
- If nothing regressed, change nothing and continue with line 1 of "Choosing a target"

When resuming any issue, read the comments posted after your last agent-marker comment, ignoring claim lifecycle comments (see [common-rules.md](common-rules.md)). Only comments identified as "Me" (see "Post Markers" in [common-rules.md](common-rules.md)) count as my answers or instructions. If there is none, treat the label change itself as "continue as is".

Whenever you start working on a chosen issue, claim it first (see "Claiming an issue" below), and change its label to `agent-in-progress` only after your claim wins and is marked `claim-won` ("Claiming an issue", item 3). A run that stops between the two leaves the issue on its previous label with an active claim, which a later run handles normally once the claim expires. Because the new claim is marked won before the label changes, it is always the latest claim once the label is `agent-in-progress`, so a claim released by an earlier phase is never mistaken for an unfinished handoff.

### Claiming an issue
A claim keeps two runs from working on the same issue, and tells later runs whether the worker is still active. Plan, implement, and PR work in scheduled mode always runs under a claim, posted on the issue (for PR work, the issue the PR closes).

**The latest claim** is the claim comment with the newest creation time among those that won: marked `claim-won` or `claim-released` (see "Post Markers" in [common-rules.md](common-rules.md)). Unmarked (plain `claim`) and withdrawn claims are ignored by every rule that looks at the latest claim (stalled work, unfinished handoffs, and the flow to keep). Unmarked claims still take part in the election in item 2 until they expire.

Do every claim step with `scripts/agent-claim.sh` (Windows: through Git Bash). Each command prints one result line; act on its first word, exactly as below. If a command exits with an error, the result is unknown: write nothing more to the issue, report the error in the run's output, and end the run.

1. **Claim**: `scripts/agent-claim.sh claim {issue} --phase {plan, implement, or pr} --flow {end-to-end or split} --note "{order used, and why you chose this issue}"`
   - `lost {id}`: another run holds the issue. The script has already withdrawn your claim. Do no work on this issue; continue with the next line of "Choosing a target"
   - `won {id}`: you hold the issue. Keep `{id}`: every later command needs it. Go to item 2 before any other write
2. **Revalidate**: read the issue's labels and comments, the PR state, and (for a PR pause) every page of the timeline again, and decide the target line and the action again from that fresh state. Leave your own claim out of every claim-based condition (stalled work, unfinished handoffs, active claims of other runs), and count the claims for the cross-run "Repetition Limit" in [common-rules.md](common-rules.md). Write nothing during this item
   - If the issue no longer qualifies for the line you chose, or the action is now different: `scripts/agent-claim.sh withdraw {issue} {id}`, change nothing else, and continue with the next line of "Choosing a target"
3. **Record the win**: `scripts/agent-claim.sh won {issue} {id}`. This is your first write, before any label change, comment, commit, or other edit, including when you only finish a handoff ("Finishing a handoff" under "Stalled work")
   - `ok`: go on. If the repetition limit is reached and the action is to start or resume phase work, change the label to `agent-in-progress` as usual for the line, then pause (item 5) instead of starting the work
   - `expired`: your claim ran out during revalidation. Write nothing more and end the run
4. **Keep it alive**: `scripts/agent-claim.sh renew {issue} {id}` after each pushed plan step (in the PR phase: after each push and after each batch of review replies), before any action you expect to take more than 30 minutes, and right before posting a handoff (the PR, the plan, the pause, or the final report)
   - `ok {until}`: go on
   - `expired`: stop writing to the issue and its branch, and end the run. A later run resumes from what was pushed. Never revive an expired claim
   - If one action may take longer than 2 hours, renew right before it with `--hours {N}` (a whole number of hours, up to 24) so that the claim covers it
   - **Transfer**: when the same run continues into the next phase (end-to-end: plan, then implement), use `renew` with `--phase implement`. Do not post a second claim
5. **Hand off**: when your phase ends, post what the next step needs, then run `scripts/agent-claim.sh handoff {issue} {id} --label {label} --after {comment id}`:

   | Run ends with | Post first | `--label` | `--after` |
   |---|---|---|---|
   | PR opened (implement phase) | The PR | `agent-in-progress` | your claim's `{id}` |
   | Split-flow plan posted | The plan comment | `agent-plan-review` | the plan comment's ID |
   | Pause | The pause comment | `agent-needs-input` | the pause comment's ID |
   | Final report (PR phase) | The final report on the PR | `agent-done` | your claim's `{id}` (the report is not on the issue) |
   | PR phase, more work later | Nothing more | `agent-in-progress` | your claim's `{id}`. Add `--waited` if the run only found CI or a review still pending and wrote nothing else (no push, reply, comment, report, or label change); waiting runs do not count toward the "Repetition Limit" |
   | Finishing another run's handoff | Nothing (it is already posted) | the label it needs | that handoff comment's ID |

   - `done {label}`: the label is set and your claim is released. End the run
   - `moved {label}`: I changed the label after your revalidation. The script wrote no label and released your claim. End the run
   - `stop`: less than 30 minutes were left on your claim; nothing was written. End the run, and leave the handoff to a later run ("Unfinished handoff" under "Stalled work")
   - `unknown`: the timeline could not be read; nothing was written. Report it in the run's output and end the run
6. **PR phase**: a PR-phase run (lines 0 and 1 of "Choosing a target") claims the issue with `--phase pr` before any write to the PR or the issue, including the recheck of a reported PR, where it claims before changing the label from `agent-done`. Every PR-phase run ends with a handoff (item 5)

   **Pause or resume**: only the issue's label history tells an interrupted pause from a resume, because both leave the issue `agent-in-progress` after a `phase=pr` pause comment. Read the issue's **timeline**, every page, which lists comments and label changes in the order they happened (see "Issue timeline" in "How to retrieve results" in [common-rules.md](common-rules.md)):
   - Find the pause comment in the timeline by its comment ID (the `commented` entry with that `id`)
   - Look only at the label entries that come **after it in timeline order**. Do not compare `created_at`: it has one-second precision, and the pause comment and its label write often share the same second
   - If the timeline cannot be read completely, or the pause comment is not in it, the order cannot be established: do not resume and do not change the label. Report the ambiguity in the run's output and leave the issue as it is

   | `labeled` entries after the pause comment, in timeline order | Meaning | Action |
   |---|---|---|
   | No `agent-` label other than `agent-in-progress` | Interrupted before the label write | Finish the pause: `handoff` with `--label agent-needs-input --after {pause comment ID}` (item 5), then end |
   | `agent-needs-input`, or another `agent-` label I set, and the issue is now `agent-in-progress` | I resumed it or moved it on and back, with or without a comment | Resume from step 6, reading my comments after the pause |
   | `agent-needs-input` added and still present | Waiting for me | Not a target |

7. Lines 0 and 1 of "Choosing a target" skip a PR whose issue has an active claim (not withdrawn, not released, and `until` not yet past) from another run. It is picked up again once that claim is released or expires

### Pauses posted before the phase split
Older `needs-input` markers have only `step` and `pr`, without `phase` or `resume-label`. Those issues were all in the end-to-end flow, and I resume them with `agent-ready`. When a target's last agent-marker comment (ignoring claim lifecycle comments) is such a marker:

- Take the phase from the marker: `pr` recorded or `step` 6–7 → `pr`; `step` 3–5 → `implement`; `step` 1–2 → `plan`
- If the phase is `pr`: the PR phase handles it. A run with `pr` also treats an issue labeled `agent-ready` with such a marker as a "PR phase" target (line 1 above), and changes the label to `agent-in-progress` first
- Otherwise: handle it as an "End-to-end issue" (line 4 above), resuming from that phase and `step`
  - Older steps did not require a plan comment. If the phase is `implement` and the issue has no plan comment, first run [phase-plan.md](phase-plan.md) to record one, then continue with [phase-implement.md](phase-implement.md) in the same run. The plan must reflect work already pushed to the issue branch, if any, and say which steps are done
- New pauses always use the current marker format

### Ending each phase in scheduled mode

| Phase | Flow | End of run |
|---|---|---|
| `plan` | Split | Plan posted; label `agent-plan-review` |
| `plan` | End-to-end | Continue to `implement` in the same run |
| `implement` | Both | PR opened (label stays `agent-in-progress`) or paused; never end otherwise (see "How the phase ends" in [phase-implement.md](phase-implement.md)) |
| `pr` | Both | Handle what is available now and end the run; on the final report, label `agent-done` |

### Pausing for input
Use this both when you need a question or decision answered and when you stop early (for example, 3 failed fixes, a review that never arrives, or a plan that cannot be followed).

- Post an issue comment starting with the `needs-input` marker (see "Post Markers" in [common-rules.md](common-rules.md))
  - For a question: include the options with pros, cons, and a recommendation
  - For an early stop: describe the situation and what you need from me
  - End the comment with the line: ``To resume: reply here, then change the label to `{resume-label}`.``
- Choose `resume-label` by the phase that should pick the work up again and the flow of the issue:

| Phase to resume | End-to-end flow | Split flow |
|---|---|---|
| `plan` | `agent-ready` | `agent-plan` |
| `implement` | `agent-ready` | `agent-implement` |
| `pr` | `agent-in-progress` | `agent-in-progress` |

- The flow is given by the label this run took the issue from: `agent-ready` is end-to-end; `agent-plan` and `agent-implement` are split
  - A run that took the issue from `agent-in-progress` ("Stalled work") uses the `flow` of the latest claim (see "Claiming an issue") or the latest plan comment. If neither records a flow, use split, so that a plan approval is never skipped

- Hand off with `--label agent-needs-input --after {pause comment ID}` ("Claiming an issue", item 5) and end the run

---

If anything is unclear, do not keep deliberating. In manual mode, ask me in this session. In scheduled mode, pause under your claim ("Pausing for input" above) with the question; if you have not claimed an issue yet, end the run and say what was unclear in its output.
