#!/usr/bin/env bash
# Precheck for Orca automations that follow docs/agent-workflows/issue-to-pr.md.
#
# Exits 0 when the scheduled run may have work, and non-zero to let Orca skip
# the run. Pass the same phases and filters as the automation prompt:
#
#   scripts/agent-precheck.sh [--phases plan,implement,pr]
#     [--priorities "Urgent,High"] [--efforts "Very High"]
#     [--implement-efforts "High,Medium,none"]
#
# Filter values are the issue field option names (for example "Very High"),
# or "none" for an unset field; omitted filters accept every value. The check
# stays broad: when in doubt (for example, the issue fields cannot be read) it
# lets the run start, and the agent decides with the workflow rules.
#
# A run that starts and finds nothing to do is acceptable; a run skipped while
# work is waiting is not. The precheck only skips what is clearly idle, and it
# does not try to apply every rule of the workflow (handled feedback IDs, the
# full final-report criteria): the run does that.

set -uo pipefail

phases="plan,implement,pr"
priorities=""
efforts=""
implement_efforts=""
while [ $# -gt 0 ]; do
  case "$1" in
    --phases) phases="${2:-}"; shift 2 ;;
    --phases=*) phases="${1#*=}"; shift ;;
    --priorities) priorities="${2:-}"; shift 2 ;;
    --priorities=*) priorities="${1#*=}"; shift ;;
    --efforts) efforts="${2:-}"; shift 2 ;;
    --efforts=*) efforts="${1#*=}"; shift ;;
    --implement-efforts) implement_efforts="${2:-}"; shift 2 ;;
    --implement-efforts=*) implement_efforts="${1#*=}"; shift ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "precheck: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -z "$implement_efforts" ] && implement_efforts="$efforts"

has_phase() {
  case ",$phases," in
    *",$1,"*) return 0 ;;
    *) return 1 ;;
  esac
}

# in_list "Very High" "High, Very High" -> success. An empty list accepts all.
in_list() {
  local value="$1" list="$2" item
  local -a items
  [ -z "$list" ] && return 0
  IFS=',' read -r -a items <<< "$list"
  for item in "${items[@]}"; do
    item="$(echo "$item" | sed 's/^ *//; s/ *$//')"
    [ "$item" = "$value" ] && return 0
  done
  return 1
}

work_found() {
  echo "precheck: work found: $1"
  exit 0
}

if ! gh auth status >/dev/null 2>&1; then
  echo "precheck: gh is not authenticated; skipping the run" >&2
  exit 1
fi

repo="$(gh repo view --json nameWithOwner --jq .nameWithOwner)" || {
  echo "precheck: could not resolve the repository; skipping the run" >&2
  exit 1
}

# Agent posts need both the agent's account and the marker ("Telling
# posters apart" in common-rules.md). The agent posts as the gh account.
agent_login="$(gh api user --jq .login 2>/dev/null)"
if ! [[ "$agent_login" =~ ^[A-Za-z0-9-]+$ ]]; then
  work_found "the gh account name could not be read; the run will report it"
fi
is_agent="((.user.login // \"\") == \"$agent_login\" and ((.body // \"\") | startswith(\"<!-- agent-workflow\")))"
# Agent posts that end what came before. Claim lifecycle comments (claim,
# claim-withdrawn, claim-released) are bookkeeping and never mark earlier
# feedback as seen ("Claim lifecycle comments" in common-rules.md).
is_agent_post="($is_agent and ((.body // \"\") | startswith(\"<!-- agent-workflow:claim\") | not))"

filters_set=0
[ -n "$priorities$efforts$implement_efforts" ] && filters_set=1

# Prints "Priority|Effort" for an issue, "none" for unset fields.
issue_values() {
  gh api -H 'X-GitHub-Api-Version: 2026-03-10' \
    "repos/$repo/issues/$1/issue-field-values" \
    --jq '(map(select(.issue_field_name == "Priority"))[0].single_select_option.name // "none")
      + "|" + (map(select(.issue_field_name == "Effort"))[0].single_select_option.name // "none")'
}

# candidate <issue number> <effort filter: efforts|implement|either> <reason>
# Reports work when the issue matches the filters. If the fields cannot be
# read, it lets the run start so that the agent can report the problem.
candidate() {
  local number="$1" kind="$2" reason="$3" values priority effort
  if [ "$filters_set" -eq 0 ]; then
    work_found "$reason"
  fi
  if ! values="$(issue_values "$number" 2>/dev/null)"; then
    work_found "$reason (issue fields of #$number could not be read; the run will report it)"
  fi
  priority="${values%%|*}"
  effort="${values#*|}"
  in_list "$priority" "$priorities" || return 0
  case "$kind" in
    efforts) in_list "$effort" "$efforts" || return 0 ;;
    implement) in_list "$effort" "$implement_efforts" || return 0 ;;
    either) in_list "$effort" "$efforts" || in_list "$effort" "$implement_efforts" || return 0 ;;
  esac
  work_found "$reason (Priority $priority, Effort $effort)"
}

