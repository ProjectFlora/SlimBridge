add_executable(slimbridge_tests test.h test_json.cpp)
target_link_libraries(slimbridge_tests PRIVATE SlimBridge)
# The tests also cover internal parts (src/).
target_include_directories(slimbridge_tests PRIVATE ../src)
target_compile_options(slimbridge_tests PRIVATE /W4 /WX /permissive-)
add_test(NAME slimbridge_tests COMMAND slimbridge_tests)
set_tests_properties(slimbridge_tests PROPERTIES TIMEOUT 120)
if(SLIMBRIDGE_ASAN)
  # The ASan runtime DLL is next to the compiler.
  cmake_path(GET CMAKE_CXX_COMPILER PARENT_PATH compiler_dir)
  set_tests_properties(slimbridge_tests PROPERTIES
    ENVIRONMENT_MODIFICATION "PATH=path_list_prepend:${compiler_dir}")
endif()
