# Finds qnx-mac's CMake toolchain file and reads it, so that the project itself names no path on this
# Mac. CMakePresets.json uses this file as its toolchain file. It looks, in this order, at:
#
#   1. the QNX_MAC_CMAKE_TOOLCHAIN environment variable, which eval "$(qnx-mac env)" sets;
#   2. cmake/qnx-mac.local.cmake, which qnx-mac new wrote with the toolchain file of the qnx-mac that
#      made the project (a path on this Mac, so .gitignore keeps it out of version control);
#   3. qnx-mac on PATH.
#
# The toolchain file sets the compilers (qnx-clang, qnx-clang++), the QNX target files to search, and
# QNX_MAC_COMMAND, the qnx-mac that the tests run programs on QNX with.
if(NOT "$ENV{QNX_MAC_CMAKE_TOOLCHAIN}" STREQUAL "")
  set(_qnx_mac_toolchain "$ENV{QNX_MAC_CMAKE_TOOLCHAIN}")
elseif(EXISTS "${CMAKE_CURRENT_LIST_DIR}/qnx-mac.local.cmake")
  include("${CMAKE_CURRENT_LIST_DIR}/qnx-mac.local.cmake")
else()
  # CMake reads a toolchain file more than once, and find_program() doesn't search again for a
  # variable that is already set.
  unset(_qnx_mac_found)
  find_program(_qnx_mac_found qnx-mac NO_CACHE)
  if(_qnx_mac_found)
    file(REAL_PATH "${_qnx_mac_found}" _qnx_mac_real)
    get_filename_component(_qnx_mac_bin_dir "${_qnx_mac_real}" DIRECTORY)
    set(_qnx_mac_toolchain "${_qnx_mac_bin_dir}/../share/qnx-mac/qnx-mac.toolchain.cmake")
  endif()
endif()

if(NOT DEFINED _qnx_mac_toolchain)
  message(FATAL_ERROR "qnx-mac's toolchain file wasn't found. Run "
    "eval \"$(<your qnx-mac checkout>/bin/qnx-mac env)\" and configure again, or put qnx-mac's bin "
    "directory on PATH.")
elseif(NOT EXISTS "${_qnx_mac_toolchain}")
  message(FATAL_ERROR "qnx-mac's toolchain file ${_qnx_mac_toolchain} doesn't exist. If qnx-mac "
    "moved, run eval \"$(<your qnx-mac checkout>/bin/qnx-mac env)\" and configure again, or delete "
    "cmake/qnx-mac.local.cmake and put qnx-mac's bin directory on PATH.")
endif()
include("${_qnx_mac_toolchain}")
