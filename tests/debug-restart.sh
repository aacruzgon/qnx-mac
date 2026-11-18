#!/bin/bash
# Checks qnx-mac debug on real QNX 8.0 in QEMU when the files it gives GDB's container have just been
# replaced on the Mac: the first session right after vm stop and vm start (a new known_hosts, which
# the container runtime could mount as the removed file: "Host key verification failed"), and a
# program whose directory was removed and built again just before the session ("No such file or
# directory"). Starts its own persistent VM in QNX_MAC_HOME (and won't run if one is up there), and
# restarts it. Needs the installed SDP. Takes a few minutes.
#
# QNX_MAC_TEST_ROUNDS (default 2) is how many times each case runs; QNX_MAC_TEST_REBUILD_GAP (default
# 12) the seconds between removing the program's directory and building it again.
set -uo pipefail
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests/debug-restart"
qnx_mac="$root/bin/qnx-mac"
rounds="${QNX_MAC_TEST_ROUNDS:-2}"
gap="${QNX_MAC_TEST_REBUILD_GAP:-12}"
failures=0
# Tests never write to the person's core store (see debug-tests.sh).
user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null)"
export QNX_MAC_CORE_STORE="$root/build/tests/debug-restart-cores"
rm -rf "$QNX_MAC_CORE_STORE"
vm_dir="${QNX_MAC_HOME:-$HOME/.qnx-mac}/vm/persistent"

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}
# Usage: session <name> <program>: a session that breaks in a thread and lists the source there, then
# the checks that it stopped at the breakpoint and read the program and its source.
session() {
  local name="$1" result
  result="$out/$(echo "$1" | tr ' :' '--')"
  printf 'break compute\ncontinue\nlist 20,24\nquit\n' |
    perl -e 'alarm 240; exec @ARGV' "$qnx_mac" debug "$2" >"$result.out" 2>"$result.err"
  check "$name: GDB's status" 0 "$?"
  local said
  said="$(grep -h -m1 -E 'Host key verification failed|No ED25519 host key|No such file or directory|No symbol table' \
    "$result.out" "$result.err")"
  check "$name: no missing host key or file" "" "$said"
  check "$name: stops at the breakpoint in a thread" yes "$(grep -q 'hit Breakpoint' "$result.out" && echo yes || echo no)"
  check "$name: the source is read" yes "$(grep -q 'long value = id \* 100 + step' "$result.out" && echo yes || echo no)"
  check "$name: nothing left on the Mac" "" "$(find "$vm_dir" -maxdepth 1 -name 'debug.*' 2>/dev/null)"
}
build() {  # Builds the program, with its source, in a directory of its own.
  mkdir -p "$out/program" && cp "$root/tests/debug/threads.cpp" "$out/program/" &&
    (cd "$out/program" && "$root/bin/qnx-clang++" -g -O0 threads.cpp -o threads)
}

before="$("$qnx_mac" vm status --json)" || true
if [[ "$before" == *'"state":"running"'* || "$before" == *'"state":"starting"'* ]]; then
  echo "debug-restart: a persistent VM is already running; stop it first (qnx-mac vm stop)" >&2
  exit 2
fi
rm -rf "$out"
mkdir -p "$out"
build || exit 1
program="$out/program/threads"

trap '"$qnx_mac" vm stop >/dev/null 2>&1' EXIT
"$qnx_mac" vm start >/dev/null 2>"$out/vm.err"
check "vm start" 0 "$?"
# A session before the restart: its container mounted the files that the restart replaces.
session "before the restart" "$program"

for ((round = 1; round <= rounds; round++)); do
  "$qnx_mac" vm stop >/dev/null 2>&1
  "$qnx_mac" vm start >/dev/null 2>"$out/vm.err"
  check "restart $round: vm start" 0 "$?"
  session "restart $round: the first session" "$program"
done

for ((round = 1; round <= rounds; round++)); do
  rm -rf "$out/program"
  sleep "$gap"
  build || exit 1
  session "rebuilt $round: the first session" "$program"
done

check "the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null)"
if [[ $failures -gt 0 ]]; then
  echo "debug-restart: $failures FAILED"
  exit 1
fi
echo "debug-restart: PASS"
