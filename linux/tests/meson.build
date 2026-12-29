spec_examples = meson.project_source_root() / '..' / 'spec' / 'examples'

test_json = executable('test-json', 'test-json.c',
  include_directories: [public_inc, src_inc],
  link_with: core_lib,
  dependencies: glib_deps)
test('json', test_json, protocol: 'tap', args: ['--tap'])

test_origin = executable('test-origin', 'test-origin.c',
  include_directories: [public_inc, src_inc],
  link_with: core_lib,
  dependencies: glib_deps)
test('origin', test_origin, protocol: 'tap', args: ['--tap'])

test_core = executable('test-core', 'test-core.c',
  include_directories: [public_inc, src_inc],
  link_with: core_lib,
  dependencies: glib_deps)
test('core', test_core, protocol: 'tap', args: ['--tap'],
  env: ['SLIMBRIDGE_SPEC_EXAMPLES=' + spec_examples])

# A real WebKitWebView; needs a display (CI runs the tests under xvfb-run).
test_webview = executable('test-webview', 'test-webview.c',
  include_directories: [public_inc, src_inc],
  dependencies: [slimbridge_dep, jsc_dep, gtk_dep],
  c_args: ['-DSLIM_BRIDGE_WEBKIT_6=@0@'.format(webkit_6 ? 1 : 0)])
test('webview', test_webview, protocol: 'tap', args: ['--tap'], timeout: 180,
  is_parallel: false,
  # The web process sandbox (bubblewrap) needs unprivileged user namespaces,
  # which CI runners and containers often restrict. The test pages are the
  # test's own.
  env: [
    'WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS=1',
    # GTK and WebKit keep allocations until exit that LeakSanitizer reports;
    # the unit tests check the library's own leaks.
    'ASAN_OPTIONS=detect_leaks=0',
  ])

# The conformance suite harness (conformance/README.md): built for both APIs
# like every test, but not a meson test: like the other platforms' conformance
# runs, it is too long for the regular test run, and the ci-conformance
# workflow's linux job runs it (linux/ci/run-conformance.sh). It needs the
# repository's conformance/runner/ and conformance/cases/ at run time
# (SLIMBRIDGE_CONFORMANCE_REPO). It uses internal functions, which the shared
# library does not export, so it links the library's code statically.
test_conformance = executable('test-conformance',
  ['test-conformance.c', 'conformance-native.c', resources],
  include_directories: [public_inc, src_inc],
  link_with: [bridge_lib, core_lib],
  dependencies: glib_deps + [webkit_dep, jsc_dep, gtk_dep],
  c_args: ['-DSLIM_BRIDGE_WEBKIT_6=@0@'.format(webkit_6 ? 1 : 0)])
