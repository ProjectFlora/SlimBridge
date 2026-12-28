#!/usr/bin/env bash
# Prints the tag that the GitHub Release of a given tag should start its
# generated notes from, so that the notes of consecutive releases do not
# overlap. The release workflows in .github/workflows/ pipe the repository's
# tags into it and use the result as --notes-start-tag; when it prints nothing
# (the first release of a series) the workflow omits the flag and GitHub
# generates notes from the whole history.
#
# Ordering follows semantic-versioning precedence (SemVer 2.0.0, sections 9
# to 11), not plain text or `sort -V` order:
# - A pre-release such as 0.7.0-rc.1 sorts BEFORE its final version 0.7.0
#   (section 11), which `sort -V` gets wrong.
# - Dot-separated pre-release identifiers compare one by one: all-digit
#   identifiers compare as numbers and rank below alphanumeric ones, which
#   compare as ASCII text (section 11.4). So 1.0.0-rc.2 precedes
#   1.0.0-rc.10 (2 < 10), 1.0.0-rc10 precedes 1.0.0-rc2 ("rc10" < "rc2" as
#   text), and 1.0.0-alpha.1 precedes 1.0.0-alpha-beta ("alpha" is a prefix
#   of "alpha-beta"). `sort -V` compares the digit runs inside rc10 and rc2
#   as numbers and orders whole identifier strings by bytes or version
#   fields, reversing both pairs; GNU and BSD sort -V do not even agree with
#   each other. The comparison below implements the specification directly.
# - Build metadata (+build.1) does not affect precedence (section 10); it
#   only breaks ties so that equal-precedence tags keep a stable order.
#
# A final release skips pre-release tags when looking backwards, so its notes
# cover everything since the last final release even when pre-releases sit in
# between. A pre-release release takes the tag immediately before it.
#
# Usage: find-previous-tag.sh PREFIX TAG
#   PREFIX  the tag prefix this package uses, e.g. maven-v, v, js-v, nuget-v
#   TAG     the tag being released, e.g. maven-v0.7.1
# Candidate tags are read from stdin, one per line, as the matching-refs
# listing prints them. Only candidates that look like PREFIX followed by a
# digit take part, so unrelated tags that share the prefix are ignored.
set -euo pipefail

# Byte-order string comparison for the identifier checks below, independent
# of the runner locale.
LC_ALL=C
export LC_ALL

if [ "$#" -ne 2 ]; then
  echo "usage: $(basename "$0") PREFIX TAG" >&2
  exit 2
fi
prefix="$1"
tag="$2"

# Result of the last comparison: -1 (a < b), 0 (equal), or 1 (a > b).
cmp_result=0

# Compares two all-digit strings as numbers: leading zeroes do not count,
# then the longer digit string is the larger one. Sets cmp_result.
compare_digits() {
  local ta="$1" tb="$2"
  ta="${ta#"${ta%%[!0]*}"}"
  tb="${tb#"${tb%%[!0]*}"}"
  case "$ta" in *[!0]*) ;; *) ta=0 ;; esac
  case "$tb" in *[!0]*) ;; *) tb=0 ;; esac
  if [ "${#ta}" -lt "${#tb}" ]; then cmp_result=-1; return; fi
  if [ "${#ta}" -gt "${#tb}" ]; then cmp_result=1; return; fi
  if [[ "$ta" < "$tb" ]]; then cmp_result=-1; return; fi
  if [[ "$ta" > "$tb" ]]; then cmp_result=1; return; fi
  cmp_result=0
}

# Compares two core versions ("1.2.3") part by part: all-digit parts compare
# as numbers, and a core that runs out of parts first is the smaller one. A
# part that is not all digits (a malformed tag) compares as ASCII text.
# Sets cmp_result.
compare_core() {
  local ca="$1" cb="$2" pa pb
  while :; do
    pa="${ca%%.*}"
    pb="${cb%%.*}"
    if [ "$ca" = "$pa" ]; then ca=""; else ca="${ca#*.}"; fi
    if [ "$cb" = "$pb" ]; then cb=""; else cb="${cb#*.}"; fi
    if [ -z "$pa" ] && [ -z "$pb" ]; then cmp_result=0; return; fi
    if [ -z "$pa" ]; then cmp_result=-1; return; fi
    if [ -z "$pb" ]; then cmp_result=1; return; fi
    if [[ "$pa" == *[!0-9]* || "$pb" == *[!0-9]* ]]; then
      if [[ "$pa" < "$pb" ]]; then cmp_result=-1; return; fi
      if [[ "$pa" > "$pb" ]]; then cmp_result=1; return; fi
      continue
    fi
    compare_digits "$pa" "$pb"
    if [ "$cmp_result" -ne 0 ]; then return; fi
  done
}

