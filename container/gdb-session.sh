#!/bin/bash
# Runs the SDP's GDB for `qnx-mac debug`, in the tools container. GDB reaches pdebug on QNX through an
# ssh it starts itself, here in the container, to the VM's SSH port on the Mac: `target qnx | ssh -W`.
# Nothing listens for pdebug anywhere, so no other process, on the Mac or here, can connect to it
# first. Nothing may be written to standard output, which belongs to GDB: with --interpreter it is the
# protocol stream.
#
# Usage: gdb-session.sh <session file> <gdb argument...>
# Environment: QNX_MAC_DEBUG_GUEST_PORT  pdebug's port on QNX; empty for a core file (no connection)
#              QNX_MAC_DEBUG_SSH_PORT    the VM's SSH port on the Mac's 127.0.0.1
#              QNX_MAC_DEBUG_SSH_USER    the user to log in to QNX as
#              QNX_MAC_DEBUG_SSH_DIR     a read-only directory with the VM's key (id_ed25519) and known_hosts
#              QNX_MAC_DEBUG_HOST        a host name that reaches the Mac, tried first
#              QNX_MAC_DEBUG_STATUS_FILE where gdb-run.pl writes the signal that ended GDB, if one did
#
# "@TARGET@" in the session file stands for the connection to pdebug. A file named connected.gdb next
# to it, if there is one, runs after it: it checks that GDB did connect.
set -uo pipefail

# shellcheck source=/dev/null  # from the SDP, in the container
source "$HOME/qnx800/qnxsdp-env.sh" >/dev/null 2>&1 || {
  echo "qnx-mac: the SDP isn't installed in this container's volume: run qnx-mac setup" >&2
  exit 126
}
session="$1"
shift
check="$(dirname "$session")/connected.gdb"

# host.docker.internal is Docker's documented name for the host: OrbStack and Docker Desktop provide it
# and forward it to ports bound to the Mac's 127.0.0.1, which is all QEMU's SSH port listens on. Colima
# and Lima use host.lima.internal.
if [[ -n "${QNX_MAC_DEBUG_GUEST_PORT:-}" ]]; then
  found=""
  for candidate in ${QNX_MAC_DEBUG_HOST:-} host.docker.internal host.lima.internal; do
    # The timeout is for a name that resolves to an address that never answers.
    # shellcheck disable=SC2016  # expanded by the inner bash
    if timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$candidate" "$QNX_MAC_DEBUG_SSH_PORT" </dev/null >/dev/null 2>&1; then
      found="$candidate"
      break
    fi
  done
  if [[ -z "$found" ]]; then
    echo "qnx-mac: GDB in the container can't reach the Mac's 127.0.0.1 (tried host.docker.internal and host.lima.internal). Set QNX_MAC_DEBUG_HOST to a name or address that reaches the Mac from a container." >&2
    exit 126
  fi
  # The VM's host key was recorded for 127.0.0.1 and its port; HostKeyAlias checks the same key under
  # another name. No other ssh setup is read, and the key and known_hosts stay read-only.
  dir="$QNX_MAC_DEBUG_SSH_DIR"
  target="| ssh -F /dev/null -i $dir/id_ed25519 -o IdentitiesOnly=yes -o IdentityAgent=none"
  target+=" -o PasswordAuthentication=no -o BatchMode=yes -o UserKnownHostsFile=$dir/known_hosts"
  target+=" -o GlobalKnownHostsFile=/dev/null -o HostKeyAlias=[127.0.0.1]:$QNX_MAC_DEBUG_SSH_PORT"
  target+=" -o StrictHostKeyChecking=yes -o LogLevel=ERROR -o ConnectTimeout=10 -o ServerAliveInterval=15"
  target+=" -p $QNX_MAC_DEBUG_SSH_PORT -W 127.0.0.1:$QNX_MAC_DEBUG_GUEST_PORT $QNX_MAC_DEBUG_SSH_USER@$found"
  copy="$(mktemp)"
  sed "s#@TARGET@#$target#g" "$session" > "$copy"
  session="$copy"
fi

# GDB runs as a child of gdb-run.pl, which tells a crash from an exit (see there): never as PID 1.
run=(perl "$(dirname "${BASH_SOURCE[0]}")/gdb-run.pl" ntoaarch64-gdb -q -nx -x "$session")
[[ ! -f "$check" ]] || run+=(-x "$check")
exec "${run[@]}" "$@"
