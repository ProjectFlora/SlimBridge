#!/bin/bash
# Generates the Linux adapter's API reference (#240): builds the library with
# GObject Introspection enabled (the GIR target of linux/meson.build), then
# runs gi-docgen on the generated GIR with the project configuration in
# linux/gi-docgen.toml. CI runs it in a Debian 13 container, like the test
# run (linux/ci/build-and-test.sh):
#   docker run --rm -v "$PWD:/src" -w /src debian:trixie bash linux/ci/build-docs.sh
# The reference lands in docs-output/linux/ (repository-relative), which the
# docs workflow publishes on the API reference site (docs/api-references.md).
#
# It documents the default WebKitGTK API (6.0): the 4.1 build is a
# compatibility build of the same sources (#48), and one reference documents
# one API. The GIR's namespace version (6.0) is that API; the package version
# shown in the reference comes from linux/gi-docgen.toml.
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
apt-get update
# The build tools and the library's own dependencies (linux/meson.build),
# plus the introspection stack: gobject-introspection provides the GIR target
# (g-ir-scanner, g-ir-compiler), and the gir1.2 packages provide the GIRs of
# the includes (GObject, Gio, WebKit) that the scan and gi-docgen read. No
# GTK or json-glib: the tests and the example app are off below, and neither
# is a library dependency.
apt-get install -y --no-install-recommends \
  ca-certificates gcc meson ninja-build pkg-config \
  python3 python3-venv \
  libglib2.0-dev libwebkitgtk-6.0-dev \
  gobject-introspection libgirepository1.0-dev \
  gir1.2-glib-2.0 gir1.2-webkit-6.0

# The repository root: the output path is repository-relative, like the
# coverage reports of build-and-test.sh.
root="$(pwd)"
cd linux

# The GIR of the default WebKitGTK API. The tests and the example app need
# neither the reference nor their own dependencies, so they stay off.
build=/tmp/build-docs
meson setup "$build" -Dintrospection=enabled -Dtests=false -Dexamples=false
meson compile -C "$build"

gir="$(find "$build" -name 'SlimBridge-*.gir' -print -quit)"
if [ -z "$gir" ]; then
  echo "no GIR file under $build: the introspection build produced none" >&2
  exit 1
fi
echo "GIR: $gir"

# gi-docgen is not packaged for Debian; the pinned release installs into its
# own virtual environment. Bump the pin with the docs site rebuild
# (docs/api-references.md).
python3 -m venv /tmp/gidocgen-venv
/tmp/gidocgen-venv/bin/pip install --quiet gi-docgen==2026.1

mkdir -p "$root/docs-output/linux"
# --no-namespace-dir puts the reference at the output root: the site links
# to it as one directory (docs-output/linux/index.html).
/tmp/gidocgen-venv/bin/gi-docgen generate \
  --config gi-docgen.toml \
  --add-include-path /usr/share/gir-1.0 \
  --output-dir "$root/docs-output/linux" \
  --no-namespace-dir \
  "$gir"