# CMake toolchain file for building QNX 8.0 aarch64le programs and libraries on Apple Silicon with
# qnx-mac. It finds the qnx-mac drivers relative to its own location, so you don't need
# `eval "$(qnx-mac env)"` first:
#
#   cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=<qnx-mac>/share/qnx-mac/qnx-mac.toolchain.cmake
#
# `qnx-mac env` prints the path as QNX_MAC_CMAKE_TOOLCHAIN.

set(CMAKE_SYSTEM_NAME QNX)
set(CMAKE_SYSTEM_VERSION 8.0.0)
set(CMAKE_SYSTEM_PROCESSOR aarch64)

get_filename_component(_qnx_mac_bin "${CMAKE_CURRENT_LIST_DIR}/../../bin" ABSOLUTE)
if(NOT EXISTS "${_qnx_mac_bin}/qnx-clang")
  message(FATAL_ERROR "qnx-mac: ${CMAKE_CURRENT_LIST_FILE}: no qnx-clang in ${_qnx_mac_bin}. "
    "Use the toolchain file of a qnx-mac checkout or installation.")
endif()

# The target files: the same defaults as libexec/qnx-mac/config.sh, and empty counts as unset.
if(NOT "$ENV{QNX_MAC_SYSROOT}" STREQUAL "")
  set(_qnx_mac_sysroot "$ENV{QNX_MAC_SYSROOT}")
elseif(NOT "$ENV{QNX_MAC_HOME}" STREQUAL "")
  set(_qnx_mac_sysroot "$ENV{QNX_MAC_HOME}/qnx800")
else()
  set(_qnx_mac_sysroot "$ENV{HOME}/.qnx-mac/qnx800")
endif()
if(NOT IS_DIRECTORY "${_qnx_mac_sysroot}/target/qnx/usr/include")
  message(FATAL_ERROR "qnx-mac: QNX target files not found in ${_qnx_mac_sysroot}. Run: qnx-mac setup")
endif()

# qnx-mac itself, for tests that run programs on QNX: add_test(NAME t COMMAND "${QNX_MAC_COMMAND}" run
# $<TARGET_FILE:t>). Not CMAKE_CROSSCOMPILING_EMULATOR, which would also run try_run checks on QNX.
set(QNX_MAC_COMMAND "${_qnx_mac_bin}/qnx-mac" CACHE FILEPATH "qnx-mac, which runs a program on QNX with qnx-mac run")

set(CMAKE_C_COMPILER "${_qnx_mac_bin}/qnx-clang")
set(CMAKE_CXX_COMPILER "${_qnx_mac_bin}/qnx-clang++")
foreach(_qnx_mac_tool ar ranlib strip nm objcopy objdump readelf)
  string(TOUPPER "${_qnx_mac_tool}" _qnx_mac_var)
  set("CMAKE_${_qnx_mac_var}" "${_qnx_mac_bin}/qnx-${_qnx_mac_tool}" CACHE FILEPATH "qnx-${_qnx_mac_tool}, from qnx-mac")
endforeach()

# Look for libraries, headers and packages under the target files and never on the Mac. The modes
# need a root to search: without CMAKE_FIND_ROOT_PATH, ONLY finds nothing. Headers are in target/qnx
# (usr/include), libraries in target/qnx/aarch64le (lib, usr/lib). Programs (cmake, ninja) stay the
# Mac's: they run here. A project's own -DCMAKE_FIND_ROOT_PATH is kept for its own dependencies.
list(APPEND CMAKE_FIND_ROOT_PATH "${_qnx_mac_sysroot}/target/qnx/aarch64le" "${_qnx_mac_sysroot}/target/qnx")
list(REMOVE_DUPLICATES CMAKE_FIND_ROOT_PATH)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
# pkg-config is the Mac's, and would otherwise report the Mac's packages: point it at the target
# files only. PKG_CONFIG_LIBDIR replaces its default directories. PKG_CONFIG_PATH and the
# <prefix>/lib/pkgconfig directories that FindPkgConfig adds for CMAKE_PREFIX_PATH come before them,
# so a Homebrew directory in either would win, with paths that PKG_CONFIG_SYSROOT_DIR then sends
# nowhere. Clear the one and turn the other off.
set(ENV{PKG_CONFIG_LIBDIR} "${_qnx_mac_sysroot}/target/qnx/aarch64le/usr/lib/pkgconfig")
set(ENV{PKG_CONFIG_SYSROOT_DIR} "${_qnx_mac_sysroot}/target/qnx")
set(ENV{PKG_CONFIG_PATH} "")
set(PKG_CONFIG_USE_CMAKE_PREFIX_PATH OFF)

# QNX puts the socket API in libsocket, which projects written for Linux never link. --as-needed adds
# a DT_NEEDED for it only to a program or library that uses it. The _INIT variables give the default
# for CMAKE_<LANG>_STANDARD_LIBRARIES, which a project can still change.
set(CMAKE_C_STANDARD_LIBRARIES_INIT "-Wl,--as-needed -lsocket -Wl,--no-as-needed")
set(CMAKE_CXX_STANDARD_LIBRARIES_INIT "-Wl,--as-needed -lsocket -Wl,--no-as-needed")

# $<LINK_LIBRARY:WHOLE_ARCHIVE,...> has no default on QNX.
set(CMAKE_LINK_LIBRARY_USING_WHOLE_ARCHIVE "LINKER:--whole-archive" "<LINK_ITEM>" "LINKER:--no-whole-archive")
set(CMAKE_LINK_LIBRARY_USING_WHOLE_ARCHIVE_SUPPORTED TRUE)
set(CMAKE_LINK_LIBRARY_WHOLE_ARCHIVE_ATTRIBUTES LIBRARY_TYPE=STATIC DEDUPLICATION=YES OVERRIDE=DEFAULT)
