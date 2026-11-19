#!/bin/bash
# Check share/qnx-mac/qnx-mac.toolchain.cmake with the small project in tests/cmake: an executable, a
# static library, a shared library and find_library(socket), with Makefiles and Ninja if available.
# Needs cmake and the target files, but no QNX target. With --target, also runs the program on QNX
# in QEMU, as tests/target-tests.sh does. Exits 0 when every check passes; skips if cmake isn't
# installed.
set -euo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT

# The physical path: the drivers and `qnx-mac env` name their own files with readlink -f, so a
# checkout reached through a symlink must compare as the same directory.
root="$(cd "$(dirname "$0")/.." && pwd -P)"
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
# qnx-mac's own settings pass through: the toolchain file and the drivers must find the same target
# files as $sysroot.
for setting in QNX_MAC_HOME QNX_MAC_SYSROOT QNX_MAC_LLVM QNX_MAC_LLD; do
  [[ -z "${!setting:-}" ]] || clean_env+=("$setting=${!setting}")
done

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

# pkg-config packages on the Mac, one for each way pkg-config could be pointed at them: the
# environment's PKG_CONFIG_PATH and PKG_CONFIG_LIBDIR, and the prefix in CMAKE_PREFIX_PATH. The
# toolchain file must keep all three out.
# write_pc <file> <name>: a pkg-config file for a package whose headers are on the Mac.
write_pc() {
  mkdir -p "$(dirname "$1")"
  # shellcheck disable=SC2016 # ${prefix} is pkg-config's, not the shell's
  printf 'prefix=%s\nincludedir=${prefix}/include\n\nName: %s\nDescription: test\nVersion: 1.0\nCflags: -I${includedir}\n' \
    "$work/mac-prefix" "$2" > "$1"
}
write_pc "$work/mac-pc-path/qnxmac-mac-path.pc" qnxmac-mac-path
write_pc "$work/mac-pc-libdir/qnxmac-mac-libdir.pc" qnxmac-mac-libdir
write_pc "$work/mac-prefix/lib/pkgconfig/qnxmac-mac-prefix.pc" qnxmac-mac-prefix

