#!/usr/bin/env bash
# Prints the tag that the GitHub Release of a given tag should start its
# generated notes from, so that the notes of consecutive releases do not
# overlap. The release workflows in .github/workflows/ pipe the repository's
# tags into it and use the result as --notes-start-tag; when it prints nothing
# (the first release of a series) the workflow omits the flag and GitHub
# generates notes from the whole history.
#
# Ordering follows semantic-versioning precedence, not plain text or
# `sort -V` order: a pre-release such as 0.7.0-rc.1 sorts BEFORE its final
# version 0.7.0 (SemVer section 11), which `sort -V` gets wrong. The sort key
# turns the pre-release separator, the first "-" before any "+", into "~",
# and GNU sort -V sorts a tilde before anything, even an empty string, so
# 0.7.0~rc.1 lands before 0.7.0. Hyphens inside a pre-release identifier are
# kept: in 0.7.0-alpha-beta they belong to the identifier "alpha-beta", and
# turning them into "~" as well would sort the tag before 0.7.0-alpha, which
# SemVer places after it.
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

if [ "$#" -ne 2 ]; then
  echo "usage: $(basename "$0") PREFIX TAG" >&2
  exit 2
fi
prefix="$1"
tag="$2"
tab=$'\t'

# Keep the candidates that look like PREFIX{digit}..., build a sort key from
# the version part, and carry the original tag after a tab so it can be
# printed unchanged. In the key, only the pre-release separator, the first "-"
# before any "+", becomes "~"; hyphens inside a pre-release identifier stay.
# The sort version-sorts the key field only (-t tab -k1,1): the carried tag
# must not take part in the comparison, or a key that is a prefix of another
# (1.0.0~alpha vs 1.0.0~alpha1) would be ordered by the tag text after the
# tab instead of by the key, putting v1.0.0-alpha1 before v1.0.0-alpha.
# The second pass walks backwards from the released tag: a final release
# skips candidates still marked as a pre-release (a "~" left after build
# metadata is stripped); a pre-release takes the tag right before it.
awk -v prefix="$prefix" '
  index($0, prefix) == 1 {
    rest = substr($0, length(prefix) + 1)
    if (rest ~ /^[0-9]/) {
      key = rest
      plus = index(key, "+")
      dash = index(key, "-")
      if (dash > 0 && (plus == 0 || dash < plus)) {
        key = substr(key, 1, dash - 1) "~" substr(key, dash + 1)
      }
      printf "%s\t%s\n", key, $0
    }
  }
' | sort -t "$tab" -k1,1 -V | awk -F'\t' -v tag="$tag" '
  {
    key = $1
    sub(/\+.*/, "", key)
    is_prerelease[NR] = (index(key, "~") > 0)
    names[NR] = $2
    if ($2 == tag) {
      found = NR
      tag_is_prerelease = is_prerelease[NR]
    }
  }
  END {
    if (!found) exit
    for (i = found - 1; i >= 1; i--) {
      if (!tag_is_prerelease && is_prerelease[i]) continue
      print names[i]
      exit
    }
  }'