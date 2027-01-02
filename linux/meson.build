# The Linux adapter: one library per WebKitGTK API (decided in #48).
#   meson setup build -Dwebkit_api=6.0   # webkitgtk-6.0, GTK 4 (default)
#   meson setup build -Dwebkit_api=4.1   # webkit2gtk-4.1, GTK 3
project('slimbridge', 'c',
  version: '1.0.0',
  license: 'Apache-2.0',
  meson_version: '>= 0.63.0',
  default_options: ['c_std=c11', 'warning_level=2', 'buildtype=debugoptimized'])

webkit_api = get_option('webkit_api')
webkit_6 = webkit_api == '6.0'
# The minimum WebKitGTK release (#48); attaching also checks it at run time.
webkit_minimum = '>= 2.52'

if webkit_6
  api_name = 'webkitgtk-6.0'
  webkit_dep = dependency('webkitgtk-6.0', version: webkit_minimum)
  jsc_dep = dependency('javascriptcoregtk-6.0', version: webkit_minimum)
  gtk_dep = dependency('gtk4', required: get_option('tests') or get_option('examples'))
  webkit_gir = 'WebKit-6.0'
else
  api_name = 'webkit2gtk-4.1'
  webkit_dep = dependency('webkit2gtk-4.1', version: webkit_minimum)
  jsc_dep = dependency('javascriptcoregtk-4.1', version: webkit_minimum)
  gtk_dep = dependency('gtk+-3.0', required: get_option('tests') or get_option('examples'))
  webkit_gir = 'WebKit2-4.1'
endif

glib_dep = dependency('glib-2.0', version: '>= 2.70')
gobject_dep = dependency('gobject-2.0', version: '>= 2.70')
gio_dep = dependency('gio-2.0', version: '>= 2.70')
threads_dep = dependency('threads')
glib_deps = [glib_dep, gobject_dep, gio_dep]

cc = meson.get_compiler('c')
add_project_arguments(cc.get_supported_arguments([
  '-Wno-unused-parameter',
  '-Wno-missing-field-initializers',
  '-Wshadow',
  '-Wstrict-prototypes',
  '-Wmissing-prototypes',
  '-Werror=implicit-function-declaration',
  '-Werror=return-type',
  '-Werror=incompatible-pointer-types',
  '-Werror=format-security',
]), language: 'c')
add_project_arguments('-DG_LOG_DOMAIN="SlimBridge"', language: 'c')

public_inc = include_directories('include')
src_inc = include_directories('src')

# The protocol core, without WebKit: the unit tests link it on its own.
core_lib = static_library('sbcore',
  'src/sb-json.c',
  'src/sb-protocol.c',
  'src/sb-origin.c',
  'src/sb-core.c',
  'src/sb-worker.c',
  'src/slimbridge-invocation.c',
  'src/slimbridge-types.c',
  include_directories: [public_inc, src_inc],
  dependencies: glib_deps + [threads_dep],
  pic: true)

gnome = import('gnome')
resources = gnome.compile_resources('slimbridge-resources',
  'src/slimbridge.gresource.xml',
  source_dir: 'src',
  c_name: 'slimbridge')

# The WebKitGTK side, apart from the shared library: the conformance harness
# links it statically, for the internal functions the library does not export.
bridge_lib = static_library('sbbridge',
  'src/slimbridge-bridge.c',
  include_directories: [public_inc, src_inc],
  dependencies: glib_deps + [webkit_dep, jsc_dep],
  c_args: ['-DSLIM_BRIDGE_WEBKIT_6=@0@'.format(webkit_6 ? 1 : 0)],
  pic: true)

# Exports the public slim_bridge_* functions only (#58).
symbol_map = meson.current_source_dir() / 'src' / 'slimbridge.map'

lib = library('slimbridge-' + api_name,
  resources,
  link_whole: [core_lib, bridge_lib],
  link_args: '-Wl,--version-script=' + symbol_map,
  link_depends: files('src/slimbridge.map'),
  dependencies: glib_deps + [webkit_dep, jsc_dep],
  version: meson.project_version(),
  install: true)

header_subdir = 'slimbridge-' + api_name
install_headers('include/slimbridge/slimbridge.h', subdir: header_subdir / 'slimbridge')

slimbridge_dep = declare_dependency(
  link_with: lib,
  include_directories: public_inc,
  dependencies: glib_deps + [webkit_dep])

pkgconfig = import('pkgconfig')
pkgconfig.generate(lib,
  name: 'slimbridge-' + api_name,
  filebase: 'slimbridge-' + api_name,
  description: 'SlimBridge: a dependency-free bridge between WebKitGTK web content and native code',
  subdirs: header_subdir,
  requires: [webkit_dep, gio_dep])

gir_dep = dependency('gobject-introspection-1.0', required: get_option('introspection'))
if gir_dep.found()
  gnome.generate_gir(lib,
    sources: [
      'include/slimbridge/slimbridge.h',
      'src/slimbridge-bridge.c',
      'src/slimbridge-invocation.c',
      'src/slimbridge-types.c',
    ],
    namespace: 'SlimBridge',
    nsversion: webkit_api,
    identifier_prefix: 'SlimBridge',
    symbol_prefix: 'slim_bridge',
    includes: ['GObject-2.0', 'Gio-2.0', webkit_gir],
    header: 'slimbridge/slimbridge.h',
    export_packages: 'slimbridge-' + api_name,
    install: true)
endif

if get_option('tests')
  subdir('tests')
endif

# The example app (examples/linux/README.md), a target of this project like
# the tests: it links the library of this build, so it builds against the
# current sources for the selected WebKitGTK API, and CI builds it with the
# library for both. The source lives under the repository's examples/
# directory, next to the other platforms' example apps. It is not installed
# and not a meson test: CI builds it, it does not run it.
if get_option('examples')
  json_glib_dep = dependency('json-glib-1.0')
  executable('slimbridge-example',
    '../examples/linux/main.c',
    include_directories: public_inc,
    dependencies: [slimbridge_dep, gtk_dep, json_glib_dep],
    c_args: ['-DSLIM_BRIDGE_WEBKIT_6=@0@'.format(webkit_6 ? 1 : 0),
             '-DEXAMPLE_WEB_DIR="@0@"'.format(meson.project_source_root() / '..' / 'examples' / 'linux' / 'web')],
    install: false)
endif
