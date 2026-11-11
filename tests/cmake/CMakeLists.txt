# A small project that tests/cmake.sh builds with share/qnx-mac/qnx-mac.toolchain.cmake.
cmake_minimum_required(VERSION 3.24)
project(qnx_mac_cmake_test C CXX)

add_library(static_math STATIC static_math.c)
target_include_directories(static_math PUBLIC .)

add_library(shared_text SHARED shared_text.cpp)
set_target_properties(shared_text PROPERTIES VERSION 1.2.3 SOVERSION 1)
target_include_directories(shared_text PUBLIC .)

add_executable(app main.cpp)
target_link_libraries(app PRIVATE static_math shared_text)

# Programs that don't name libsocket. -lsocket from the toolchain file links it only where it's used.
add_executable(no_sockets no_sockets.c)
add_executable(with_sockets with_sockets.c)

# Whole-archive linking: a static library whose only object registers itself and that nothing
# references. It stays in the program only with WHOLE_ARCHIVE.
add_library(force_loaded STATIC force_loaded.c)
add_executable(whole whole.c)
target_link_libraries(whole PRIVATE "$<LINK_LIBRARY:WHOLE_ARCHIVE,force_loaded>")
add_executable(not_whole whole.c)
target_link_libraries(not_whole PRIVATE force_loaded)

# Finding libraries and headers. The results go in a file for the test to check.
find_library(SOCKET_LIBRARY socket)
find_library(C_LIBRARY c)
find_library(ZLIB_FROM_FIND z)
find_library(MAC_ONLY_LIBRARY objc)
find_library(MAC_FRAMEWORK CoreFoundation)
find_path(STDIO_DIR stdio.h)
find_path(NEUTRINO_DIR sys/neutrino.h)
find_path(MAC_ONLY_HEADER mach-o/dyld.h)
find_package(ZLIB)
# In a prefix on the Mac that tests/cmake.sh makes and passes in CMAKE_PREFIX_PATH: never found.
find_library(MAC_PREFIX_LIBRARY maconly)
find_path(MAC_PREFIX_HEADER maconly.h)
find_package(MacOnly QUIET CONFIG)
find_package(Threads REQUIRED)
# pkg-config packages: tests/cmake.sh puts Mac ones in PKG_CONFIG_PATH, PKG_CONFIG_LIBDIR and the
# CMAKE_PREFIX_PATH prefix, which must stay unfound, and a target one in a copy of the sysroot.
find_package(PkgConfig QUIET)
if(PKG_CONFIG_FOUND)
  pkg_check_modules(MAC_PC_PATH QUIET qnxmac-mac-path)
  pkg_check_modules(MAC_PC_LIBDIR QUIET qnxmac-mac-libdir)
  pkg_check_modules(MAC_PC_PREFIX QUIET qnxmac-mac-prefix)
  pkg_check_modules(TARGET_PC QUIET qnxmac-target)
endif()

# The configure checks Linux-style projects use: they link -lsocket through the toolchain file.
include(CheckFunctionExists)
include(CheckSymbolExists)
check_function_exists(socket HAVE_SOCKET_FUNCTION)
check_symbol_exists(socket "sys/socket.h" HAVE_SOCKET_SYMBOL)

if(SOCKET_LIBRARY)
  add_executable(named_socket with_sockets.c)
  target_link_libraries(named_socket PRIVATE "${SOCKET_LIBRARY}")
endif()

# With qnx-mac run as the emulator, as README describes: try_run and check_c_source_runs run on QNX.
# tests/cmake.sh --target configures it so. Without an emulator, CMake refuses them when
# cross-compiling.
if(CMAKE_CROSSCOMPILING_EMULATOR)
  include(CheckCSourceRuns)
  try_run(TRY_RUN_STATUS TRY_RUN_COMPILED SOURCES "${CMAKE_SOURCE_DIR}/try_run.c" ARGS first second
    RUN_OUTPUT_STDOUT_VARIABLE TRY_RUN_STDOUT)
  check_c_source_runs("#include <sys/neutrino.h>\nint main(void) { return ChannelCreate(0) == -1; }" RUNS_ON_QNX)
  check_c_source_runs("int main(void) { return 3; }" RUNS_WITH_FAILURE)
  string(REPLACE "\n" "|" TRY_RUN_STDOUT "${TRY_RUN_STDOUT}")
endif()

set(results "")
foreach(name SOCKET_LIBRARY C_LIBRARY ZLIB_FROM_FIND ZLIB_FOUND ZLIB_LIBRARIES ZLIB_INCLUDE_DIRS
    MAC_ONLY_LIBRARY MAC_FRAMEWORK MAC_PREFIX_LIBRARY MAC_PREFIX_HEADER MacOnly_FOUND STDIO_DIR NEUTRINO_DIR MAC_ONLY_HEADER CMAKE_THREAD_LIBS_INIT
    HAVE_SOCKET_FUNCTION HAVE_SOCKET_SYMBOL CMAKE_C_COMPILER CMAKE_CXX_COMPILER CMAKE_AR CMAKE_C_COMPILER_ID
    PKG_CONFIG_FOUND MAC_PC_PATH_FOUND MAC_PC_LIBDIR_FOUND MAC_PC_PREFIX_FOUND TARGET_PC_FOUND
    TARGET_PC_INCLUDE_DIRS TRY_RUN_COMPILED TRY_RUN_STATUS TRY_RUN_STDOUT RUNS_ON_QNX RUNS_WITH_FAILURE)
  string(APPEND results "${name}=${${name}}\n")
endforeach()
file(WRITE "${CMAKE_BINARY_DIR}/found.txt" "${results}")
