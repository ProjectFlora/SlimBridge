#!/bin/bash
# Checks that the C++ code under windows/cpp/ matches windows/cpp/.clang-format
# with the pinned clang-format. Run it from the repository root:
#   python3 -m pip install clang-format==19.1.7
#   bash windows/cpp/ci/check-format.sh
# Add --fix to format the files instead.
set -euo pipefail

pin="19.1.7"
found="$(clang-format --version 2>/dev/null | sed -n 's/^.*clang-format version \([0-9.]*\).*$/\1/p' || true)"
if [ "$found" != "$pin" ]; then
  echo "check-format: clang-format $pin is required; found ${found:-none}." >&2
  echo "Install it with: python3 -m pip install clang-format==$pin" >&2
  exit 1
fi

files=()
while IFS= read -r -d '' file; do
  files+=("$file")
done < <(git ls-files -z 'windows/cpp/*.h' 'windows/cpp/*.cpp')
if [ "${#files[@]}" -eq 0 ]; then
  echo "check-format: no C++ files found under windows/cpp/" >&2
  exit 1
fi

if [ "${1:-}" = "--fix" ]; then
  clang-format -i "${files[@]}"
  exit 0
fi
clang-format --dry-run --Werror "${files[@]}"
echo "check-format: the ${#files[@]} C++ files under windows/cpp/ match (clang-format $pin)."
