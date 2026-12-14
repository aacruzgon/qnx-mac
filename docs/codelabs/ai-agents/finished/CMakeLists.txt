# tally: the starting project of the codelab "Develop for QNX with an AI coding agent".
#
#   cmake --preset qnx            configure for QNX
#   cmake --build --preset qnx    build build/tally and build/tally_test
#   ctest --preset qnx            run the tests on QNX, with qnx-mac run
cmake_minimum_required(VERSION 3.24)
project(tally LANGUAGES C)

if(NOT CMAKE_SYSTEM_NAME STREQUAL "QNX" OR NOT QNX_MAC_COMMAND)
  message(FATAL_ERROR "tally builds for QNX with qnx-mac: configure with cmake --preset qnx")
endif()

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
# gnu11 rather than c11: QNX's headers declare some POSIX functions (strndup) only outside strict ISO C.
set(CMAKE_C_EXTENSIONS ON)
add_compile_options(-Wall -Wextra)

# The library, which the program and the test share. On QNX the maths functions are in libm.
add_library(tally_lib STATIC src/tally.c)
set_target_properties(tally_lib PROPERTIES OUTPUT_NAME tally)
target_include_directories(tally_lib PUBLIC include)
target_link_libraries(tally_lib PUBLIC m)

add_executable(tally src/main.c)
target_link_libraries(tally PRIVATE tally_lib)

add_executable(tally_test tests/tally_test.c)
target_link_libraries(tally_test PRIVATE tally_lib)

# The tests run on QNX with qnx-mac run. With the persistent VM running (qnx-mac vm start) a run takes
# about a second; without it, each run boots QNX.
enable_testing()
add_test(NAME tally_test COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:tally_test>)
# The program itself, with its output matched.
add_test(NAME tally_table COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:tally>
  temp=21.5 temp=19 pressure=101.3 temp=23.5)
# A reading without '=' is skipped, not a crash, and the rest are still tallied.
add_test(NAME tally_skips_bad_reading COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:tally>
  temp=21.5 temp=19 humidity pressure=101.3)
set_tests_properties(tally_skips_bad_reading PROPERTIES PASS_REGULAR_EXPRESSION
  "pressure +1 +101\\.30 +101\\.30 +101\\.30\ntemp +2 +19\\.00 +21\\.50 +20\\.25\n")
set_tests_properties(tally_test tally_table tally_skips_bad_reading PROPERTIES TIMEOUT 360)
set_tests_properties(tally_table PROPERTIES PASS_REGULAR_EXPRESSION
  "pressure +1 +101\\.30 +101\\.30 +101\\.30\ntemp +3 +19\\.00 +23\\.50 +21\\.33\n")
