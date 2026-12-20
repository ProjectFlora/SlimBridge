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
