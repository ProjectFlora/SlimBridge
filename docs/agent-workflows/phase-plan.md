# Phase: Plan (Steps 1–2)

Investigate the issue and write a plan concrete enough that another agent, possibly a different model in a new session, can implement it without asking. Read [common-rules.md](common-rules.md) first.

This phase changes no code and opens no PR.

## Before starting
- In scheduled mode, claim the issue first (see "Claiming an issue" in [issue-to-pr.md](issue-to-pr.md)), with `phase=plan`

## 1. Understand the issue
- Read the issue body and comments with `gh issue view {number} --comments`, and review the related code
- If an earlier plan comment exists, read it and every comment from me after it (see "Post Markers" in [common-rules.md](common-rules.md)). My comments after a plan are change requests for the next plan
- Identify the goal, the acceptance criteria, and the scope of impact
- **Workflow issues**: if the issue asks you to change the workflow rules you are following (files in `docs/agent-workflows/` or `scripts/agent-precheck.sh`):
  - Scheduled mode: check the issue's `Effort` field first. Unless it is `Very High`, do not plan it: pause ("Pausing for input" in [issue-to-pr.md](issue-to-pr.md)) and ask me to set `Effort` to `Very High` or to run it manually
  - Manual mode, or `Effort` is `Very High`: read [design-notes.md](design-notes.md) as well, and check your plan against its "Sequences to check"

## 2. Decide on the approach and post the plan
- Choosing between approaches is part of this phase. When the issue leaves the approach open or lists options, decide this way:
  - **Split flow**: choose the option you recommend and post the plan. Write the rejected options and why under "Approach". My plan review is where I accept or change the choice, so do not pause for it
  - **End-to-end flow**: choose and post the plan in the same way, unless the choice changes public API or compatibility, changes security behavior, or is hard to undo (stored data, releases). Then present the options instead
  - **Any flow**: present the options instead when the goal or the acceptance criteria are unclear or contradict each other, or when the issue or my comment says to ask me before choosing
- To present options, give the pros, cons, and your recommendation, and do not post a plan until you get an answer
  - Manual mode: ask in this session and wait for my answer
  - Scheduled mode: follow "Pausing for input" in [issue-to-pr.md](issue-to-pr.md)
- Make this call once, then act on it. Do not reopen it without new information (see "Within your reasoning" under "Repetition Limit" in [common-rules.md](common-rules.md))
- Post the plan as an issue comment, starting with `<!-- agent-workflow:plan flow={end-to-end or split} -->`, in this format:

```markdown
<!-- agent-workflow:plan flow={end-to-end or split} -->
## Plan for #{number}

### Goal
{One or two sentences}

### Acceptance criteria
- {Each condition that must be true when the work is done}

### Approach
{The chosen approach, and why. Name the options you rejected if a choice was made}

### Changes
| File | Change |
|---|---|
| `{path}` | {What changes} |

### Steps
1. {Concrete step, in implementation order}

### Tests
- {Tests to add or update, and the commands to run them}

### Effort estimate
{Very High, High, Medium, Low, or Very Low}: {one line on why, such as the number of files and steps, and the risk}

### Out of scope
- {Related problems you noticed but will not fix}
```

- Changes to the workflow rules (`docs/agent-workflows/`, `scripts/agent-precheck.sh`) are always `Very High`
- Estimate the Effort from the plan itself: about `Very Low` for a change to one file with no new tests, up to `Very High` for changes across modules, public API, or security-sensitive logic. A smaller model may implement plans estimated `Low` or `Very Low`, so keep those plans short, with exact files and steps
- If the issue already has an Effort, write the plan for that Effort (a `Low` or `Very Low` issue gets a short, exact plan). If your estimate differs, say so in the Effort estimate; do not change the field
- A plan is ready only when it has no open questions. Do not leave "TBD" or "to be decided during implementation"
- Each new plan comment replaces the previous one. The implement phase uses the latest plan (see "Reading plan comments" in [common-rules.md](common-rules.md))

## When the phase ends
- Manual mode: share the plan in this session and stop. I start the implement phase separately, or continue in this session if I asked for all phases
- Scheduled mode: see "Ending each phase in scheduled mode" in [issue-to-pr.md](issue-to-pr.md)
  - Split flow: hand off with `--label agent-plan-review --after {plan comment ID}` ("Claiming an issue", item 5, in [issue-to-pr.md](issue-to-pr.md)) and end the run
  - End-to-end flow: continue to [phase-implement.md](phase-implement.md) in the same run