# Lists stop at list_limit items. A list that reaches it prints "CAPPED"
# instead, and the run starts: the items past the limit cannot be checked.
list_limit=100
capped() {
  [ "$1" = CAPPED ] && work_found "$2 reached the list limit ($list_limit); the run will check the rest"
}

# Open issues with a label. A list that cannot be read starts the run, so
# that a failed read cannot hide waiting work.
list_issues() {
  issues="$(gh issue list -R "$repo" --state open --label "$1" --limit "$list_limit" \
    --json number --jq "if length >= $list_limit then \"CAPPED\" else .[].number end")" ||
    work_found "the open $1 issues could not be read; the run will report it"
  capped "$issues" "the open $1 issues"
}

# Issues waiting to be started or resumed.
if has_phase plan; then
  list_issues agent-plan
  for number in $issues; do
    candidate "$number" efforts "agent-plan issue #$number"
  done
fi
if has_phase implement; then
  list_issues agent-implement
  for number in $issues; do
    candidate "$number" implement "agent-implement issue #$number"
  done
fi
if has_phase plan && has_phase implement; then
  list_issues agent-ready
  for number in $issues; do
    candidate "$number" efforts "agent-ready issue #$number"
  done
fi

# Open agent PRs with the issue each one closes.
# Without it, the PR loops would be skipped and issues with a PR could look
# stalled, so a failed read starts the run.
if ! prs="$(gh pr list -R "$repo" --state open --label agent-pr --limit "$list_limit" \
  --json number,mergeable,closingIssuesReferences \
  --jq "if length >= $list_limit then \"CAPPED\" else"' .[] | "\(.number) \(.mergeable) \(.closingIssuesReferences[0].number // "")" end')"; then
  work_found "the open agent PRs could not be read; the run will report it"
fi
capped "$prs" "the open agent PRs"
pr_issues="$(awk '{ if ($3 != "") print $3 }' <<< "$prs")"
# Issues whose PR the PR scan skipped for an active claim: another run is
# working on them, so the issue-reply scan below leaves them to that run too.
claimed_pr_issues=""

# newest <path> <time field> <agent: true|false>: the newest time of agent
# posts other than claim lifecycle comments (true) or of posts that are not
# from the agent (false) across every page of a list.
# --paginate applies the filter per page, so take the maximum of the pages.
# Fails when any page cannot be read (pipefail keeps gh's status).
newest() {
  gh api --paginate "repos/$repo/$1?per_page=100" \
    --jq "[.[] | select(if $3 then $is_agent_post else ($is_agent | not) end) | .$2] | max // empty" | sort | tail -n 1
}

# Newest agent post (true) or other post (false) on a PR: issue comments,
# review comments, and reviews. Fails when any of them cannot be read.
newest_post() {
  local number="$1" agent="$2" issue_comments review_comments reviews
  issue_comments="$(newest "issues/$number/comments" created_at "$agent")" || return 1
  review_comments="$(newest "pulls/$number/comments" created_at "$agent")" || return 1
  reviews="$(newest "pulls/$number/reviews" submitted_at "$agent")" || return 1
  printf '%s\n' "$issue_comments" "$review_comments" "$reviews" | sort | tail -n 1
}

