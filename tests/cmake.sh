#!/bin/bash
# Check share/qnx-mac/qnx-mac.toolchain.cmake with the small project in tests/cmake: an executable, a
# static library, a shared library and find_library(socket), with Makefiles and Ninja if available.
# Needs cmake and the target files, but no QNX target. With --target, also runs the program on QNX
# in QEMU, as tests/target-tests.sh does. Exits 0 when every check passes; skips if cmake isn't
# installed.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
bin="$root/bin"
toolchain="$root/share/qnx-mac/qnx-mac.toolchain.cmake"
run_on_qnx=false
[[ "${1:-}" != --target ]] || run_on_qnx=true

if ! command -v cmake >/dev/null; then
  echo "cmake: SKIP (cmake isn't installed: brew install cmake)"
  exit 0
fi
cmake_version="$(cmake --version | sed -n 's/^cmake version //p')"
if [[ "$(printf '3.24\n%s\n' "$cmake_version" | sort -t. -k1,1n -k2,2n | head -1)" != 3.24 ]]; then
  echo "cmake: SKIP (cmake $cmake_version is older than 3.24, which \$<LINK_LIBRARY:...> needs)"
  exit 0
fi
sysroot="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}"
sysroot="$(cd "$sysroot" && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

passed=0
failed=()
# check <name> <command...>: run the command in the work directory and record the result.
check() {
  local name="$1"
  shift
  if (cd "$work" && "$@") > "$work/log" 2>&1; then
    passed=$((passed + 1))
    echo "ok   $name"
  else
    failed+=("$name")
    echo "FAIL $name"
    sed 's/^/     /' "$work/log"
  fi
}

# Everything CMake runs goes through this: only what cmake and the generators need is on PATH, so
# the toolchain file must find the drivers itself. Append NAME=VALUE settings, then the command.
tools_path="$(dirname "$(command -v cmake)"):/usr/bin:/bin"
if command -v ninja >/dev/null; then
  tools_path="$(dirname "$(command -v ninja)"):$tools_path"
fi
clean_env=(env -i HOME="$HOME" PATH="$tools_path" TMPDIR="${TMPDIR:-/tmp}")

# qnx-mac env is how a user finds the file without knowing where qnx-mac is.
toolchain_from_env() {
  local exports path
  exports="$("$bin/qnx-mac" env)"
  path="$(sed -n 's/^export QNX_MAC_CMAKE_TOOLCHAIN=//p' <<< "$exports")"
  eval "path=$path"
  [[ "$path" == "$toolchain" && -f "$path" ]]
}
check "qnx-mac env prints the toolchain file" toolchain_from_env

no_driver_on_path() {
  ! "${clean_env[@]}" /bin/sh -c 'command -v qnx-clang'
}
check "qnx-clang isn't on the PATH the builds use" no_driver_on_path

needed() {
  "$bin/qnx-readelf" -d "$1" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'
}

# The value of a variable the project wrote to found.txt. Reads $build.
result() {
  sed -n "s/^$1=//p" "$build/found.txt"
}

# The checks below read the current generator and build directory.
generator=""
build=""

# A prefix on the Mac with a library, a header and a CMake package, which CMAKE_PREFIX_PATH asks every
# find_ command to search. The ONLY modes must keep them out, even when the project asks.
mkdir -p "$work/mac-prefix/lib/cmake/MacOnly" "$work/mac-prefix/include"
: > "$work/mac-prefix/lib/libmaconly.a"
: > "$work/mac-prefix/include/maconly.h"
: > "$work/mac-prefix/lib/cmake/MacOnly/MacOnlyConfig.cmake"

configure_and_build() {
  "${clean_env[@]}" cmake -G "$generator" -S "$root/tests/cmake" -B "$build" \
    -DCMAKE_TOOLCHAIN_FILE="$toolchain" -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$work/mac-prefix"
  "${clean_env[@]}" cmake --build "$build"
}

