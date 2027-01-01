#!/bin/bash
# Builds the Linux adapter for both WebKitGTK APIs and runs its tests under
# AddressSanitizer and UndefinedBehaviorSanitizer (#49). CI runs it in a
# Debian 13 container, which ships WebKitGTK 2.54 (the minimum is 2.52, #48):
#   docker run --rm -v "$PWD:/src" -w /src debian:trixie bash linux/ci/build-and-test.sh
#
# With SLIMBRIDGE_COVERAGE=1 (#190), the same test run is instrumented with
# gcov, and one LCOV report per API is written to linux/coverage/
# (lcov-webkitgtk-6.0.info, lcov-webkit2gtk-4.1.info), with
# repository-relative paths (SF:linux/src/...). Only CI sets it: the default
# build is never instrumented.
set -euo pipefail

coverage="${SLIMBRIDGE_COVERAGE:-}"

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates gcc meson ninja-build pkg-config python3 python3-venv \
  libglib2.0-dev libgtk-4-dev libgtk-3-dev libjson-glib-dev \
  libwebkitgtk-6.0-dev libwebkit2gtk-4.1-dev \
  gobject-introspection libgirepository1.0-dev gir1.2-webkit-6.0 gir1.2-webkit2-4.1 \
  xvfb xauth dbus dbus-x11 \
  ${coverage:+gcovr}

echo "webkitgtk-6.0: $(pkg-config --modversion webkitgtk-6.0)"
echo "webkit2gtk-4.1: $(pkg-config --modversion webkit2gtk-4.1)"

# A sanitizer finding fails the test that hit it.
export UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1
export ASAN_OPTIONS=detect_leaks=1:abort_on_error=0
# No accessibility bus in the container.
export NO_AT_BRIDGE=1

# New compiler warnings fail the ordinary build (#234). The coverage build
# adds gcov instrumentation, which can bring warnings of its own, so it
# builds without werror.
werror=()
if [ -z "$coverage" ]; then
  werror=(-Dwerror=true)
fi

# The repository root: the reports' paths are relative to it.
root="$(pwd)"
if [ -n "$coverage" ]; then
  rm -rf linux/coverage
  mkdir -p linux/coverage
fi

cd linux
for api in 6.0 4.1; do
  build="/tmp/build-$api"
  meson setup "$build" -Dwebkit_api="$api" -Dintrospection=enabled \
    -Db_sanitize=address,undefined -Db_lundef=false \
    "${werror[@]}" \
    ${coverage:+-Db_coverage=true}
  meson compile -C "$build"

  # The public API against the committed listing (#58, docs/public-api.md).
  # Both WebKitGTK APIs have the same one. On a difference, the current
  # listing is kept at the repository root, where CI uploads it.
  if [ "$api" = 6.0 ]; then library=webkitgtk-6.0; else library=webkit2gtk-4.1; fi
  python3 "$root/scripts/api_listing.py" linux "$root/linux/api/slimbridge.api.txt" \
    --gir "$build/SlimBridge-$api.gir" --library "$build/libslimbridge-$library.so" \
    --save "$root/api-listing-linux.txt"

  dbus-run-session -- xvfb-run -a meson test -C "$build" --print-errorlogs

  if [ "$api" = 6.0 ]; then
    grep "model name" /proc/cpuinfo | head -1
    meson setup /tmp/build-bench -Dwebkit_api="$api" -Dbuildtype=release
    meson compile -C /tmp/build-bench test-core
    for run in 1 2; do
      SLIMBRIDGE_FLOOD_BENCH=1 /tmp/build-bench/tests/test-core --tap -p /core/flood-bench
    done
  fi

  if [ -n "$coverage" ]; then
    if [ "$api" = 6.0 ]; then name=webkitgtk-6.0; else name=webkit2gtk-4.1; fi
    report="$root/linux/coverage/lcov-$name.info"
    # Only the library's sources: the filter leaves out the tests and the
    # GResource code Meson generates in the build directory. gcovr reads a
    # relative filter from the current directory, so it is absolute. Its
    # LCOV output has absolute paths, which are the container's (/src/...),
    # not the checkout's: they are made repository-relative.
    gcovr --root "$root" --filter "$root/linux/src/" --lcov "$report.tmp" "$build"
    sed "s|^SF:$root/|SF:|" "$report.tmp" > "$report"
    rm "$report.tmp"
    records="$(grep -c '^SF:' "$report" || true)"
    if [ "$records" -eq 0 ]; then
      echo "$report has no records" >&2
      exit 1
    fi
    unexpected="$(grep '^SF:' "$report" | grep -v '^SF:linux/src/' || true)"
    if [ -n "$unexpected" ]; then
      echo "$report holds files outside linux/src:" >&2
      printf '%s\n' "$unexpected" >&2
      exit 1
    fi
    js="$(grep '^SF:' "$report" | grep '\.js$' || true)"
    if [ -n "$js" ]; then
      echo "$report holds JavaScript:" >&2
      printf '%s\n' "$js" >&2
      exit 1
    fi
    echo "$report covers $records files under linux/src:"
    grep '^SF:' "$report" | sed 's/^SF:/  /'
  fi
done

# The documentation coverage of the public API (#239): gi-docgen check on the
# default API's GIR, with the check_ignore exemptions of gi-docgen.toml. The
# 4.1 build documents the same sources (#48), so one check covers the package,
# like the docs site, which generates the reference from this GIR alone
# (linux/ci/build-docs.sh). The venv and the pin copy build-docs.sh; bump both
# with it.
python3 -m venv /tmp/gidocgen-venv
/tmp/gidocgen-venv/bin/pip install --quiet gi-docgen==2026.1
/tmp/gidocgen-venv/bin/gi-docgen check \
  -C gi-docgen.toml --add-include-path /usr/share/gir-1.0 \
  /tmp/build-6.0/SlimBridge-6.0.gir
