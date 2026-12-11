#!/usr/bin/env bash
# Claim handling for scheduled runs of docs/agent-workflows/issue-to-pr.md.
#
# The script does the claim bookkeeping, so that a run follows one command
# per step instead of reasoning through the claim rules:
#
#   scripts/agent-claim.sh claim    ISSUE --phase PHASE --flow FLOW [--note TEXT]
#   scripts/agent-claim.sh won      ISSUE CLAIM_ID
#   scripts/agent-claim.sh renew    ISSUE CLAIM_ID [--phase PHASE] [--hours N]
#   scripts/agent-claim.sh withdraw ISSUE CLAIM_ID
#   scripts/agent-claim.sh handoff  ISSUE CLAIM_ID --label LABEL --after COMMENT_ID [--waited]
#
# Each command prints one result line. Act on its first word:
#   claim:    "won ID" (revalidate, then run "won") or "lost ID" (already withdrawn)
#   won:      "ok" or "expired"
#   renew:    "ok UNTIL" or "expired"
#   withdraw: "ok"
#   handoff:  "done LABEL" (label set, claim released),
#             "moved LABEL" (the owner moved the issue on; no label written, claim released),
#             "stop" (too little time left on the claim; nothing written),
#             "unknown" (the timeline could not be read; nothing written)
# Exit status 0 means the result line is valid. Any other status is an error
# (a failed read or write); the result is unknown, so report it and stop.
#
# Options: --repo OWNER/NAME (default: the current repository).

set -uo pipefail

claim_hours=2           # a claim or renewal lasts this long
guard_minutes=30        # a handoff label is written only with this much time left

die() { echo "agent-claim: $*" >&2; exit 2; }

repo=""
cmd="${1:-}"; [ $# -gt 0 ] && shift
issue="${1:-}"; [ $# -gt 0 ] && shift
claim_id=""
case "$cmd" in
  won|renew|withdraw|handoff) claim_id="${1:-}"; [ $# -gt 0 ] && shift ;;
  -h|--help|"") sed -n '2,25p' "$0"; exit 0 ;;
esac
phase="" flow="" note="" label="" after="" waited=0 hours="" hours_set=0
while [ $# -gt 0 ]; do
  case "$1" in
    --phase|--flow|--note|--label|--after|--repo|--hours)
      [ $# -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --phase) phase="$2" ;;
        --flow) flow="$2" ;;
        --note) note="$2" ;;
        --label) label="$2" ;;
        --after) after="$2" ;;
        --repo) repo="$2" ;;
        --hours) hours="$2"; hours_set=1 ;;
      esac
      shift 2 ;;
    --waited) waited=1; shift ;;
    *) die "unknown argument: $1" ;;
  esac
done
if [ "$hours_set" -eq 1 ]; then
  [[ "$hours" =~ ^[0-9]{1,2}$ ]] || die "--hours must be a whole number from 1 to 24"
  hours=$(( 10#$hours ))   # decimal, also for a leading zero such as 08
  [ "$hours" -ge 1 ] && [ "$hours" -le 24 ] || die "--hours must be a whole number from 1 to 24"
  [ "$cmd" = renew ] || die "--hours only goes with renew"
fi

[[ "$issue" =~ ^[0-9]+$ ]] || die "ISSUE must be a number"
case "$cmd" in
  claim|won|renew|withdraw|handoff) ;;
  *) die "unknown command: $cmd" ;;
esac
if [ -n "$claim_id" ] || [ "$cmd" != claim ]; then
  [[ "$claim_id" =~ ^[0-9]+$ ]] || die "CLAIM_ID must be a number"
fi
case "$phase" in ""|plan|implement|pr) ;; *) die "--phase must be plan, implement, or pr" ;; esac
case "$flow" in ""|end-to-end|split) ;; *) die "--flow must be end-to-end or split" ;; esac

if [ -z "$repo" ]; then
  repo="$(gh repo view --json nameWithOwner --jq .nameWithOwner)" || die "could not resolve the repository"
fi
agent_login="$(gh api user --jq .login)" || die "could not read the gh account"

# --- time (GNU date, or BSD date on macOS) ---------------------------------
now_epoch() { date -u +%s; }
to_epoch() {
  date -u -d "$1" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null
}
iso_from_epoch() {
  date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ
}
until_from_now() { iso_from_epoch $(( $(now_epoch) + ${1:-$claim_hours} * 3600 )); }

