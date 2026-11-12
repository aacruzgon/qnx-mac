# @name@: a QNX message-passing server and client, from qnx-mac new msg. See README.md.
#
#   cmake --preset qnx            configure for QNX (qnx-mac new did it once)
#   cmake --build --preset qnx    build build/@name@, build/@name@_client and build/@name@_test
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

# The server, and a client that the test also runs.
add_executable(@name@ src/@name@.c)
target_include_directories(@name@ PRIVATE include)
add_executable(@name@_client src/@name@_client.c)
target_include_directories(@name@_client PRIVATE include)

# The test: it starts the server, talks to it, and runs the client against it.
add_executable(@name@_test tests/@name@_test.c)
target_include_directories(@name@_test PRIVATE include)

# The test runs on QNX: qnx-mac run copies it there with the server and the client next to it
# (--file). With the persistent VM running (qnx-mac vm start) a run takes about a second; without it,
# each run boots QNX.
enable_testing()
add_test(NAME @name@_test
  COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 --file $<TARGET_FILE:@name@>
    --file $<TARGET_FILE:@name@_client> $<TARGET_FILE:@name@_test>)
set_tests_properties(@name@_test PROPERTIES TIMEOUT 360)
