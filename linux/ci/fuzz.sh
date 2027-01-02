#!/bin/bash
# Fuzzes the Linux adapter's JSON parser and inbound message path (#226) with
# libFuzzer, under AddressSanitizer and UndefinedBehaviorSanitizer, like the
# test run in linux/ci/build-and-test.sh. Each target runs for
# SLIMBRIDGE_FUZZ_SECONDS seconds (default 120); a crash or a sanitizer report
# makes libFuzzer exit non-zero and fails the run. CI runs it in a Debian 13
# container, like the test run:
#   docker run --rm -v "$PWD:/src" -w /src debian:trixie bash linux/ci/fuzz.sh
# On a machine that has clang, pkg-config, GLib, and python3 already, the
# script runs without installing anything, except the compiler-rt runtimes
# the link test below finds missing (Debian's clang package carries none).
#
# The targets are built with clang directly, not with Meson: libFuzzer needs
# -fsanitize=fuzzer at compile and link time, and the fuzz build stays out of
# the library build. The source lists below mirror the core (core_lib and the
# fuzz targets in linux/meson.build): when a source joins the protocol core,
# add it to the fuzz-receive list.
set -euo pipefail

seconds="${SLIMBRIDGE_FUZZ_SECONDS:-120}"

# The build dependencies: installed only when one of them is missing, so a
# prepared machine is not touched and the container gets what it needs.
if ! command -v clang >/dev/null 2>&1 || ! command -v pkg-config >/dev/null 2>&1 ||
   ! pkg-config --exists glib-2.0 2>/dev/null || ! command -v python3 >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends \
    ca-certificates clang libglib2.0-dev pkg-config python3
fi

# The first report stops the process, so libFuzzer writes its crash artifact
# and exits non-zero. Leak detection is off: the run is long-lived, and
# exit-time LeakSanitizer would report the one-time allocations of GLib and
# libFuzzer; a leak of one input grows the RSS instead, and libFuzzer's RSS
# limit fails the run on that.
export UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1
export ASAN_OPTIONS=halt_on_error=1:detect_leaks=0

root="$(pwd)"
build="$(mktemp -d)"
corpus="$build/corpus"
artifacts="$root/fuzz-artifacts"
rm -rf "$artifacts"
mkdir -p "$corpus" "$artifacts"

# Debian's clang package does not carry the compiler-rt runtimes that
# -fsanitize=fuzzer,address,undefined link against (libclang_rt.fuzzer.a,
# libclang_rt.asan.a and friends live in libclang-rt-<major>-dev, which
# --no-install-recommends does not pull in), and a machine prepared with
# clang but without the runtimes fails the same way. The link test below
# finds a missing runtime on any machine; on Debian, the package matching
# the clang major version fixes it.
#
# The probe uses the libFuzzer entry point, not main: clang links libFuzzer
# with --whole-archive, and libFuzzer brings its own main (FuzzerMain.cpp),
# so a probe that defines main fails to link even with every runtime present.
link_test () {
  printf '#include <stddef.h>\nint LLVMFuzzerTestOneInput (const unsigned char *data, size_t size) { (void) data; (void) size; return 0; }\n' |
    clang -fsanitize=fuzzer,address,undefined -x c - -o "$1"
}
if ! link_test "$build/link-test" >/dev/null 2>&1; then
  if ! command -v apt-get >/dev/null 2>&1; then
    echo "fuzz.sh: clang cannot link with -fsanitize=fuzzer,address,undefined; install the compiler-rt runtimes for this clang (on Debian: libclang-rt-<major>-dev)" >&2
    exit 1
  fi
  clang_major="$(clang -dumpversion | cut -d. -f1)"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends "libclang-rt-${clang_major}-dev"
  if ! link_test "$build/link-test"; then
    echo "fuzz.sh: clang still cannot link with -fsanitize=fuzzer,address,undefined after installing libclang-rt-${clang_major}-dev (linker output above)" >&2
    exit 1
  fi
