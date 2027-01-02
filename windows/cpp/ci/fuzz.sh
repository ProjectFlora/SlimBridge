#!/bin/bash
# Fuzzes the JSON parser of the Windows C++ adapter with libFuzzer, under
# AddressSanitizer. It runs for SLIMBRIDGE_FUZZ_SECONDS seconds (default 120).
# A crash fails the run, and leaves its input in fuzz-artifacts/. Run it in
# Git Bash, from the repository root, after building the target:
#   cmake -S windows/cpp -B windows/cpp/build/fuzz -A x64 -DSLIMBRIDGE_BUILD_FUZZERS=ON -DSLIMBRIDGE_BUILD_TESTS=OFF
#   cmake --build windows/cpp/build/fuzz --config RelWithDebInfo
#   bash windows/cpp/ci/fuzz.sh
set -euo pipefail

seconds="${SLIMBRIDGE_FUZZ_SECONDS:-120}"
corpus="windows/cpp/build/fuzz/corpus"
mkdir -p "$corpus" fuzz-artifacts

# The seeds: the spec's example messages and the conformance cases.
i=0
while IFS= read -r -d '' file; do
  i=$((i + 1))
  cp "$file" "$corpus/seed-$i.json"
done < <(find spec/examples conformance/cases -name '*.json' -print0)
if [ "$i" -eq 0 ]; then
  echo "fuzz: no seeds found; run it from the repository root" >&2
  exit 1
fi

# JSON syntax, for the mutations.
printf '%s\n' '"{\""' '"\":"' '"[["' '"]]"' '",\""' '"\\u"' '"\\ud800"' '"null"' '"true"' '"false"' '"1e-"' '"0."' \
  > "$corpus/../json.dict"

windows/cpp/build/fuzz/RelWithDebInfo/fuzz_json.exe "$corpus" \
  -dict="$corpus/../json.dict" \
  -max_total_time="$seconds" \
  -max_len=65536 \
  -timeout=60 \
  -print_final_stats=1 \
  -artifact_prefix=fuzz-artifacts/
