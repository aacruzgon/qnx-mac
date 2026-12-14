cmake_minimum_required(VERSION 3.24)
project(memo LANGUAGES C)

set(CMAKE_C_STANDARD 11)
# gnu11 rather than c11: QNX's headers declare some functions only outside strict ISO C.
set(CMAKE_C_EXTENSIONS ON)
add_compile_options(-Wall -Wextra)
include_directories(include)
add_executable(memo src/memo.c)
add_executable(memo_client src/memo_client.c)
add_executable(memo_test tests/memo_test.c)

# ctest runs the test on QNX with qnx-mac run, which copies the server and the client next to it.
enable_testing()
add_test(NAME memo_test
  COMMAND "${QNX_MAC_COMMAND}" run --timeout 300
    --file $<TARGET_FILE:memo> --file $<TARGET_FILE:memo_client> $<TARGET_FILE:memo_test>)
