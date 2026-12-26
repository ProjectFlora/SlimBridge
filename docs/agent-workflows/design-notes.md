# Agent Workflow: Design Notes

These notes are for whoever changes the agent workflow rules. **Agents running the workflow do not read this file**: everything a run must do is in [issue-to-pr.md](issue-to-pr.md), [common-rules.md](common-rules.md), and the phase files. The notes explain why the rules are shaped the way they are, how to configure the automations, and which sequences to recheck after a change.

Keep runtime files free of rationale and worked examples. Long reasons and edge-case walkthroughs make agents re-verify them on every run, which costs context and can send smaller models into reasoning loops.

## Automations

### Example: sharing the work between models

Example: Claude takes Urgent and High work and every issue with Very High effort; a larger model takes the rest, except the implementation of Low and Very Low effort, which goes to a lighter model:

| Automation | Example prompt |
|---|---|
| Claude, Urgent and High | `Scheduled mode. Priorities: Urgent, High. Order: priority, ready, pr, implement, plan. Follow docs/agent-workflows/issue-to-pr.md.` |
| Claude, Very High effort | `Scheduled mode. Priorities: Medium, Low, none. Efforts: Very High. Follow docs/agent-workflows/issue-to-pr.md.` |
| Larger model, everything else | `Scheduled mode. Priorities: Medium, Low, none. Efforts: High, Medium, Low, Very Low, none. Implement efforts: High, Medium, none. Follow docs/agent-workflows/issue-to-pr.md.` |
| Lighter model, small implementations | `Scheduled mode. Phases: implement. Priorities: Medium, Low, none. Efforts: Low, Very Low. Follow docs/agent-workflows/issue-to-pr.md.` |

- Together, the automations must cover every combination of Priority and Effort, `none` included, on every line. A combination no automation covers is never picked up. In particular, an automation limited to `Phases: implement` cannot take end-to-end issues, so another automation must cover them with the same values

### Precheck

Set the automation's precheck to `scripts/agent-precheck.sh` with the same phases and filters as its prompt. It skips the run when there is clearly no matching work, among the issues whose Priority and Effort pass the filters: no issue to start, no agent PR in the PR phase (its linked issue labeled `agent-in-progress`, or `agent-ready` for a legacy pause; see "Pauses posted before the phase split"), no other agent PR with failing checks, conflicts, or new activity, no open reported PR, and no stalled issue.

A reported PR also starts a run because a dismissal or deleted verdict can invalidate the report without new activity.

The precheck errs toward starting the run: a run that finds nothing to do is acceptable, but a run must never be skipped while work is waiting. It checks only what is cheap to read, and leaves the full rules (handled feedback IDs, the final-report criteria) to the run. A PR in the PR phase therefore starts the run, even while it waits for CI or a review, unless another run holds an active claim on its issue (see "Claiming an issue", item 8); a claim that cannot be read never skips the run.

| Prompt | Precheck option |
|---|---|
| `Phases: plan, pr` | `--phases plan,pr` (omit for all phases) |
| `Priorities: Medium, Low, none` | `--priorities "Medium,Low,none"` |
| `Efforts: High, Medium, Low, Very Low, none` | `--efforts "High,Medium,Low,Very Low,none"` |
| `Implement efforts: High, Medium, none` | `--implement-efforts "High,Medium,none"` |

