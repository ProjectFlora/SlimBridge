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

# Open issues with a label. A list that cannot be read starts the run, so
# that a failed read cannot hide waiting work.
list_issues() {
  issues="$(gh issue list -R "$repo" --state open --label "$1" --limit 100 \
    --json number --jq '.[].number')" ||
    work_found "the open $1 issues could not be read; the run will report it"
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
if ! prs="$(gh pr list -R "$repo" --state open --label agent-pr --limit 100 \
  --json number,mergeable,closingIssuesReferences \
  --jq '.[] | "\(.number) \(.mergeable) \(.closingIssuesReferences[0].number // "")"')"; then
  work_found "the open agent PRs could not be read; the run will report it"
fi
pr_issues="$(awk '{ if ($3 != "") print $3 }' <<< "$prs")"

# newest <path> <time field> <agent: true|false>: the newest time of agent
# posts (true) or of other posts (false) across every page of a list.
# --paginate applies the filter per page, so take the maximum of the pages.
# Fails when any page cannot be read (pipefail keeps gh's status).
newest() {
  gh api --paginate "repos/$repo/$1?per_page=100" \
    --jq "[.[] | select($is_agent == $3) | .$2] | max // empty" | sort | tail -n 1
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
    if [ "$mergeable" = "CONFLICTING" ]; then
      pr_candidate "$number" "$issue" "PR #$number conflicts with the base branch"
      continue
    fi
    # 0: all passed, 1: a check failed (or the read failed), 8: pending.
    gh pr checks "$number" -R "$repo" >/dev/null 2>&1
    checks_status=$?
    if [ "$checks_status" -eq 1 ]; then
      pr_candidate "$number" "$issue" "PR #$number has failing checks"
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
    # The final report may be due even when the agent's own reply is the
    # newest post: after the last feedback is handled and the thread is
    # resolved, the PR can meet step 7 in phase-pr.md (green checks, a
    # submitted review on the current head, nothing unhandled) while the
    # activity check above stays silent, and the run would never report it.
    # Wake the run for a matching in-progress issue; the PR phase verifies
    # the full criteria and either reports or keeps working.
    # A reported PR (agent-done) regresses when its head changes after the
    # final report ("Rechecking reported PRs" in issue-to-pr.md), even with
    # no new post. Compare the head recorded by the latest final-report
    # marker (common-rules.md) with the current head, and wake the run when
    # they differ or no report can be found.
    # A lookup that fails also wakes the run, so that a broken call cannot
    # silently skip the work.
    if [ -n "$issue" ]; then
      if ! issue_labels="$(gh api "repos/$repo/issues/$issue" \
        --jq '[.labels[].name] | join(",")' 2>/dev/null)"; then
        pr_candidate "$number" "$issue" "PR #$number: the labels of issue #$issue could not be read"
        continue
      fi
      case ",$issue_labels," in
        *,agent-in-progress,*|*,agent-done,*) ;;
        *) continue ;;
      esac
      # Resuming a PR-phase pause: I may set the label back to
      # agent-in-progress without a comment ("continue as is"), so the pause
      # marker stays the newest agent post on the issue and the activity
      # check stays silent. Wake the run while that marker is the latest
      # agent post on the issue and newer than the agent's last post on the
      # PR (once the resumed run posts on the PR, this stops).
      case ",$issue_labels," in
        *,agent-in-progress,*)
          if ! last_marker="$(gh api --paginate "repos/$repo/issues/$issue/comments?per_page=100" \
            --jq "[.[] | select($is_agent)] | max_by(.created_at) // empty
              | \"\\(.created_at) \\(.body | split(\"\\n\")[0])\"" 2>/dev/null)"; then
            pr_candidate "$number" "$issue" "PR #$number: the comments of issue #$issue could not be read"
            continue
          fi
          last_marker="$(sort <<< "$last_marker" | tail -n 1)"
          marker_time="${last_marker%% *}"
          case "${last_marker#* }" in
            "<!-- agent-workflow:needs-input"*" phase=pr "*|"<!-- agent-workflow:needs-input"*" pr=$number "*)
              if [[ "$marker_time" > "$last_agent" ]]; then
                pr_candidate "$number" "$issue" "PR #$number: issue #$issue was set back to agent-in-progress after a PR-phase pause"
                continue
              fi
              ;;
          esac
          ;;
      esac
      head_sha="$(gh api "repos/$repo/pulls/$number" --jq '.head.sha' 2>/dev/null)"
      if ! [[ "$head_sha" =~ ^[0-9a-f]{40}$ ]]; then
        pr_candidate "$number" "$issue" "PR #$number: the head SHA could not be read"
        continue
      fi
      # gh api --jq takes only the filter, so the SHA (checked to be hex
      # above) goes into the review filter below. --paginate applies each
      # filter to every page.
      case ",$issue_labels," in
        *,agent-done,*)
          # One "created_at head" line per final report, across all pages.
          if ! reports="$(gh api --paginate "repos/$repo/issues/$number/comments?per_page=100" \
            --jq ".[] | select($is_agent)"' | select(.body | startswith("<!-- agent-workflow:final-report "))
              | "\(.created_at) \((.body | capture("^<!-- agent-workflow:final-report head=(?<h>[0-9a-f]{40}) -->") | .h) // "unreadable")"' \
            2>/dev/null)"; then
            pr_candidate "$number" "$issue" "PR #$number: the comments could not be read to recheck the report"
            continue
          fi
          reported_head="$(sort <<< "$reports" | tail -n 1 | awk '{ print $2 }')"
          if [ "$reported_head" != "$head_sha" ]; then
            pr_candidate "$number" "$issue" "PR #$number: the head $head_sha differs from the latest final report (${reported_head:-none found})"
            continue
          fi
          # An unresolved Orca Bot thread is a regression too, and reopening
          # a thread adds no post for the activity check to see.
          if ! orca_threads="$(orca_open_threads "$number")"; then
            pr_candidate "$number" "$issue" "PR #$number: the review threads could not be read"
            continue
          fi
          if [ -n "$orca_threads" ]; then
            pr_candidate "$number" "$issue" "PR #$number was reported, but has an unresolved Orca Bot thread"
          fi
          ;;
        *)
          # Step 7 needs passing checks and a review from Copilot or Orca
          # Bot (agent account plus orca-bot marker) on the current head.
          # Until both hold there is nothing to report; new feedback still
          # wakes the run through the activity check above.
          [ "$checks_status" -eq 0 ] || continue
          if ! review_ids="$(gh api --paginate "repos/$repo/pulls/$number/reviews?per_page=100" \
            --jq ".[] | select(.commit_id == \"$head_sha\" and .state != \"PENDING\" and .state != \"DISMISSED\")
              | select((.user.type == \"Bot\" and (.user.login | ascii_downcase | startswith(\"copilot\")))
                or (.user.login == \"$agent_login\" and ((.body // \"\") | startswith(\"<!-- orca-bot -->\")))) | .id" \
            2>/dev/null)"; then
            pr_candidate "$number" "$issue" "PR #$number: the reviews could not be read"
            continue
          fi
          if [ -n "$review_ids" ]; then
            pr_candidate "$number" "$issue" "PR #$number may be ready for the final report (checks passed and a reviewer reviewed the current head)"
          fi
          ;;
      esac
    fi
  done <<< "$prs"
fi

# Answers on the issues of PRs in progress (for example, after a PR-phase
# pause): a comment on the issue newer than the last agent comment there.
if has_phase pr && [ -n "$pr_issues" ]; then
  for number in $pr_issues; do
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
  if ! stalled="$(gh issue list -R "$repo" --state open --label agent-in-progress --limit 100 \
    --json number,updatedAt \
    --jq '.[] | select((now - (.updatedAt | fromdateiso8601)) > 7200) | .number')"; then
    work_found "the open agent-in-progress issues could not be read; the run will report it"
  fi
  for number in $stalled; do
    if ! grep -qx "$number" <<< "$pr_issues"; then
      candidate "$number" either "issue #$number looks stalled"
    fi
  done
fi

echo "precheck: no work for phases $phases and the given filters; skipping the run"
exit 1
