#!/bin/bash
# Checks qnx-mac debug on real QNX 8.0 in QEMU when the files it gives GDB's container have just been
# replaced on the Mac: the first session after vm stop, a pause and vm start (a new known_hosts), and
# with a program whose directory was removed and built again just before the session. Starts its own
# persistent VM in QNX_MAC_HOME (and won't run if one is up there), and restarts it. Needs the
# installed SDP.
#
# What it catches, and how often: the fault was intermittent, so a pass of the old code proves little.
# A file or directory mounted by itself that had just been replaced on the Mac: OrbStack 2.2.5 then
# sometimes gave GDB's container the one before, removed, shown as deleted (ls: -?????????; ssh: "No
# ED25519 host key is known"; GDB: "<program>: No such file or directory"), or missing (docker: "bind
# source path does not exist"). It happened mostly after a pause between vm stop and vm start: the
# audit saw quick restarts pass 8 of 8, and a 180 s pause fail 2 of 3. Measured on 2026-11-18,
# OrbStack 2.2.5, with a 180 s pause and the program's directory removed and built again in it:
#   - main (b027e9e, files mounted by themselves): 5 of 9 restarts failed (2 for known_hosts, 3 for the
#     program), 1 of 3 rebuilds; each of its 3 runs failed (one of 5 rounds, two with the defaults);
#   - copies of the files, the program's own directory mounted as its sources' (de695da, and this
#     branch after its copies of source files were undone): 1 of 5 restarts failed, then 3 of 6, all
#     3 where it was the first session after vm start, 0 of 3 as the second, five seconds later;
#   - copies of the files, the project's directory above it mounted instead: 6 of 6 passed, 3 of
#     them as the first session; then this test with 5 rounds passed every restart and the rebuild.
# So the sessions run from $out, the project's directory, which holds program/, and check that it is
# the one mounted, not program/.
#
# QNX_MAC_TEST_ROUNDS (default 2): how many restarts, each with a rebuild in its pause.
# QNX_MAC_TEST_RESTART_GAP (default 180): the seconds between vm stop and vm start.
# QNX_MAC_TEST_REBUILD_GAP (default 12): the seconds between removing the program's directory and
#   building it again, in the last case, a rebuild without a restart.
# Takes about 7 minutes with the defaults, and about 3.3 more for each round.
set -uo pipefail
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests/debug-restart"
qnx_mac="$root/bin/qnx-mac"
rounds="${QNX_MAC_TEST_ROUNDS:-2}"
restart_gap="${QNX_MAC_TEST_RESTART_GAP:-180}"
rebuild_gap="${QNX_MAC_TEST_REBUILD_GAP:-12}"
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
  # What is mounted at the project's directory and at program/ (mountinfo's fifth field).
  printf '%s\n' 'break compute' continue 'list 20,24' \
    "shell awk -v p='$out' -v d='$out/program' '\$5 == p { a++ } \$5 == d { b++ } END { printf \"MOUNTS=%d/%d\\n\", a, b }' /proc/self/mountinfo" quit |
    (cd "$out" && perl -e 'alarm 240; exec @ARGV' "$qnx_mac" debug "$2") >"$result.out" 2>"$result.err"
  check "$name: GDB's status" 0 "$?"
  local said
  said="$(grep -h -m1 -E 'Host key verification failed|No ED25519 host key|No such file or directory|bind source path does not exist|No symbol table' \
    "$result.out" "$result.err")"
  check "$name: no missing host key or file" "" "$said"
  check "$name: stops at the breakpoint in a thread" yes "$(grep -q 'hit Breakpoint' "$result.out" && echo yes || echo no)"
  check "$name: the source is read" yes "$(grep -q 'long value = id \* 100 + step' "$result.out" && echo yes || echo no)"
  check "$name: the project's directory is mounted, not program/" "MOUNTS=1/0" "$(grep -o 'MOUNTS=[0-9]*/[0-9]*' "$result.out")"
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
  rm -rf "$out/program"
  sleep "$restart_gap"
  build || exit 1
  "$qnx_mac" vm start >/dev/null 2>"$out/vm.err"
  check "restart $round: vm start" 0 "$?"
  session "restart $round: the first session" "$program"
done

rm -rf "$out/program"
sleep "$rebuild_gap"
build || exit 1
session "rebuilt: the first session" "$program"

check "the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null)"
if [[ $failures -gt 0 ]]; then
  echo "debug-restart: $failures FAILED"
  exit 1
fi
echo "debug-restart: PASS"
