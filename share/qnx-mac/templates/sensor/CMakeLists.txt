# @name@: a QNX program that serves a serial sensor's readings, from qnx-mac new sensor. See README.md.
#
#   cmake --preset qnx            configure for QNX (qnx-mac new did it once)
#   cmake --build --preset qnx    build build/@name@ and build/@name@_test
#   ctest --preset qnx            run the test on QNX, with qnx-mac run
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

# The server: two threads, so it links the threads library (part of libc on QNX; this keeps the
# project portable).
find_package(Threads REQUIRED)
add_executable(@name@ src/@name@.c)
target_include_directories(@name@ PRIVATE include)
target_link_libraries(@name@ PRIVATE Threads::Threads)

# Its test: it feeds the server lines through a pseudo-terminal and reads them back as a client.
add_executable(@name@_test tests/@name@_test.c)
target_include_directories(@name@_test PRIVATE include)

# The test runs on QNX: qnx-mac run copies it there with the server next to it (--file). With the
# persistent VM running (qnx-mac vm start) a run takes about a second; without it, each run boots QNX.
enable_testing()
add_test(NAME @name@_test
  COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 --file $<TARGET_FILE:@name@> $<TARGET_FILE:@name@_test>)
set_tests_properties(@name@_test PROPERTIES TIMEOUT 360)