configure_and_build() {
  "${clean_env[@]}" PKG_CONFIG_PATH="$work/mac-pc-path" PKG_CONFIG_LIBDIR="$work/mac-pc-libdir" \
    cmake -G "$generator" -S "$root/tests/cmake" -B "$build" \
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

# Each Mac package is unfound. pkg-config must have been found, or this would prove nothing.
no_mac_pkg_config() {
  [[ "$(result PKG_CONFIG_FOUND)" == TRUE || "$(result PKG_CONFIG_FOUND)" == 1 ]] ||
    { echo "pkg-config wasn't found: brew install pkgconf"; return 1; }
  not_found_on_the_mac "MAC_PC_$1_FOUND"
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
  check "$generator: pkg-config finds no package in PKG_CONFIG_PATH" no_mac_pkg_config PATH
  check "$generator: pkg-config finds no package in PKG_CONFIG_LIBDIR" no_mac_pkg_config LIBDIR
  check "$generator: pkg-config finds no package in a CMAKE_PREFIX_PATH prefix" no_mac_pkg_config PREFIX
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

# configure_with <build dir> <setting>...: configure the project with settings of qnx-mac's.
# Settings that start with -D go to cmake, the others to its environment.
configure_with() {
  local dir="$1" setting settings=() options=()
  shift
  for setting in "$@"; do
    if [[ "$setting" == -D* ]]; then options+=("$setting"); else settings+=("$setting"); fi
  done
  "${clean_env[@]}" ${settings[@]+"${settings[@]}"} cmake -G "Unix Makefiles" -S "$root/tests/cmake" -B "$dir" \
    -DCMAKE_TOOLCHAIN_FILE="$toolchain" ${options[@]+"${options[@]}"}
}

# QNX_MAC_SYSROOT and QNX_MAC_HOME set the target files as in libexec/qnx-mac/config.sh; an empty
# QNX_MAC_SYSROOT counts as unset.
moved_sysroot() {
  ln -s "$sysroot" moved-sysroot && configure_with moved "QNX_MAC_SYSROOT=$work/moved-sysroot"
  build="$work/moved"
  [[ "$(result SOCKET_LIBRARY)" == "$work/moved-sysroot/target/qnx/"* ]]
}
check "QNX_MAC_SYSROOT moves the target files" moved_sysroot

moved_home() {
  mkdir -p fake-home && ln -s "$sysroot" fake-home/qnx800 &&
    configure_with moved-home "QNX_MAC_HOME=$work/fake-home" QNX_MAC_SYSROOT=
  build="$work/moved-home"
  [[ "$(result SOCKET_LIBRARY)" == "$work/fake-home/qnx800/target/qnx/"* ]]
}
check "QNX_MAC_HOME moves the default" moved_home

# A package in the target files is found, with its paths under them. The SDP has no .pc files, so
# this uses a copy of the sysroot made of links, with one added.
# shellcheck disable=SC2016 # ${prefix} is pkg-config's, not the shell's
target_pkg_config() {
  local dir="$work/pc-sysroot/target/qnx" entry
  mkdir -p "$dir/aarch64le/usr/lib" || return 1
  ln -s "$sysroot/gcc" "$work/pc-sysroot/gcc" && ln -s "$sysroot/target/qnx/usr" "$dir/usr" &&
    ln -s "$sysroot/target/qnx/aarch64le/lib" "$dir/aarch64le/lib" || return 1
  for entry in "$sysroot/target/qnx/aarch64le/usr/lib"/*; do
    ln -s "$entry" "$dir/aarch64le/usr/lib/" || return 1
  done
  mkdir -p "$dir/aarch64le/usr/lib/pkgconfig" &&
    printf 'prefix=/usr\nincludedir=${prefix}/include/qnxmac\n\nName: t\nDescription: test\nVersion: 1.0\nCflags: -I${includedir}\n' \
      > "$dir/aarch64le/usr/lib/pkgconfig/qnxmac-target.pc" &&
    configure_with pc-target "QNX_MAC_SYSROOT=$work/pc-sysroot" || return 1
  build="$work/pc-target"
  echo "TARGET_PC_FOUND=$(result TARGET_PC_FOUND) TARGET_PC_INCLUDE_DIRS=$(result TARGET_PC_INCLUDE_DIRS)"
  [[ "$(result TARGET_PC_FOUND)" == 1 && "$(result TARGET_PC_INCLUDE_DIRS)" == "$dir/usr/include/qnxmac" ]]
}
check "pkg-config finds a package in the target files" target_pkg_config

missing_sysroot() {
  local log
  log="$(configure_with bad "QNX_MAC_SYSROOT=$work/no-such-sysroot" 2>&1)" && return 1
  grep -q "QNX target files not found" <<< "$log"
}
check "a missing sysroot gives a clear error" missing_sysroot

# The qnx-coverage presets of qnx-mac new's projects: a build in build-coverage/ with Clang's
# source-based coverage and atomic counters, linked with the profile runtime, and a test preset that
# sends the tests' profiles to build-coverage/coverage. The runtime is built in a home of this
# test's own from QNX_MAC_COVERAGE_SOURCES; without it, an empty archive stands in for it
# (QNX_MAC_COVERAGE_RUNTIME), which links but writes no profile, and the run on QNX is skipped.
coverage_home="$work/coverage-home"
coverage_runtime=""
if [[ -n "${QNX_MAC_COVERAGE_SOURCES:-}" ]]; then
  coverage_runtime="$(QNX_MAC_SYSROOT="$sysroot" QNX_MAC_HOME="$coverage_home" "$root/libexec/qnx-mac/coverage-runtime" --quiet)" ||
    coverage_runtime=""
else
  "$bin/qnx-ar" rcs "$work/empty-runtime.a" && coverage_runtime="$work/empty-runtime.a"
fi
coverage_project="$work/cov-project"
"$bin/qnx-mac" new --no-editor --no-configure c covproj "$coverage_project" >/dev/null 2>&1
# Runs a command in the generated project with the runtime and the target files. Usage: in_project <command...>
in_project() {
  (cd "$coverage_project" && QNX_MAC_SYSROOT="$sysroot" QNX_MAC_HOME="$coverage_home" QNX_MAC_COVERAGE_RUNTIME="$coverage_runtime" "$@")
}
coverage_preset() {
  [[ -f "$coverage_runtime" ]] || { echo "no runtime"; return 1; }
  in_project cmake --preset qnx-coverage >/dev/null && in_project cmake --build --preset qnx-coverage >/dev/null || return 1
  local program="$coverage_project/build-coverage/covproj" sections flags
  sections="$("${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/llvm-readelf" -S "$program")"
  flags="$(sed -n 's/^CMAKE_C_FLAGS:STRING=//p' "$coverage_project/build-coverage/CMakeCache.txt")"
  echo "flags: $flags"
  [[ "$sections" == *__llvm_prf_cnts* && "$sections" == *__llvm_covfun* &&
    "$flags" == "-fprofile-instr-generate -fcoverage-mapping -fprofile-update=atomic" && ! -e "$coverage_project/build" ]]
}
check "the qnx-coverage preset configures and builds with coverage, in build-coverage" coverage_preset
coverage_test_preset() {
  local listed
  listed="$(in_project ctest --preset qnx-coverage --show-only=json-v1)" || return 1
  perl -MJSON::PP -e 'local $/; my $r = decode_json(<STDIN>); my @t = @{ $r->{tests} };
    my @env = map { my ($e) = grep { $_->{name} eq "ENVIRONMENT" } @{ $_->{properties} // [] }; $e ? @{ $e->{value} } : () } @t;
    print scalar(@t), " tests\n", join("\n", @env), "\n"' <<< "$listed" > "$work/cov-tests.txt"
  cat "$work/cov-tests.txt"
  # The test preset's environment is ctest's own, which each test inherits: qnx-mac run reads it.
  in_project ctest --preset qnx-coverage -N >/dev/null &&
    grep -q '"QNX_MAC_COVERAGE"' "$coverage_project/CMakePresets.json" &&
    perl -MJSON::PP -e 'local $/; my $p = decode_json(<STDIN>); my ($t) = grep { $_->{name} eq "qnx-coverage" } @{ $p->{testPresets} };
      exit !($t && $t->{environment}{QNX_MAC_COVERAGE} eq q(${sourceDir}/build-coverage/coverage))' < "$coverage_project/CMakePresets.json"
}
check "the qnx-coverage test preset lists the tests, with QNX_MAC_COVERAGE" coverage_test_preset

if [[ "$run_on_qnx" == true ]]; then
  # The coverage preset's tests on QNX: each brings its profiles back into build-coverage/coverage,
  # and qnx-mac coverage report reports on all of them.
  coverage_ctest() {
    [[ -n "${QNX_MAC_COVERAGE_SOURCES:-}" ]] || { echo "skipped: no QNX_MAC_COVERAGE_SOURCES"; return 0; }
    (cd "$coverage_project" && ctest --preset qnx-coverage --output-on-failure) || return 1
    local report
    report="$("$bin/qnx-mac" coverage report "$coverage_project/build-coverage/coverage" --format json)" || return 1
    perl -MJSON::PP -e 'local $/; my $r = decode_json(<STDIN>); print "$r->{profiles} profiles, $r->{summary}{lines}{percent}% of lines\n";
      exit !($r->{profiles} >= 3 && $r->{summary}{lines}{covered} > 0)' <<< "$report"
  }
  check "the qnx-coverage preset's tests on QNX, reported together" coverage_ctest
  [[ -n "$build" ]] || build="$work/make"
  # The shared library is installed under its soname; its symlink's target comes along.
  output="$("$bin/qnx-mac" run --timeout 240 --file "$work/make/libshared_text.so.1" "$work/make/app")"
  printf '%s\n' "$output"
  run_output() {
    grep -qx 'cmake-test: cmake 42' <<< "$output"
  }
  check "the CMake program runs on QNX" run_output

  # README's recipe: qnx-mac run as CMAKE_CROSSCOMPILING_EMULATOR runs try_run and
  # check_c_source_runs on QNX, with the program's exit status and standard output.
  emulator() {
    # qnx-mac run needs the Mac's PATH: docker and QEMU, when no persistent VM is running.
    configure_with emulator "PATH=$PATH" "-DCMAKE_CROSSCOMPILING_EMULATOR=$bin/qnx-mac;run" || return 1
    build="$work/emulator"
    grep -E '^(TRY_RUN|RUNS_)' "$build/found.txt"
    [[ "$(result TRY_RUN_COMPILED)" == TRUE && "$(result TRY_RUN_STATUS)" == 5 &&
      "$(result TRY_RUN_STDOUT)" == "QNX 2 first second|" && "$(result RUNS_ON_QNX)" == 1 &&
      -z "$(result RUNS_WITH_FAILURE)" ]]
  }
  check "try_run and check_c_source_runs run on QNX with qnx-mac run as the emulator" emulator
fi

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "cmake: FAILED ${#failed[@]} of $((passed + ${#failed[@]}))"
  exit 1
fi
echo "cmake: PASS ($passed checks)"