# Compares two pre-release strings ("" for a final version) per section 11:
# dot-separated identifiers compare one by one; all-digit identifiers
# compare as numbers and rank below alphanumeric ones, which compare as
# ASCII text; while the identifiers so far are equal, the one with fewer
# identifiers is smaller; a final version is larger than any pre-release.
# Sets cmp_result.
compare_prerelease() {
  local pa="$1" pb="$2" ia ib
  if [ -z "$pa" ] && [ -z "$pb" ]; then cmp_result=0; return; fi
  if [ -z "$pa" ]; then cmp_result=1; return; fi
  if [ -z "$pb" ]; then cmp_result=-1; return; fi
  while :; do
    ia="${pa%%.*}"
    ib="${pb%%.*}"
    if [ "$pa" = "$ia" ]; then pa=""; else pa="${pa#*.}"; fi
    if [ "$pb" = "$ib" ]; then pb=""; else pb="${pb#*.}"; fi
    if [ -z "$ia" ] && [ -z "$ib" ]; then cmp_result=0; return; fi
    if [ -z "$ia" ]; then cmp_result=-1; return; fi
    if [ -z "$ib" ]; then cmp_result=1; return; fi
    if [[ "$ia" =~ ^[0-9]+$ ]] && [[ "$ib" =~ ^[0-9]+$ ]]; then
      compare_digits "$ia" "$ib"
      if [ "$cmp_result" -ne 0 ]; then return; fi
      continue
    fi
    # An all-digit identifier ranks below an alphanumeric one (11.4.1).
    if [[ "$ia" =~ ^[0-9]+$ ]]; then cmp_result=-1; return; fi
    if [[ "$ib" =~ ^[0-9]+$ ]]; then cmp_result=1; return; fi
    if [[ "$ia" < "$ib" ]]; then cmp_result=-1; return; fi
    if [[ "$ia" > "$ib" ]]; then cmp_result=1; return; fi
  done
}

# Compares two version strings (a tag without its prefix) by SemVer
# precedence: core, then pre-release; build metadata and then the whole
# string break ties so that equal-precedence versions keep a stable order.
# Sets cmp_result.
compare_versions() {
  local va="$1" vb="$2"
  # Build metadata does not affect precedence (section 10).
  local ba="${va%%+*}" bb="${vb%%+*}"
  # The first "-" of a version separates core from pre-release; the core
  # has no hyphens, and hyphens inside a pre-release identifier stay.
  local ca="$ba" cb="$bb" pa="" pb=""
  case "$ba" in *-*) ca="${ba%%-*}"; pa="${ba#*-}" ;; esac
  case "$bb" in *-*) cb="${bb%%-*}"; pb="${bb#*-}" ;; esac
  compare_core "$ca" "$cb"
  if [ "$cmp_result" -ne 0 ]; then return; fi
  compare_prerelease "$pa" "$pb"
  if [ "$cmp_result" -ne 0 ]; then return; fi
  local ha="" hb=""
  case "$va" in *+*) ha="${va#*+}" ;; esac
  case "$vb" in *+*) hb="${vb#*+}" ;; esac
  if [[ "$ha" < "$hb" ]]; then cmp_result=-1; return; fi
  if [[ "$ha" > "$hb" ]]; then cmp_result=1; return; fi
  if [[ "$va" < "$vb" ]]; then cmp_result=-1; return; fi
  if [[ "$va" > "$vb" ]]; then cmp_result=1; return; fi
  cmp_result=0
}

# Read the candidates, keeping those that look like PREFIX{digit}...
versions=()
tags=()
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    "$prefix"*) ;;
    *) continue ;;
  esac
  rest="${line#"$prefix"}"
  case "$rest" in
    [0-9]*) ;;
    *) continue ;;
  esac
  versions+=("${rest}")
  tags+=("$line")
done

# Insertion-sort the versions into SemVer order, carrying each tag with it.
# A package has one tag per release, so the listing is short and the
# quadratic sort is fine; it also keeps the script free of sort(1) flavour
# differences (GNU and BSD sort -V order versions differently).
count=${#tags[@]}
i=1
while [ "$i" -lt "$count" ]; do
  j=$i
  while [ "$j" -gt 0 ]; do
    compare_versions "${versions[$((j - 1))]}" "${versions[$j]}"
    if [ "$cmp_result" -ne 1 ]; then break; fi
    tmp="${versions[$j]}"
    versions[$j]="${versions[$((j - 1))]}"
    versions[$((j - 1))]="$tmp"
    tmp="${tags[$j]}"
    tags[$j]="${tags[$((j - 1))]}"
    tags[$((j - 1))]="$tmp"
    j=$((j - 1))
  done
  i=$((i + 1))
done

# Find the released tag, then walk backwards to the tag its notes start
# from: a pre-release takes the tag right before it; a final release skips
# candidates that are themselves pre-releases (a "-" in the version before
# any "+" build metadata).
found=-1
for ((i = 0; i < count; i++)); do
  if [ "${tags[i]}" = "$tag" ]; then
    found=$i
    break
  fi
done
if [ "$found" -lt 0 ]; then
  exit 0
fi
base="${versions[$found]%%+*}"
case "$base" in
  *-*) tag_is_prerelease=1 ;;
  *) tag_is_prerelease= ;;
esac
i=$((found - 1))
while [ "$i" -ge 0 ]; do
  if [ -z "$tag_is_prerelease" ]; then
    base="${versions[i]%%+*}"
    case "$base" in
      *-*) i=$((i - 1)); continue ;;
    esac
  fi
  printf '%s\n' "${tags[i]}"
  exit 0
done
exit 0