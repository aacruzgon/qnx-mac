# Settings shared by qnx-mac and its compiler drivers. Each one can be overridden from the environment,
# except layout.sh's, which say where qnx-mac's own files are.
# shellcheck shell=bash disable=SC2034  # used by the scripts that source this file

# Where this qnx-mac's own files are: a checkout or an installation (QNX_MAC_STABLE_ROOT and the rest).
# shellcheck source=layout.sh
source "$(dirname "${BASH_SOURCE[0]}")/layout.sh"

QNX_MAC_HOME="${QNX_MAC_HOME:-$HOME/.qnx-mac}"
# Doubled and trailing slashes go (a QNX_MAC_HOME built from $TMPDIR has them): docker cleans them out
# of the paths it is given, so the image build, which takes this path off the front of its working
# directory, would look for it in the wrong place. (Variables for the slashes: bash 3.2 keeps the
# backslashes of an escaped replacement.)
qnx_mac_one=/ qnx_mac_two=//
while [[ "$QNX_MAC_HOME" == *"$qnx_mac_two"* ]]; do QNX_MAC_HOME="${QNX_MAC_HOME//$qnx_mac_two/$qnx_mac_one}"; done
[[ ${#QNX_MAC_HOME} -le 1 ]] || QNX_MAC_HOME="${QNX_MAC_HOME%/}"
unset qnx_mac_one qnx_mac_two

# The QNX 8.0 target files (headers, aarch64le libraries, GCC runtime objects) that `qnx-mac setup`
# copies from your licensed SDP. They never go in this repository.
QNX_MAC_SYSROOT="${QNX_MAC_SYSROOT:-$QNX_MAC_HOME/qnx800}"

# The core store, where qnx-mac run keeps a crashed program's core file and qnx-mac core reads them.
# A core holds the process's memory, so keep it outside every project. Tests point it at a store of
# their own, so that they never write to yours.
QNX_MAC_CORE_STORE="${QNX_MAC_CORE_STORE:-$QNX_MAC_HOME/cores}"

# Stock LLVM from Homebrew: `brew install llvm lld`.
QNX_MAC_LLVM="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}"
QNX_MAC_LLD="${QNX_MAC_LLD:-/opt/homebrew/opt/lld}"

# A compiler cache, or any other launcher, that qnx-clang and qnx-clang++ run each compile through:
# a command and its arguments separated by spaces (`ccache`, `sccache`, `kache`), given Clang's path
# and the whole command line, flags and SDP include directories included. Links and the drivers'
# questions (--version, --print-compile-flags) run without it. Empty: compile with Clang directly.
QNX_MAC_COMPILER_LAUNCHER="${QNX_MAC_COMPILER_LAUNCHER:-}"

# The SDP host tools (Software Center, mkifs, mkqnximage, qcc) exist only for x86-64 Linux and
# Windows, so they run in a slim container. The installed SDP and its license live in a volume.
QNX_MAC_DEFAULT_IMAGE=qnx-mac-tools:8.0
QNX_MAC_DEFAULT_VOLUME=qnx-mac-sdp
QNX_MAC_IMAGE="${QNX_MAC_IMAGE:-$QNX_MAC_DEFAULT_IMAGE}"
QNX_MAC_VOLUME="${QNX_MAC_VOLUME:-$QNX_MAC_DEFAULT_VOLUME}"
QNX_MAC_PLATFORM="linux/amd64"