# --- comments --------------------------------------------------------------
comment_body() {
  gh api "repos/$repo/issues/comments/$1" --jq '.body'
}
set_body() {
  gh api -X PATCH "repos/$repo/issues/comments/$1" -f body="$2" --jq .id >/dev/null
}
first_line() { printf '%s\n' "$1" | head -n 1; }
rest_lines() { printf '%s\n' "$1" | tail -n +2; }
with_rest() { # with_rest NEW_MARKER: the new first line, then the rest of $body
  local rest
  rest="$(rest_lines "$body")"
  if [ -n "$rest" ]; then printf '%s\n%s' "$1" "$rest"; else printf '%s' "$1"; fi
}
field() { # field NAME MARKER_LINE
  sed -n "s/.* $1=\([^ ]*\).*/\1/p" <<< "$2"
}

# Reads our claim and checks that it is still a claim of this run's kind.
# Sets: body, marker, until, kind (claim, claim-won, claim-withdrawn, claim-released)
read_claim() {
  body="$(comment_body "$claim_id")" || die "could not read claim $claim_id"
  marker="$(first_line "$body")"
  case "$marker" in
    "<!-- agent-workflow:claim-won "*) kind=claim-won ;;
    "<!-- agent-workflow:claim-withdrawn"*) kind=claim-withdrawn ;;
    "<!-- agent-workflow:claim-released"*) kind=claim-released ;;
    "<!-- agent-workflow:claim "*) kind=claim ;;
    *) die "comment $claim_id is not a claim" ;;
  esac
  until="$(field until "$marker")"
}
# Succeeds while the claim's until is at least $1 seconds away.
time_left() {
  local u
  u="$(to_epoch "$until")" || return 1
  [ -n "$u" ] && [ $(( u - $(now_epoch) )) -ge "$1" ]
}

# --- labels ----------------------------------------------------------------
issue_labels() {
  gh api "repos/$repo/issues/$issue" --jq '.labels[].name'
}
current_agent_label() { # the agent- label now on the issue, other than agent-pr
  grep '^agent-' <<< "$1" | grep -v '^agent-pr$' | head -n 1
}
# moved_label LABELS: prints the workflow label the issue was moved to, if
# any. The issue was moved on when agent-in-progress is gone, or when another
# workflow label is already there (for example an approval added before the
# owner removed agent-in-progress). Prints nothing while the issue is still
# only agent-in-progress.
moved_label() {
  local other
  other="$(grep '^agent-' <<< "$1" | grep -v -x -e agent-pr -e agent-in-progress | head -n 1)"
  if [ -n "$other" ]; then echo "$other"; return; fi
  grep -qx agent-in-progress <<< "$1" || echo none
}
release() { # release NEXT_LABEL
  local line="<!-- agent-workflow:claim-released next-label=${1:-none}"
  [ "$waited" -eq 1 ] && line="$line outcome=waited"
  set_body "$claim_id" "$(with_rest "$line -->")" || die "could not release claim $claim_id"
}