# Prints one line per unresolved review thread that Orca Bot opened (agent
# account, orca-bot marker) on a PR, across every page. Fails on a read error.
orca_open_threads() {
  gh api graphql --paginate -F owner="${repo%%/*}" -F name="${repo#*/}" -F number="$1" \
    -f query='query($owner: String!, $name: String!, $number: Int!, $endCursor: String) {
      repository(owner: $owner, name: $name) { pullRequest(number: $number) {
        reviewThreads(first: 100, after: $endCursor) {
          nodes { isResolved comments(first: 1) { nodes { author { login } body } } }
          pageInfo { hasNextPage endCursor } } } } }' \
    --jq ".data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved | not)
      | select(.comments.nodes[0] | (.author.login // \"\") == \"$agent_login\"
        and ((.body // \"\") | startswith(\"<!-- orca-bot -->\"))) | \"open\""
}

# active_claim <issue>: succeeds when the latest claim on the issue (agent
# post, not withdrawn) is neither released nor expired, so another run is
# working on it ("Claiming an issue" in issue-to-pr.md). Any read failure
# or unreadable claim counts as no claim, so that it never skips the run.
active_claim() {
  local issue="$1" claims latest until now
  [ -z "$issue" ] && return 1
  claims="$(gh api --paginate "repos/$repo/issues/$issue/comments?per_page=100" \
    --jq ".[] | select($is_agent)"' | select(.body | startswith("<!-- agent-workflow:claim"))
      | select(.body | startswith("<!-- agent-workflow:claim-withdrawn") | not)
      | "\(.created_at) \(.body | split("\n")[0])"' 2>/dev/null)" || return 1
  latest="$(sort <<< "$claims" | tail -n 1)"
  [ -z "$latest" ] && return 1
  case "$latest" in
    *"agent-workflow:claim-released"*) return 1 ;;
  esac
  until="$(sed -n 's/.* until=\([0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z\).*/\1/p' <<< "$latest")"
  [ -z "$until" ] && return 1
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  [[ "$until" > "$now" ]]
}

# The PR filters use the linked issue; a PR without one cannot be filtered.
pr_candidate() {
  local pr="$1" issue="$2" reason="$3"
  if [ -z "$issue" ]; then
    work_found "$reason (no linked issue to filter on)"
  fi
  candidate "$issue" efforts "$reason"
}

if has_phase pr && [ -n "$prs" ]; then
  while read -r number mergeable issue; do
    [ -z "$number" ] && continue
    # Another run holds the issue: leave the PR to it ("Claiming an issue",
    # item 8). It comes back once the claim is released or expires.
    if active_claim "$issue"; then
      echo "precheck: PR #$number skipped: issue #$issue has an active claim"
      claimed_pr_issues="$claimed_pr_issues $issue"
      continue
    fi
    # A PR whose issue is agent-in-progress is in the PR phase: CI, feedback,
    # a resumed pause, or the final report may need the run, and telling
    # which one applies takes the full workflow rules. Always start the run
    # for it; a run that finds nothing to do is acceptable. agent-ready
    # counts too: a PR-only run takes over a legacy PR-phase pause resumed
    # with that label ("Pauses posted before the phase split" in
    # issue-to-pr.md), and the run decides whether the marker applies.
    issue_labels=""
    if [ -n "$issue" ]; then
      if ! issue_labels="$(gh api "repos/$repo/issues/$issue" \
        --jq '[.labels[].name] | join(",")' 2>/dev/null)"; then
        pr_candidate "$number" "$issue" "PR #$number: the labels of issue #$issue could not be read"
        continue
      fi
      case ",$issue_labels," in
        *,agent-in-progress,*|*,agent-ready,*)
          pr_candidate "$number" "$issue" "PR #$number may be in the PR phase (issue #$issue: $issue_labels)"
          continue
          ;;
      esac
    fi
    if [ "$mergeable" = "CONFLICTING" ]; then
      pr_candidate "$number" "$issue" "PR #$number conflicts with the base branch"
      continue
    fi
    # gh pr checks exits 0 when every check passed and 8 while some are
    # pending, which is not a regression. Any other status is a failed check
    # or a failed lookup (for example, 4 when authentication is required),
    # and either one wakes the run.
    gh pr checks "$number" -R "$repo" >/dev/null 2>&1
    checks_status=$?
    if [ "$checks_status" -ne 0 ] && [ "$checks_status" -ne 8 ]; then
      pr_candidate "$number" "$issue" "PR #$number has failing checks, or its checks could not be read (gh pr checks exit $checks_status)"
      continue
    fi
    # An incomplete read could hide feedback, so it wakes the run.
    if ! last_agent="$(newest_post "$number" true)" ||
      ! last_other="$(newest_post "$number" false)"; then
      pr_candidate "$number" "$issue" "PR #$number: the activity could not be read"
      continue
    fi
    if [ -n "$last_other" ] && [[ "$last_other" > "$last_agent" ]]; then
      pr_candidate "$number" "$issue" "PR #$number has activity after the last agent post"
      continue
    fi
    # A reported PR (agent-done) also regresses without a new post
    # ("Rechecking reported PRs" in issue-to-pr.md): its head changed after
    # the final report, or an Orca Bot thread was reopened. A lookup that
    # fails wakes the run, so that a broken call cannot skip the recheck.
    case ",$issue_labels," in
      *,agent-done,*) ;;
      *) continue ;;
    esac
    head_sha="$(gh api "repos/$repo/pulls/$number" --jq '.head.sha' 2>/dev/null)"
    if ! [[ "$head_sha" =~ ^[0-9a-f]{40}$ ]]; then
      pr_candidate "$number" "$issue" "PR #$number: the head SHA could not be read"
      continue
    fi
    # One "created_at head" line per final report (common-rules.md), across
    # all pages; the newest one is the latest final report.
    if ! reports="$(gh api --paginate "repos/$repo/issues/$number/comments?per_page=100" \
      --jq ".[] | select($is_agent)"' | select(.body | startswith("<!-- agent-workflow:final-report "))
        | "\(.created_at) \((.body | capture("^<!-- agent-workflow:final-report head=(?<h>[0-9a-f]{40}) -->") | .h) // "unreadable")"' \
      2>/dev/null)"; then
      pr_candidate "$number" "$issue" "PR #$number: the comments could not be read to recheck the report"
      continue
    fi
    latest_report="$(sort <<< "$reports" | tail -n 1)"
    report_time="$(awk '{ print $1 }' <<< "$latest_report")"
    reported_head="$(awk '{ print $2 }' <<< "$latest_report")"
    if [ "$reported_head" != "$head_sha" ]; then
      pr_candidate "$number" "$issue" "PR #$number: the head $head_sha differs from the latest final report (${reported_head:-none found})"
      continue
    fi
    # Feedback that arrived after the report may still be unhandled even when
    # a later agent post (such as a "could not confirm" note) hides it from
    # the activity check above; the run checks the Handled: lines. A post in
    # the same second as the report counts too (timestamps have 1 s steps).
    if [ -n "$last_other" ] && ! [[ "$last_other" < "$report_time" ]]; then
      pr_candidate "$number" "$issue" "PR #$number has a post at or after its latest final report"
      continue
    fi
    if ! orca_threads="$(orca_open_threads "$number")"; then
      pr_candidate "$number" "$issue" "PR #$number: the review threads could not be read"
      continue
    fi
    if [ -n "$orca_threads" ]; then
      pr_candidate "$number" "$issue" "PR #$number was reported, but has an unresolved Orca Bot thread"
    fi
  done <<< "$prs"
