#!/bin/bash
# Runs the SDP's GDB for `qnx-mac debug`, in the tools container. Reaches the Mac's forwarded pdebug port
# by the first host name that answers, then starts GDB. Nothing may be written to standard output, which
# belongs to GDB: with --interpreter it is the protocol stream.
#
# Usage: gdb-session.sh <session file> <gdb argument...>
# Environment: QNX_MAC_DEBUG_PORT        the forwarded port on the Mac; empty for a core file (no connection)
#              QNX_MAC_DEBUG_PROBE_PORT  another port bound to the Mac's 127.0.0.1, used to find the host
#              QNX_MAC_DEBUG_HOST        a host name that reaches the Mac, tried first
#
# The session file holds GDB commands; "@HOST@" in it stands for the host name that was found.
set -uo pipefail

# shellcheck source=/dev/null  # from the SDP, in the container
source "$HOME/qnx800/qnxsdp-env.sh" >/dev/null 2>&1 || {
  echo "qnx-mac: the SDP isn't installed in this container's volume: run qnx-mac setup" >&2
  exit 126
}
session="$1"
shift

# host.docker.internal is Docker's documented name for the host: OrbStack and Docker Desktop provide it
# and forward it to ports bound to the Mac's 127.0.0.1, which is all the forward listens on. Colima
# and Lima use host.lima.internal.
if [[ -n "${QNX_MAC_DEBUG_PORT:-}" ]]; then
  found=""
  for candidate in ${QNX_MAC_DEBUG_HOST:-} host.docker.internal host.lima.internal; do
    # The connection goes to the VM's SSH port rather than the pdebug forward, which wants only GDB. The
    # timeout is for a name that resolves to an address that never answers.
    # shellcheck disable=SC2016  # expanded by the inner bash
    if timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$candidate" "$QNX_MAC_DEBUG_PROBE_PORT" </dev/null >/dev/null 2>&1; then
      found="$candidate"
      break
    fi
  done
  if [[ -z "$found" ]]; then
    echo "qnx-mac: GDB in the container can't reach the Mac's 127.0.0.1 (tried host.docker.internal and host.lima.internal). Set QNX_MAC_DEBUG_HOST to a name or address that reaches the Mac from a container." >&2
    exit 126
  fi
  sed "s/@HOST@/$found/g" "$session" > /tmp/qnx-mac-session.gdb
  session=/tmp/qnx-mac-session.gdb
fi

exec ntoaarch64-gdb -q -nx -x "$session" "$@"
