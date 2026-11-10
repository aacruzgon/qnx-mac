# Settings shared by qnx-mac and its compiler drivers. Each one can be overridden from the environment.
# shellcheck shell=bash disable=SC2034  # used by the scripts that source this file

QNX_MAC_HOME="${QNX_MAC_HOME:-$HOME/.qnx-mac}"

# The QNX 8.0 target files (headers, aarch64le libraries, GCC runtime objects) that `qnx-mac setup`
# copies from your licensed SDP. They never go in this repository.
QNX_MAC_SYSROOT="${QNX_MAC_SYSROOT:-$QNX_MAC_HOME/qnx800}"

# Stock LLVM from Homebrew: `brew install llvm lld`.
QNX_MAC_LLVM="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}"
QNX_MAC_LLD="${QNX_MAC_LLD:-/opt/homebrew/opt/lld}"

# The SDP host tools (Software Center, mkifs, mkqnximage, qcc) exist only for x86-64 Linux and
# Windows, so they run in a slim container. The installed SDP and its license live in a volume.
QNX_MAC_IMAGE="${QNX_MAC_IMAGE:-qnx-mac-tools:8.0}"
QNX_MAC_VOLUME="${QNX_MAC_VOLUME:-qnx-mac-sdp}"
QNX_MAC_PLATFORM="linux/amd64"
