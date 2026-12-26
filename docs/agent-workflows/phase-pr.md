# Phase: PR (Steps 6–7)

Handle CI results and review feedback on an agent PR until it is ready to merge, then report. Read [common-rules.md](common-rules.md) first.

## Before starting
- Read the PR, its linked issue, and the latest plan on the issue (see "Reading plan comments" in [common-rules.md](common-rules.md)), if there is one
- Retrieve the PR state according to "Verification Rules" in [common-rules.md](common-rules.md)
- When pausing for input in this phase (scheduled mode), use `phase=pr`, the PR number, and `resume-label=agent-in-progress`
- Scheduled mode: claim the issue with `phase=pr` before any write to the PR or the issue, keep the claim alive after each push and each batch of review replies, and hand off when the run ends (see "Claiming an issue" in [issue-to-pr.md](issue-to-pr.md), items 4–6). If another run holds an active claim on the issue, leave the PR alone

## 6. Handle CI and reviews
- Retrieve CI results and feedback according to "Verification Rules" in [common-rules.md](common-rules.md)
- If CI fails: identify the cause and fix it
- For each unhandled comment from me (see "Post Markers" in [common-rules.md](common-rules.md)), regardless of when it was posted:
  - Treat it as an instruction and follow it. If the intent is unclear, ask me (in scheduled mode, follow "Pausing for input" in [issue-to-pr.md](issue-to-pr.md))
  - Reply with what you changed, including the `Handled:` line. Resolve inline threads after replying, following "Before resolving a thread" in "Post Markers" in [common-rules.md](common-rules.md). For a review body or top-level PR comment, post the reply as a PR comment
- For each unhandled comment from Copilot or Orca Bot, regardless of when it was posted:
  - Do not accept it blindly; judge whether it is valid (reviewers are AI and may be wrong or excessive)
  - Valid: fix it and reply with what you changed. Resolve inline threads after replying, following "Before resolving a thread" in "Post Markers" in [common-rules.md](common-rules.md)
  - Not valid: do not change the code; reply with your reasoning. Leave inline threads unresolved (see the table in "Post Markers" in [common-rules.md](common-rules.md))
  - In every reply, include the `Handled:` line. For a review body or top-level PR comment, post the reply as a PR comment
  - Unsure: do not change the code; consult me
  - Copilot and Orca Bot contradict each other: do not change the code; consult me
  - If Orca Bot rejects your reasoning in the same thread twice, stop arguing and consult me
- After pushing fixes or replying, wait for re-review according to "Review Waiting Rules" below
- If fixing the same cause fails 3 times, stop and report the situation
  - Scheduled mode: follow "Pausing for input" in [issue-to-pr.md](issue-to-pr.md)

## Positive review on the current head

Read every page of reviews and top-level PR comments for this PR. Verify the GitHub author before reading markers (see [common-rules.md](common-rules.md)). Either of these decisions qualifies:

- **Orca Bot**: a submitted `COMMENTED` or `APPROVED` review or a top-level PR comment by `saitomarch` starting with the exact first line `<!-- orca-bot -->`. Require Orca's own explicit verdict `Review OK`, either on its own line after the optional `🤖 **Orca Bot review**` heading or with the reviewed SHA on the verdict line. Markdown emphasis around the verdict is fine. Ignore quotations, examples, inline replies and mere mentions. For a review, require `commit_id` equal to the full PR head SHA. A top-level comment has no review commit field, so it must explicitly identify the reviewed commit by that full SHA in its body or commit link. Never infer it from timing, the branch or the absence of later pushes.
- **Copilot**: a submitted GitHub review by `copilot-pull-request-reviewer[bot]` (REST login) with `state=APPROVED` and `commit_id` equal to the full PR head SHA. Comments, summaries, quota notices and reviews in any other state do not qualify.

Use the current records and check later decisions from the same reviewer across both sources. Reject deleted, edited-away, dismissed, withdrawn or superseded approvals, including a later request for changes. Never fall back to an earlier approval after a reversal. If authorship, verdict, ordering or commit association is ambiguous or contradictory, that decision cannot qualify. Re-evaluate after every push. Keep handling feedback from both reviewers in step 6 even when neither qualifies.

