# demo: a QNX resource manager, from qnx-mac new resmgr (the spike in docs/design/new.md).
#
#   eval "$(qnx-mac env)"
#   cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE="$QNX_MAC_CMAKE_TOOLCHAIN"
#   cmake --build build
#   ctest --test-dir build --output-on-failure    # runs the test on QNX with qnx-mac run
cmake_minimum_required(VERSION 3.24)
project(demo C)

if(NOT CMAKE_SYSTEM_NAME STREQUAL "QNX")
  message(FATAL_ERROR "demo builds for QNX: configure with -DCMAKE_TOOLCHAIN_FILE=<qnx-mac>/share/qnx-mac/qnx-mac.toolchain.cmake")
endif()

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_EXTENSIONS ON)    # QNX's headers declare some functions only with gnu11
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)    # for clangd, with the .clangd that qnx-mac editor writes
add_compile_options(-Wall -Wextra -g)

add_executable(demo src/demo.c)
target_include_directories(demo PRIVATE include)

add_executable(demo_test tests/demo_test.c)
target_include_directories(demo_test PRIVATE include)

# The test runs on QNX: qnx-mac run installs the server next to it with --file. In the persistent
# VM (qnx-mac vm start) a run takes about a second; without it each run boots QNX.
enable_testing()
get_filename_component(QNX_MAC_BIN "${CMAKE_C_COMPILER}" DIRECTORY)
add_test(NAME demo_test COMMAND "${QNX_MAC_BIN}/qnx-mac" run --timeout 120 --file $<TARGET_FILE:demo> $<TARGET_FILE:demo_test>)