case "$cmd" in
  claim)
    [ -n "$phase" ] && [ -n "$flow" ] || die "claim needs --phase and --flow"
    run="$(date -u +%Y%m%dT%H%M%SZ)-$RANDOM$RANDOM"
    text="<!-- agent-workflow:claim phase=$phase flow=$flow run=$run until=$(until_from_now) -->"
    [ -n "$note" ] && text="$text"$'\n'"$note"
    claim_id="$(gh api -X POST "repos/$repo/issues/$issue/comments" -f body="$text" --jq .id)" ||
      die "could not post the claim"
    now="$(iso_from_epoch "$(now_epoch)")"
    # Active claims: agent claims marked claim or claim-won whose until is
    # still ahead. The smallest comment ID wins.
    winner="$(gh api --paginate "repos/$repo/issues/$issue/comments?per_page=100" --jq "
      .[] | select((.user.login // \"\") == \"$agent_login\")
      | select((.body // \"\") | startswith(\"<!-- agent-workflow:claim \") or startswith(\"<!-- agent-workflow:claim-won \"))
      | select(((.body | split(\"\n\")[0] | capture(\" until=(?<u>[^ ]+)\").u) // \"\") > \"$now\")
      | .id" | sort -n | head -n 1)" || die "could not read the claims (claim $claim_id posted)"
    if [ "$winner" = "$claim_id" ]; then
      echo "won $claim_id"
    else
      body="$text"
      set_body "$claim_id" "$(with_rest "<!-- agent-workflow:claim-withdrawn -->")" ||
        die "could not withdraw claim $claim_id"
      echo "lost $claim_id"
    fi
    ;;

  won)
    read_claim
    [ "$kind" = claim ] || [ "$kind" = claim-won ] || die "claim $claim_id is $kind"
    # Checked for a repeated call too: an expired claim is never acted on.
    if ! time_left 1; then echo expired; exit 0; fi
    [ "$kind" = claim-won ] && { echo ok; exit 0; }
    set_body "$claim_id" "$(with_rest "${marker/agent-workflow:claim /agent-workflow:claim-won }")" ||
      die "could not mark claim $claim_id won"
    echo ok
    ;;

  renew)
    read_claim
    [ "$kind" = claim-won ] || die "claim $claim_id is $kind; only a won claim is renewed"
    if ! time_left 1; then echo expired; exit 0; fi
    new_until="$(until_from_now "$hours")" && [[ "$new_until" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
      die "could not compute the new until; the claim is unchanged"
    line="$(sed "s/ until=[^ ]*/ until=$new_until/" <<< "$marker")"
    [ -n "$phase" ] && line="$(sed "s/ phase=[^ ]*/ phase=$phase/" <<< "$line")"
    set_body "$claim_id" "$(with_rest "$line")" || die "could not renew claim $claim_id"
    echo "ok $new_until"
    ;;

  withdraw)
    read_claim
    [ "$kind" = claim-withdrawn ] && { echo ok; exit 0; }
    [ "$kind" = claim ] || die "claim $claim_id is $kind; only an unmarked claim is withdrawn"
    set_body "$claim_id" "$(with_rest "<!-- agent-workflow:claim-withdrawn -->")" ||
      die "could not withdraw claim $claim_id"
    echo ok
    ;;

  handoff)
    [ -n "$label" ] || die "handoff needs --label"
    [[ "$after" =~ ^[0-9]+$ ]] || die "handoff needs --after COMMENT_ID"
    case "$label" in agent-in-progress|agent-plan-review|agent-needs-input|agent-done) ;;
      *) die "--label must be agent-in-progress, agent-plan-review, agent-needs-input, or agent-done" ;; esac
    [ "$waited" -eq 1 ] && [ "$label" != agent-in-progress ] && die "--waited only goes with --label agent-in-progress"
    read_claim
    [ "$kind" = claim-won ] || die "claim $claim_id is $kind; only a won claim hands off"
    if [ "$label" = agent-in-progress ]; then
      # No label write: the issue stays agent-in-progress.
      release agent-in-progress
      echo "done agent-in-progress"
      exit 0
    fi
    # Label-write guard ("Claiming an issue", item 4).
    if ! time_left $(( guard_minutes * 60 )); then echo stop; exit 0; fi
    labels="$(issue_labels)" || die "could not read the labels"
    now_label="$(moved_label "$labels")"
    if [ -n "$now_label" ]; then
      release "$now_label"
      echo "moved $now_label"
      exit 0
    fi
    # Label entries after the handoff comment, in timeline order.
    events="$(gh api --paginate "repos/$repo/issues/$issue/timeline?per_page=100" \
      --jq '.[] | if .event == "commented" then "c \(.id)" elif .event == "labeled" then "l \(.label.name)" else empty end')" ||
      { echo unknown; exit 0; }
    seen=0 settled=""
    while read -r type value; do
      if [ "$seen" -eq 0 ]; then
        [ "$type" = c ] && [ "$value" = "$after" ] && seen=1
        continue
      fi
      if [ "$type" = l ] && [[ "$value" == agent-* ]] && [ "$value" != agent-in-progress ] && [ "$value" != agent-pr ]; then
        settled="$value"
      fi
    done <<< "$events"
    if [ "$seen" -eq 0 ]; then echo unknown; exit 0; fi
    if [ -n "$settled" ]; then
      now_label="$(current_agent_label "$labels")"
      release "$now_label"
      echo "moved ${now_label:-none}"
      exit 0
    fi
    # The reads above take time. Read the labels again, so that the write
    # keeps unrelated label changes made meanwhile, and check the margin again
    # right before the write.
    labels="$(issue_labels)" || die "could not read the labels"
    now_label="$(moved_label "$labels")"
    if [ -n "$now_label" ]; then
      release "$now_label"
      echo "moved $now_label"
      exit 0
    fi
    if ! time_left $(( guard_minutes * 60 )); then echo stop; exit 0; fi
    # One write replaces agent-in-progress with the new label and keeps every
    # other label, so a failure never leaves both workflow labels behind. A
    # label change in the second between this read and the write is lost: the
    # accepted race in design-notes.md ("Label-write guard").
    args=()
    while IFS= read -r name; do
      [ -n "$name" ] && [ "$name" != agent-in-progress ] && [ "$name" != "$label" ] && args+=(-f "labels[]=$name")
    done <<< "$labels"
    args+=(-f "labels[]=$label")
    gh api -X PUT "repos/$repo/issues/$issue/labels" "${args[@]}" --jq 'length' >/dev/null ||
      die "could not set $label (the labels may be unchanged; nothing else was written)"
    release "$label"
    echo "done $label"
    ;;
esac