is_under_target() {
  local value
  value="$(result "$1")"
  echo "$1=$value"
  [[ "$value" == "$sysroot"/target/qnx/* ]]
}

zlib_package_found() {
  local found libraries
  found="$(result ZLIB_FOUND)"
  libraries="$(result ZLIB_LIBRARIES)"
  echo "ZLIB_FOUND=$found ZLIB_LIBRARIES=$libraries"
  [[ ("$found" == 1 || "$found" == TRUE) && "$libraries" == "$sysroot"/target/qnx/* ]]
}

not_found_on_the_mac() {
  local value
  value="$(result "$1")"
  echo "$1=$value"
  [[ "$value" == *NOTFOUND* || -z "$value" || "$value" == 0 ]]
}

socket_detected() {
  [[ "$(result HAVE_SOCKET_FUNCTION)" == 1 && "$(result HAVE_SOCKET_SYMBOL)" == 1 ]]
}

drivers_from_toolchain() {
  [[ "$(result CMAKE_C_COMPILER)" == "$bin/qnx-clang" && "$(result CMAKE_CXX_COMPILER)" == "$bin/qnx-clang++" &&
    "$(result CMAKE_AR)" == "$bin/qnx-ar" && "$(result CMAKE_C_COMPILER_ID)" == Clang ]]
}

no_dt_needed_socket() {
  local list
  list="$(needed "$build/no_sockets")"
  echo "$list"
  [[ "$list" != *libsocket* ]]
}

dt_needed_socket() {
  local list
  list="$(needed "$build/$1")"
  echo "$list"
  [[ "$list" == *libsocket.so* ]]
}

library_soname() {
  local list soname
  list="$(needed "$build/app")"
  soname="$("$bin/qnx-readelf" -d "$build/libshared_text.so" | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p')"
  echo "soname=$soname needed=$list"
  [[ "$soname" == libshared_text.so.1 && "$list" == *libshared_text.so.1* ]]
}

static_archive() {
  local symbols
  [[ -f "$build/libstatic_math.a" ]] && symbols="$("$bin/qnx-nm" "$build/libstatic_math.a")" &&
    grep -q ' T triple$' <<< "$symbols"
}

whole_archive() {
  local whole not_whole
  whole="$("$bin/qnx-nm" "$build/whole")"
  not_whole="$("$bin/qnx-nm" "$build/not_whole")"
  grep -q ' registered_count$' <<< "$whole" && ! grep -q ' registered_count$' <<< "$not_whole"
}

check_generator() {
  generator="$1"
  build="$work/$2"
  check "$generator: configure and build with only the toolchain file" configure_and_build
  check "$generator: find_library(socket) is in the target files" is_under_target SOCKET_LIBRARY
  check "$generator: find_library(c) is in the target files" is_under_target C_LIBRARY
  check "$generator: find_library(z) is in the target files" is_under_target ZLIB_FROM_FIND
  check "$generator: find_path(stdio.h) is in the target files" is_under_target STDIO_DIR
  check "$generator: find_path(sys/neutrino.h) is in the target files" is_under_target NEUTRINO_DIR
  check "$generator: find_package(ZLIB) finds the target's zlib" zlib_package_found
  check "$generator: find_library(objc), which only the Mac has, finds nothing" not_found_on_the_mac MAC_ONLY_LIBRARY
  check "$generator: find_library(CoreFoundation) finds no framework" not_found_on_the_mac MAC_FRAMEWORK
  check "$generator: find_library in a Mac prefix finds nothing" not_found_on_the_mac MAC_PREFIX_LIBRARY
  check "$generator: find_path in a Mac prefix finds nothing" not_found_on_the_mac MAC_PREFIX_HEADER
  check "$generator: find_package in a Mac prefix finds nothing" not_found_on_the_mac MacOnly_FOUND
  check "$generator: find_path(mach-o/dyld.h) finds nothing" not_found_on_the_mac MAC_ONLY_HEADER
  check "$generator: check_function_exists(socket) links libsocket" socket_detected
  check "$generator: the compiler and tools are qnx-mac's" drivers_from_toolchain
  check "$generator: a program without sockets has no DT_NEEDED for libsocket" no_dt_needed_socket
  check "$generator: a Linux-style program that calls socket() links libsocket" dt_needed_socket with_sockets
  check "$generator: a program given \${SOCKET_LIBRARY} links libsocket" dt_needed_socket named_socket
  check "$generator: the shared library has a soname and the program names it" library_soname
  check "$generator: the static library is an ELF archive with its symbol" static_archive
  check "$generator: WHOLE_ARCHIVE keeps an unreferenced object" whole_archive
}

check_generator "Unix Makefiles" make
if command -v ninja >/dev/null; then
  check_generator Ninja ninja
else
  echo "skip Ninja (ninja isn't installed)"
fi

# configure_with <setting> <build dir>: configure the project with a setting of qnx-mac's.
configure_with() {
  "${clean_env[@]}" "$1" cmake -G "Unix Makefiles" -S "$root/tests/cmake" -B "$2" \
    -DCMAKE_TOOLCHAIN_FILE="$toolchain"
}

# QNX_MAC_SYSROOT and QNX_MAC_HOME set the target files as in libexec/qnx-mac/config.sh.
moved_sysroot() {
  ln -s "$sysroot" moved-sysroot && configure_with "QNX_MAC_SYSROOT=$work/moved-sysroot" moved
  build="$work/moved"
  [[ "$(result SOCKET_LIBRARY)" == "$work/moved-sysroot/target/qnx/"* ]]
}
check "QNX_MAC_SYSROOT moves the target files" moved_sysroot

moved_home() {
  mkdir -p fake-home && ln -s "$sysroot" fake-home/qnx800 &&
    configure_with "QNX_MAC_HOME=$work/fake-home" moved-home
  build="$work/moved-home"
  [[ "$(result SOCKET_LIBRARY)" == "$work/fake-home/qnx800/target/qnx/"* ]]
}
check "QNX_MAC_HOME moves the default" moved_home

missing_sysroot() {
  local log
  log="$(configure_with "QNX_MAC_SYSROOT=$work/no-such-sysroot" bad 2>&1)" && return 1
  grep -q "QNX target files not found" <<< "$log"
}
check "a missing sysroot gives a clear error" missing_sysroot

if [[ "$run_on_qnx" == true ]]; then
  [[ -n "$build" ]] || build="$work/make"
  # The shared library is installed under its soname; its symlink's target comes along.
  output="$("$bin/qnx-mac" run --timeout 240 --file "$work/make/libshared_text.so.1" "$work/make/app")"
  printf '%s\n' "$output"
  run_output() {
    grep -qx 'cmake-test: cmake 42' <<< "$output"
  }
  check "the CMake program runs on QNX" run_output
fi

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "cmake: FAILED ${#failed[@]} of $((passed + ${#failed[@]}))"
  exit 1
fi
echo "cmake: PASS ($passed checks)"