fi

# Answers on the issues of PRs in progress (for example, after a PR-phase
# pause): a comment on the issue newer than the last agent comment there.
# Issues the PR scan skipped for an active claim are left to the run that
# holds the claim ("Claiming an issue", item 8 in issue-to-pr.md): a claim
# that cannot be read counts as no claim, so a failed read still wakes the
# run.
if has_phase pr && [ -n "$pr_issues" ]; then
  for number in $pr_issues; do
    # Skip issues the PR scan already skipped for an active claim, so the
    # issue-reply scan does not start a second run for the same issue. A
    # claim that cannot be read is not collected there and still wakes the
    # run.
    case " $claimed_pr_issues " in
      *" $number "*) continue ;;
    esac
    if ! last_agent="$(newest "issues/$number/comments" created_at true)" ||
      ! last_other="$(newest "issues/$number/comments" created_at false)"; then
      candidate "$number" efforts "issue #$number: the comments could not be read"
      continue
    fi
    if [ -n "$last_other" ] && [[ "$last_other" > "$last_agent" ]]; then
      candidate "$number" efforts "issue #$number has a comment after the last agent comment"
    fi
  done
fi

# Stalled work: agent-in-progress issues without an open agent PR and without
# updates for 2 hours. It may resume the plan or the implement phase, so
# either Effort filter may apply.
if has_phase plan || has_phase implement; then
  if ! stalled="$(gh issue list -R "$repo" --state open --label agent-in-progress --limit "$list_limit" \
    --json number,updatedAt \
    --jq "if length >= $list_limit then \"CAPPED\" else"' .[] | select((now - (.updatedAt | fromdateiso8601)) > 7200) | .number end')"; then
    work_found "the open agent-in-progress issues could not be read; the run will report it"
  fi
  capped "$stalled" "the open agent-in-progress issues"
  for number in $stalled; do
    if ! grep -qx "$number" <<< "$pr_issues"; then
      candidate "$number" either "issue #$number looks stalled"
    fi
  done
fi

echo "precheck: no work for phases $phases and the given filters; skipping the run"
exit 1
