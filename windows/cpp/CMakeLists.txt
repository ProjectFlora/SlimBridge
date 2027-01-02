# The native C++ adapter for Windows (windows/README.md, "Native C++").
#
#   cmake -S windows/cpp -B windows/cpp/build
#   cmake --build windows/cpp/build --config Debug
#   ctest --test-dir windows/cpp/build -C Debug
cmake_minimum_required(VERSION 3.22)
project(SlimBridge LANGUAGES CXX)

if(NOT MSVC)
  message(FATAL_ERROR "SlimBridge for Windows needs MSVC (toolset v143 or v145).")
endif()

option(SLIMBRIDGE_BUILD_FUZZERS "Build the libFuzzer targets (implies SLIMBRIDGE_ASAN)" OFF)
if(PROJECT_IS_TOP_LEVEL AND NOT SLIMBRIDGE_BUILD_FUZZERS)
  set(build_tests ON)
else()
  set(build_tests OFF)
endif()
option(SLIMBRIDGE_BUILD_TESTS "Build the unit tests" ${build_tests})
option(SLIMBRIDGE_ASAN "Build with AddressSanitizer" OFF)

# libFuzzer brings its own main, and the instrumented library links it in.
if(SLIMBRIDGE_BUILD_FUZZERS AND SLIMBRIDGE_BUILD_TESTS)
  message(FATAL_ERROR "Build the fuzzers and the tests in separate build directories.")
endif()

if(SLIMBRIDGE_ASAN OR SLIMBRIDGE_BUILD_FUZZERS)
  # Before every target: the STL's ASan annotations must match in all of them.
  add_compile_options(/fsanitize=address /Zi)
  add_link_options(/INCREMENTAL:NO /DEBUG)
endif()
if(SLIMBRIDGE_BUILD_FUZZERS)
  # Instruments the library too, so that libFuzzer sees its coverage.
  add_compile_options(/fsanitize=fuzzer)
endif()

add_library(SlimBridge STATIC
  include/slimbridge/json.h
  src/json.cpp
  src/json_internal.h
  src/json_parser.cpp
  src/json_writer.cpp)
add_library(SlimBridge::SlimBridge ALIAS SlimBridge)
target_compile_features(SlimBridge PUBLIC cxx_std_17)
target_include_directories(SlimBridge PUBLIC include PRIVATE src)
# Strict for this project's own build only. An app that adds this directory
# keeps its own warning policy.
if(PROJECT_IS_TOP_LEVEL)
  target_compile_options(SlimBridge PRIVATE /W4 /WX /permissive-)
endif()

if(SLIMBRIDGE_BUILD_TESTS)
  enable_testing()
  add_subdirectory(tests)
endif()

if(SLIMBRIDGE_BUILD_FUZZERS)
  add_executable(fuzz_json fuzz/fuzz_json.cpp)
  target_link_libraries(fuzz_json PRIVATE SlimBridge)
  target_include_directories(fuzz_json PRIVATE src)
  target_compile_options(fuzz_json PRIVATE /W4 /WX /permissive-)
  # The ASan runtime DLL (x64) is next to the compiler, and not on the PATH.
  cmake_path(GET CMAKE_CXX_COMPILER PARENT_PATH compiler_dir)
  add_custom_command(TARGET fuzz_json POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
      "${compiler_dir}/clang_rt.asan_dynamic-x86_64.dll" $<TARGET_FILE_DIR:fuzz_json>)
endif()
