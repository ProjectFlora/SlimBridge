#!/bin/bash
# Checks that the C code under linux/ matches the formatter configuration
# (linux/.clang-format, #237): the GTK coding style, enforced with a pinned
# clang-format. Run from the repository root. CI runs it in the Debian 13
# container, like the test run:
#   docker run --rm -v "$PWD:/src" -w /src debian:trixie bash linux/ci/check-format.sh
#
# clang-format's output differs between versions, so the version below is
# part of the formatter contract: the script installs it when it is missing
# or another version is found, and fails when it cannot get the pinned one,
# instead of checking against output the pinned version would not produce.
set -euo pipefail

pin="19.1.7"

cf_version () {
  command -v clang-format >/dev/null 2>&1 || return 1
  clang-format --version | sed -n 's/^clang-format version //p'
}

if [ "$(cf_version || true)" != "$pin" ]; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends python3 python3-pip
  python3 -m pip install --break-system-packages "clang-format==$pin"
fi

found="$(cf_version || true)"
if [ "$found" != "$pin" ]; then
  echo "check-format: clang-format $pin is required; found ${found:-none}." >&2
  echo "Install it with pip install clang-format==$pin, or run the check in the" >&2
  echo "CI container: docker run --rm -v \"\$PWD:/src\" -w /src debian:trixie bash linux/ci/check-format.sh" >&2
  exit 1
fi

# Every tracked C file under linux/ must match the formatter output.
files=()
while IFS= read -r -d '' f; do
  files+=("$f")
done < <(git ls-files -z 'linux/*.c' 'linux/*.h')

if [ "${#files[@]}" -eq 0 ]; then
  echo "check-format: no C files found under linux/" >&2
  exit 1
fi

clang-format --dry-run --Werror "${files[@]}"
echo "check-format: the ${#files[@]} C files under linux/ match the formatter output (clang-format $pin)."
