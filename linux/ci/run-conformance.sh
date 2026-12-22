#!/bin/bash
# Builds the Linux adapter and runs the conformance suite in a real
# WebKitWebView (#51). CI runs it in a Debian 13 container, which ships
# WebKitGTK 2.54 (the minimum is 2.52, #48):
#   docker run --rm -v "$PWD:/src" -w /src debian:trixie bash linux/ci/run-conformance.sh
# The harness writes the report to the path SLIMBRIDGE_CONFORMANCE_REPORT
# names before its assertions, so CI can validate and upload it also when a
# case fails, and exits non-zero when a case failed; the workflow's steps
# decide the job (as the Android and Windows conformance jobs do).
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates gcc meson ninja-build pkg-config \
  libglib2.0-dev libgtk-4-dev \
  libwebkitgtk-6.0-dev \
  xvfb xauth dbus dbus-x11

echo "webkitgtk-6.0: $(pkg-config --modversion webkitgtk-6.0)"

# The web process sandbox (bubblewrap) needs unprivileged user namespaces,
# which CI containers do not provide; the suite's pages are its own (the same
# reason the WebView test sets it). No accessibility bus in the container.
export WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS=1
export NO_AT_BRIDGE=1

cd linux
# The example app needs json-glib, which this job does not install: it tests
# the adapter, it does not build the example (linux/ci/build-and-test.sh does).
meson setup build -Dwebkit_api=6.0 -Dintrospection=disabled -Dexamples=false
meson compile -C build

SLIMBRIDGE_CONFORMANCE_REPO=/src \
SLIMBRIDGE_CONFORMANCE_REPORT=/src/conformance-report-linux.json \
  dbus-run-session -- xvfb-run -a ./build/tests/test-conformance