fi
rm -f "$build/link-test"

# The seed corpus, generated at run time so it cannot drift from its sources.
# The spec's example messages are protocol messages themselves.
i=0
while IFS= read -r -d '' example; do
  i=$((i + 1))
  cp "$example" "$(printf '%s/seed-%04d.json' "$corpus" "$i")"
done < <(find "$root/spec/examples" -name '*.json' -print0)

# The conformance cases' send steps are the messages a page sends: raw text,
# or a message object the runner serializes.
python3 - "$root/conformance/cases" "$corpus" <<'PYTHON'
import json
import os
import sys

cases, corpus = sys.argv[1], sys.argv[2]
count = 0
for dirpath, dirnames, filenames in os.walk(cases):
    dirnames.sort()
    for name in sorted(filenames):
        if not name.endswith(".json"):
            continue
        with open(os.path.join(dirpath, name), encoding="utf-8") as case_file:
            case = json.load(case_file)
        for step in case.get("steps", []):
            if step.get("op") != "send":
                continue
            text = step.get("text")
            if isinstance(text, str):
                seed = text
            elif isinstance(step.get("message"), (dict, list)):
                seed = json.dumps(step["message"], separators=(",", ":"))
            else:
                continue
            count += 1
            path = os.path.join(corpus, "case-%04d.json" % count)
            with open(path, "w", encoding="utf-8") as seed_file:
                seed_file.write(seed)
print("seeds from the conformance cases: %d" % count)
PYTHON

# One message over the size limit: sb_core_new() takes no limit below the
# 1 MiB default, so the size-limit drop path needs a real oversized message.
python3 - "$corpus/oversized.json" <<'PYTHON'
import json
import sys

with open(sys.argv[1], "w", encoding="utf-8") as seed:
    json.dump(
        {"id": "fuzz-oversized", "method": "fuzz.pad", "params": {"pad": "x" * 1100000}},
        seed,
    )
PYTHON

glib_cflags="$(pkg-config --cflags glib-2.0 gobject-2.0 gio-2.0)"
glib_libs="$(pkg-config --libs glib-2.0 gobject-2.0 gio-2.0)"
cflags=("-fsanitize=fuzzer,address,undefined" -fno-omit-frame-pointer -O1 -g)

# The JSON parser needs only its own source.
# shellcheck disable=SC2086  # The pkg-config flags are words for the compiler.
clang "${cflags[@]}" $glib_cflags \
  -I"$root/linux/include" -I"$root/linux/src" \
  "$root/linux/fuzz/fuzz-json.c" "$root/linux/src/sb-json.c" \
  -o "$build/fuzz-json" $glib_libs

# The inbound message path needs the protocol core (the same sources as
# core_lib in linux/meson.build).
# shellcheck disable=SC2086  # The pkg-config flags are words for the compiler.
clang "${cflags[@]}" -pthread $glib_cflags \
  -I"$root/linux/include" -I"$root/linux/src" \
  "$root/linux/fuzz/fuzz-receive.c" \
  "$root/linux/src/sb-json.c" \
  "$root/linux/src/sb-protocol.c" \
  "$root/linux/src/sb-origin.c" \
  "$root/linux/src/sb-core.c" \
  "$root/linux/src/sb-worker.c" \
  "$root/linux/src/slimbridge-invocation.c" \
  "$root/linux/src/slimbridge-types.c" \
  -o "$build/fuzz-receive" $glib_libs

# -max_len is above the 1 MiB limit so libFuzzer loads the oversized seed and
# the size-limit drop path runs; -timeout fails a run that hangs on one input.
for target in fuzz-json fuzz-receive; do
  echo "== $target: $seconds seconds"
  "$build/$target" "$corpus" \
    -max_total_time="$seconds" \
    -max_len=2097152 \
    -timeout=60 \
    -print_final_stats=1 \
    -artifact_prefix="$artifacts/"
done
