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

# Every tracked C file under linux/ must match the formatter output, listed
# with git. The check needs git: the CI container carries neither git nor a
# safe.directory entry for the mounted checkout, which it runs as root over a
# repository owned by the runner user, and git refuses to open a repository
# owned by another user (safe.directory is only honored from config files,
# not -c). Install git when it is missing, like the formatter above, and
# trust the directory when the ownership refusal is what git reports; a
# machine that has git and can open the repository runs neither.
list_c_files () {
  git ls-files -z 'linux/*.c' 'linux/*.h'
}

if ! command -v git >/dev/null 2>&1; then
  if ! command -v apt-get >/dev/null 2>&1; then
    echo "check-format: git is required to list the C files; install it (on Debian: apt-get install -y git)." >&2
    exit 1
  fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends git
fi

if ! git_err="$(list_c_files 2>&1 >/dev/null)"; then
  case "$git_err" in
    *"dubious ownership"*)
      git config --global --add safe.directory "$(pwd)"
      if ! git_err="$(list_c_files 2>&1 >/dev/null)"; then
        echo "check-format: git still cannot list the C files under linux/: $git_err" >&2
        exit 1
      fi
      ;;
    *)
      echo "check-format: git cannot list the C files under linux/: $git_err" >&2
      exit 1
      ;;
  esac
fi

files=()
while IFS= read -r -d '' f; do
  files+=("$f")
done < <(list_c_files)

if [ "${#files[@]}" -eq 0 ]; then
  echo "check-format: no C files found under linux/" >&2
  exit 1
fi

clang-format --dry-run --Werror "${files[@]}"
echo "check-format: the ${#files[@]} C files under linux/ match the formatter output (clang-format $pin)."
