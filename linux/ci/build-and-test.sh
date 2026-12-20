#!/bin/bash
# Builds the Linux adapter for both WebKitGTK APIs and runs its tests under
# AddressSanitizer and UndefinedBehaviorSanitizer (#49). CI runs it in a
# Debian 13 container, which ships WebKitGTK 2.54 (the minimum is 2.52, #48):
#   docker run --rm -v "$PWD:/src" -w /src debian:trixie bash linux/ci/build-and-test.sh
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates gcc meson ninja-build pkg-config \
  libglib2.0-dev libgtk-4-dev libgtk-3-dev \
  libwebkitgtk-6.0-dev libwebkit2gtk-4.1-dev \
  gobject-introspection libgirepository1.0-dev gir1.2-webkit-6.0 gir1.2-webkit2-4.1 \
  xvfb xauth dbus dbus-x11

echo "webkitgtk-6.0: $(pkg-config --modversion webkitgtk-6.0)"
echo "webkit2gtk-4.1: $(pkg-config --modversion webkit2gtk-4.1)"

# A sanitizer finding fails the test that hit it.
export UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1
export ASAN_OPTIONS=detect_leaks=1:abort_on_error=0
# No accessibility bus in the container.
export NO_AT_BRIDGE=1

cd linux
for api in 6.0 4.1; do
  build="/tmp/build-$api"
  meson setup "$build" -Dwebkit_api="$api" -Dintrospection=enabled \
    -Db_sanitize=address,undefined -Db_lundef=false
  meson compile -C "$build"
  dbus-run-session -- xvfb-run -a meson test -C "$build" --print-errorlogs
done
