# @name@: a QNX program driven by a periodic timer's pulses, from qnx-mac new timer. See README.md.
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
find_package(Threads REQUIRED)

# The ticker, a library that the program and its test share.
add_library(@name@_ticker STATIC src/ticker.c)
target_include_directories(@name@_ticker PUBLIC include)

add_executable(@name@ src/@name@.c)
target_link_libraries(@name@ PRIVATE @name@_ticker)

add_executable(@name@_test tests/@name@_test.c)
target_link_libraries(@name@_test PRIVATE @name@_ticker Threads::Threads)

# The tests run on QNX with qnx-mac run. With the persistent VM running (qnx-mac vm start) a run takes
# about a second; without it, each run boots QNX.
enable_testing()
add_test(NAME @name@_test COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:@name@_test>)
# The program itself: 20 ticks of 10 ms, and its summary.
add_test(NAME @name@_runs COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:@name@> -p 10 -n 20)
set_tests_properties(@name@_test @name@_runs PROPERTIES TIMEOUT 360)
set_tests_properties(@name@_runs PROPERTIES PASS_REGULAR_EXPRESSION "@name@: 20 ticks in ")
