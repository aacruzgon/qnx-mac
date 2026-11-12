# @name@: a C program for QNX, from qnx-mac new c. See README.md.
#
#   cmake --preset qnx            configure for QNX (qnx-mac new did it once)
#   cmake --build --preset qnx    build build/@name@ and build/@name@_test
#   ctest --preset qnx            run the tests on QNX, with qnx-mac run
cmake_minimum_required(VERSION 3.24)
project(@name@ LANGUAGES C)

if(NOT CMAKE_SYSTEM_NAME STREQUAL "QNX" OR NOT QNX_MAC_COMMAND)
  message(FATAL_ERROR "@name@ builds for QNX with qnx-mac: configure with cmake --preset qnx")
endif()

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
# gnu11 rather than c11: QNX's headers declare some POSIX and QNX functions only outside strict ISO C.
set(CMAKE_C_EXTENSIONS ON)
add_compile_options(-Wall -Wextra)

# The library, which the program and the test share. On QNX the maths functions are in libm.
add_library(@name@_lib STATIC src/@name@.c)
set_target_properties(@name@_lib PROPERTIES OUTPUT_NAME @name@)
target_include_directories(@name@_lib PUBLIC include)
target_link_libraries(@name@_lib PUBLIC m)

add_executable(@name@ src/main.c)
target_link_libraries(@name@ PRIVATE @name@_lib)

add_executable(@name@_test tests/@name@_test.c)
target_link_libraries(@name@_test PRIVATE @name@_lib)

# The tests run on QNX with qnx-mac run. With the persistent VM running (qnx-mac vm start) a run takes
# about a second; without it, each run boots QNX.
enable_testing()
add_test(NAME @name@_test COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:@name@_test>)
# The program itself, with its output matched.
add_test(NAME @name@_hello COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:@name@>)
add_test(NAME @name@_summary COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:@name@> 3 4 5)
set_tests_properties(@name@_test @name@_hello @name@_summary PROPERTIES TIMEOUT 360)
set_tests_properties(@name@_hello PROPERTIES PASS_REGULAR_EXPRESSION "Hello from QNX 8\\.0")
set_tests_properties(@name@_summary PROPERTIES PASS_REGULAR_EXPRESSION "n=3 min=3 max=5 mean=4 sd=1\n")
