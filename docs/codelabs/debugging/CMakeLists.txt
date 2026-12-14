# tally: the program of qnx-mac's debugging codelab (docs/codelabs/debugging.md).
#
#   cmake --preset qnx            configure for QNX
#   cmake --build --preset qnx    build build/tally
#   ctest --preset qnx            run the tests on QNX, with qnx-mac run
cmake_minimum_required(VERSION 3.24)
project(tally LANGUAGES C)

if(NOT CMAKE_SYSTEM_NAME STREQUAL "QNX" OR NOT QNX_MAC_COMMAND)
  message(FATAL_ERROR "tally builds for QNX with qnx-mac: configure with cmake --preset qnx")
endif()

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
# gnu11 rather than c11: QNX's headers declare some POSIX and QNX functions only outside strict ISO C.
set(CMAKE_C_EXTENSIONS ON)
# -fno-builtin keeps every strcpy and memcpy a call, which QNX's heap checker can see.
add_compile_options(-Wall -Wextra -fno-builtin)

add_executable(tally src/tally.c)

# The tests run on QNX with qnx-mac run: about a second each with the persistent VM running.
enable_testing()
add_test(NAME tally_sum COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:tally> 1 2 3 4 5 6 7 8 9 10)
add_test(NAME tally_one COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:tally> 42)
set_tests_properties(tally_sum tally_one PROPERTIES TIMEOUT 360)
set_tests_properties(tally_sum PROPERTIES PASS_REGULAR_EXPRESSION "n=10 threads=4 total=55 ")
set_tests_properties(tally_one PROPERTIES PASS_REGULAR_EXPRESSION "n=1 threads=4 total=42 ")
# The error paths: a number that isn't one, and a thread count that isn't one.
add_test(NAME tally_not_a_number COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:tally> 1 2x 3)
add_test(NAME tally_no_threads COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 --env TALLY_THREADS=0 $<TARGET_FILE:tally> 1 2 3)
set_tests_properties(tally_not_a_number tally_no_threads PROPERTIES TIMEOUT 360)
set_tests_properties(tally_not_a_number PROPERTIES PASS_REGULAR_EXPRESSION "tally: not a number: 2x\n")
set_tests_properties(tally_no_threads PROPERTIES PASS_REGULAR_EXPRESSION "TALLY_THREADS must be a number above 0, not 0\n")