The precheck applies the filters the way "Priority and Effort filters" describes (a PR uses its linked issue's values; stalled work passes if either Effort filter matches). An option left out accepts every value, so a precheck that is broader than its prompt only starts runs that end without work, while a narrower one would leave work waiting. If the issue fields cannot be read, the precheck lets the run start, so that the run can report the problem.

## Workflow issues

An issue that changes these rules asks the agent to reason about the rules it is following at the same time. Smaller models confuse the two and loop. In scheduled mode, such issues are planned only when their `Effort` is `Very High`, which routes them to the Claude automation (see "Workflow issues" in [phase-plan.md](phase-plan.md)). A manual run is not gated. Set `Effort` to `Very High` when creating one, or run it manually.

## Claims

### The latest claim

**The latest claim** is the claim comment with the newest creation time among those that won: marked `claim-won` or `claim-released` (see "Post Markers" in [common-rules.md](common-rules.md)). A claim still marked plain `claim` never acted on the issue: either it lost and its run stopped before withdrawing, or it won and its run stopped before its first write. Such unmarked claims, and withdrawn claims, are ignored by every rule that looks at the latest claim (stalled work, unfinished handoffs, and the flow to keep), so a run that stops before acting can never hide the claim, pause, or release of a run that did act. Unmarked claims still take part in the election in item 2 until they expire, because a run that just posted its claim cannot be told apart from one that stopped; a stopped one only delays other runs, by at most 2 hours.

Runtime summary: unmarked and withdrawn claims are ignored by every rule that looks at the latest claim. A claim still marked plain `claim` never acted on the issue: either it lost and its run stopped before withdrawing, or it won and stopped before its first write, so ignoring it means a run that stops before acting can never hide the claim, pause, or release of a run that did act.

### Unfinished handoffs

- Because a label write leaves an entry after the handoff, a handoff that was already finished is never finished again, even after I resume the issue. Because my own label changes settle it too, a handoff I have already moved past is never replayed over my decision. No claim, pause, or release posted later can hide a pending one, and the finisher does not need to find or edit the claim of the run that posted it
- A finisher that stops before its label write leaves an active `claim-won` claim. Other runs lose to it until it expires; then the handoff still has no label entry after it, so the next run finishes it. A finisher that stops after the label write leaves the label already right; its claim simply expires

### Release order

- A run that stops after step 1 leaves its `claim-won` claim active until it expires; then the handoff has no label entry after it, and a later run finishes it ("Unfinished handoff" under "Stalled work"). A run that stops after step 2 leaves the label already right; its claim simply expires, and the issue is either no longer `agent-in-progress` or has an open PR, so it is not stalled work

### Label-write guard

`scripts/agent-claim.sh` implements the claim steps (claim, won, renew, withdraw, handoff), so runs do not reason through them. Its tests are in `scripts/test_agent_claim.py`. `handoff` checks the 30-minute margin before its reads and again right before the label write, and changes the label with one write that replaces `agent-in-progress` with the new label and keeps every other label, so a failed write never leaves both workflow labels. It reads the labels again right before that write, so unrelated label changes made during its reads are kept. A label change in the second between that read and the write is lost, because GitHub has no conditional label write: this race is **accepted** (the owner's decision on the claim-script PRs), like the residual race below. It applies the label-write guard below; the rule as it stood before the script, for reference:

- **Label-write guard**: a handoff label write (items 6 and 7, and "Finishing a handoff" under "Stalled work") is made only while at least 30 minutes remain before your claim's `until`, and only while I have not moved the issue on. Right before the write, read the claim, the issue's current labels, and every page of the timeline after the handoff (your own handoff comment, or the one you are finishing):
  - **Final report**: the report is a PR comment, so it has no place on the issue's timeline. For the `agent-done` write, read the timeline after your own claim comment on the issue instead (its `commented` entry, found by its comment ID). The claim comment precedes the report, and you revalidated the issue after it (item 3), so a label entry after it is one that was made during your run. Your own label write before the report, `agent-done` → `agent-in-progress` when a reported PR regressed, adds only `agent-in-progress`, which the checks below ignore. If your claim comment is not in the timeline, the order cannot be established, as below
  - If less than 30 minutes remain, do not write the label and do not renew the claim at that point: stop as above, and leave the handoff to recovery ("Unfinished handoff" under "Stalled work"). To keep the guard from stopping a normal handoff, renew `until` under item 5 before posting the handoff (the PR, the plan, the pause, or the final report)
  - If the issue is no longer labeled `agent-in-progress`, or the handoff is now settled (a `labeled` entry for an `agent-` label other than `agent-in-progress` follows it in timeline order; see "Unfinished handoff"), I changed the label after your revalidation, for example by approving a plan. Do not write the label: release your claim with `next-label` set to the `agent-` label now on the issue, and end. My label entry follows your claim comment, so this release is settled and is never finished later. If the timeline cannot be read completely, do not write the label either: leave the claim as it is and report it, as for any order that cannot be established

  - The re-read does not close every window: I can still change the label in the seconds between this read and the write, and GitHub has no conditional label write. Then the handoff label replaces my change, the issue stops on it, and I set my label again. Nothing is done twice
- The margin does not cover every delay after the check. Another run can win only after the claim expires, so a stale write lands after another run's handoff only if at least 30 minutes pass between the check and the moment GitHub applies the write. That time can be spent either before the request is sent (the run is suspended or stalls between its check and dispatching the request) or after it (the request is still in flight). Either way the request itself may then succeed in milliseconds, so a request timeout alone does not close the case. That case is the **residual race**: GitHub has no conditional label write, so a lease cannot exclude it completely. If it happens, the issue ends up on the handoff label again after I resumed it (for example, `agent-needs-input` again), which stops the work rather than duplicating it; I resume it again. This residual race is **accepted**: I chose to accept it rather than add a mechanism that prevents the stale write ("decision: 1" in [#232](https://github.com/ProjectFlora/NativeOIDC/issues/232#issuecomment-7573906118), answering [the options](https://github.com/ProjectFlora/NativeOIDC/issues/232#issuecomment-7572794140)). It needs a stall of 30 minutes or more inside the few seconds between the check and the write, and its only effect is a stop I can see and undo

### PR-phase recovery

Recovery when the run stops between these writes (other runs skip the issue until the claim expires):
- After step 1 of a pause, before step 2: the issue is still `agent-in-progress`, its last agent-marker comment (ignoring claim lifecycle comments) is the `phase=pr` pause, and no `labeled` entry for an `agent-` label other than `agent-in-progress` follows that comment in the issue's timeline order (the pause is not settled). Line 1 of "Choosing a target" treats this as an interrupted pause, never as a resume, even if I commented after the pause: claim the issue, set `agent-needs-input`, release the claim, and end

Examples: a pause comment and its `agent-needs-input` label in the same second, with the label on a later timeline page, then a label-only resume → resume; a pause comment with no `labeled` entry for an `agent-` label other than `agent-in-progress` after it on any page → interrupted, finish the pause; a pause followed by `agent-done` and then `agent-in-progress` → settled, resume from step 6; run B sees an interrupted pause and stops before claiming, run A claims, finishes the pause, and releases, I resume with the label, then B wins its claim → B revalidates (item 3), finds `agent-needs-input` added and removed after the pause, so its action changed: B withdraws its claim without writing, and a later run resumes; nobody pauses the issue again. An implement claim expires with no PR, and run C selects the issue as stalled work, posts a fresh claim, and wins → C revalidates leaving its own claim out, still sees the expired implement claim as the latest one before it, and resumes implementing on the issue branch
- After step 1 of a final report, before step 2: the issue is still `agent-in-progress`, and a later run finds the final-report criteria met and reports again; nothing is lost
- After step 2, before step 3: the label is already right; the claim simply expires

### Sequences to check

**Sequences to check** when changing these rules. In each, run A holds the issue with a won claim, and run B posts a later claim while A holds it, so B loses:
- **Withdrawn loser**: B withdraws. A pauses (pause comment, label, release). B's claim is ignored, A's release is the latest claim, and nothing resumes until I do
- **Interrupted loser**: B stops before withdrawing, so its claim stays plain `claim`. A pauses, then stops before its label write, so its claim stays `claim-won`. B's claim never won, so it is never the latest claim; and the pause has no `agent-needs-input` label entry after it in the timeline. Once A's claim and B's are no longer active, a later run finishes the pause instead of resuming any phase. The finisher takes `phase` and `flow` from the pause marker, not from A's or B's claim, and edits neither. While B's claim is active, it only makes later claimants lose
- **Interrupted winner**: a run wins, then stops before marking `claim-won`. It wrote nothing, its claim is ignored like a loser's, and the issue keeps its previous label for a later run
- **Interrupted finisher (pause)**: run C, finishing A's unfinished pause, marks its claim `claim-won`, then stops before the label write. Other runs lose to C's active claim. Once it expires, the pause still has no `agent-needs-input` label entry after it, so the next run finishes the pause again
- **Late finisher**: C stalls before its label write and its claim expires. D finishes the pause (label, release), and I resume the issue. C comes back and applies the label-write guard before the label write (item 4), finds less than 30 minutes left (or `until` passed), and stops, so the issue is not paused again. Any run that selects the issue later sees the `agent-needs-input` entry after the pause and does not finish it again
- **Stall after the guard**: C passes the guard with at least 30 minutes left and stalls before its label write lands, either before it sends the request or while the request is in flight. D can claim only after C's claim expires, so C's write is either applied before D acts (D then sees the label entry after the pause and does not finish it again) or is applied at least 30 minutes after C's check. Only the latter can put the issue back on `agent-needs-input` after D finished the pause and I resumed it: the accepted residual race of item 4
- **Interrupted finisher (plan review)**: a split-flow run posts its plan and stops before the label write. C marks its own claim `claim-won` with `phase=plan` and `flow=split`, and stops before the label write too. Once C's claim expires, the plan still has no `agent-plan-review` entry after it; the unfinished-handoff checks come before the expired-claim table, so the next run sets `agent-plan-review` instead of planning again
- **Superseded release**: an older run released with `next-label=agent-plan-review` (written before its label, under the earlier order) and stopped before the label write. I approve the plan anyway by setting `agent-implement`. An implement run claims, marks `claim-won`, sets `agent-in-progress`, and expires without a PR. My `agent-implement` entry follows the old release's claim comment, so that release is settled; the unfinished-handoff checks do not send the issue back for review, and the expired implement claim resumes implementation. The same holds for a pause or a split plan that I resumed or approved without its handoff label ever being written
- **Approval during finishing**: C revalidates an unfinished split-plan handoff, marks its claim `claim-won`, and is about to set `agent-plan-review`. Before its write, I approve the plan by setting `agent-implement`. C's label-write guard (item 4) re-reads the labels and the timeline, finds the issue no longer `agent-in-progress` and the plan settled by my `agent-implement` entry, so C does not write the label and releases with `next-label=agent-implement`. The implement phase picks the issue up. Only an approval in the seconds between C's re-read and its write can still be replaced, as item 4 notes
- **Change during a final report**: a PR-phase run E claims the issue, posts its final report on the PR, and is about to set `agent-done`. Before its write, I pause the issue by setting `agent-needs-input`. The report is not on the issue's timeline, so E's label-write guard (item 4) reads the timeline after E's claim comment, finds the issue no longer `agent-in-progress` and a `labeled` entry for `agent-needs-input` after the claim, so E does not write the label and releases with `next-label=agent-needs-input`. If nothing changed, E finds no such entry and sets `agent-done` as usual
- **Superseded PR pause**: a PR-phase run posts a pause on an issue with an open PR and stops before its label write. I move the issue to another state (for example `agent-done`) and later back to `agent-in-progress` to ask for more PR work. The `agent-done` entry follows the pause, so the pause is settled: line 1 of "Choosing a target" resumes the PR phase from step 6 instead of finishing the pause, and the label-write guard is never reached. A rule that looked only for `agent-needs-input` would keep classifying the pause as interrupted, while the guard would refuse to write it, so no run would ever reach step 6