## 7. Final report (do not merge)
When all of the following are true, report without merging and end the work. Each condition must be confirmed with results you actually retrieved (see "Verification Rules" in [common-rules.md](common-rules.md)). If any condition could not be confirmed, it is not met.
- All CI checks pass on the current PR head
- At least one [positive review on the current head](#positive-review-on-the-current-head) is still valid
- Every feedback comment is handled (its ID is listed on a `Handled:` line), including comments in resolved threads
- No unresolved inline threads remain, except Copilot threads whose latest comment is your "not fixed" reasoning
  - An unresolved Orca Bot thread always blocks the final report, even if you replied. Wait for Orca Bot to resolve it or reply
- No conflicts with the base branch (resolve them if there are any)

Report contents:
- Summary of the changes
- PR URL
- Feedback you did not apply, and why
  - List unresolved Copilot threads separately with their links, as "Needs your decision before merging"
- Points you were unsure about, and remaining issues
- Evidence, copied from the actual command output and retrieved right before reporting:
  - PR head SHA
  - Every check run name and its conclusion for that SHA
  - The qualifying review or PR comment type, ID, author login, exact verdict (Orca marker and verdict line or Copilot state), and reviewed SHA with its source (`commit_id` or the explicit comment excerpt)
  - Number of unresolved threads and of unhandled feedback comments (must be 0, except the listed Copilot threads)

A report without this evidence, or with evidence for an older SHA, is not a valid final report.

Where to report:
- Manual mode: in this session
- Scheduled mode, in this order:
  1. Post the report as a PR comment starting with the final-report marker (see "Markers you write" in [common-rules.md](common-rules.md))
  2. Immediately before setting `agent-done`, re-read the head and all step 7 conditions, including the cited decision and any new feedback. If the evidence no longer holds, post an agent-marker correction, keep `agent-in-progress` and return to step 6. If verification fails, follow the Verification Rules and do not mark done
  3. Run `scripts/agent-claim.sh handoff {issue} {claim id} --label agent-done --after {claim id}` ("Claiming an issue", item 5, in [issue-to-pr.md](issue-to-pr.md))

  A run that stops before step 3 leaves the label `agent-in-progress`, so a later run checks everything again. Reported PRs are rechecked even without new posts

---

## Review Waiting Rules

Copilot usually reviews within minutes of PR creation. Check **this repository's** current Orca Bot schedule for the next configured review. If you cannot determine the next run, follow the rules below for an unknown schedule. Orca also checks replies on its unresolved threads during its run, even without a push.

A Copilot `COMMENTED` review can cause Orca to skip its full review even though Copilot did not approve. If neither decision qualifies and Orca may skip the head, **request a targeted manual Orca review** through the person running the workflow. Give the PR URL and full current head SHA and ask for a full review with an explicit verdict on that commit. The request itself never satisfies step 7.

### Waiting in manual mode
1. After opening the PR or pushing, allow up to 15 minutes for Copilot. If a non-approving review may trigger the skip above, request the targeted review as soon as you know
2. If a verdict is still needed, wait until 30 minutes after this repository's next scheduled Orca review or follow the targeted manual review through completion. If the schedule is unknown or the run skips this PR, request a targeted review. After replying with "not fixed" reasoning, use the same timing for a run that can see the reply, or request a targeted thread recheck
3. Throughout the wait, handle feedback and CI failures as they arrive. Restart for each new head. As soon as either reviewer qualifies, check all of step 7, including unresolved threads
4. If the applicable review window ends without a qualifying verdict or required thread response, or a needed manual review cannot be arranged, report the blocker to me without a final report or `agent-done`

### Re-review (after pushing)
- Copilot: if no re-review of the latest SHA arrives automatically, re-request it
- Orca Bot: apply the same schedule and skip rules to the new head

### Waiting in scheduled mode
- Do not wait. Handle available CI results and feedback. If a targeted review is needed, record the request once per head in the run summary for the operator, then end the run
- The next run picks up where you left off (see "Choosing a target" in [issue-to-pr.md](issue-to-pr.md))
