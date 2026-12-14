#!/bin/bash
# Checks the resource manager codelab (docs/codelabs/resource-manager.md) on real QNX 8.0 in QEMU:
# builds its finished code (docs/codelabs/resource-manager/) with CMake, starts a persistent VM in a
# home of its own (a scratch QNX_MAC_HOME under build/tests, so that it doesn't touch yours), runs
# ctest, and runs the server as the codelab does, checking the outputs it shows: /dev/memo with ls,
# cat, dd, echo and head, the C client, a second server, the server in pidin, an ordinary user's
# attach refused and its use of the device allowed, Ctrl-C, and the path gone after it. About a
# minute. Needs the installed SDP and CMake 3.24 or later.
set -uo pipefail
# Ctrl-C ends the test; the EXIT trap still cleans up.
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests/codelab-resource-manager"
qnx_mac="$root/bin/qnx-mac"
failures=0

if ! command -v cmake >/dev/null; then
  echo "skipped: codelab-resource-manager (needs cmake: brew install cmake)"
  exit 0
fi

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}

# The person's target files, found before QNX_MAC_HOME points at the scratch home. The test reads
# them through a sysroot of its own: a real folder with links inside, so that nothing written at
# the sysroot's root can reach the person's.
sysroot="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}"
if [[ ! -d "$sysroot/target/qnx/aarch64le" ]]; then
  echo "codelab-resource-manager: no QNX target files in $sysroot: run qnx-mac setup" >&2
  exit 1
fi
# Tests never write to the person's core store.
user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null)"
rm -rf "$out"
mkdir -p "$out/qnx800/target/qnx"
for dir in aarch64le usr etc; do
  [[ ! -e "$sysroot/target/qnx/$dir" ]] || ln -s "$sysroot/target/qnx/$dir" "$out/qnx800/target/qnx/$dir"
done
[[ ! -e "$sysroot/gcc" ]] || ln -s "$sysroot/gcc" "$out/qnx800/gcc"
export QNX_MAC_HOME="$out/home" QNX_MAC_SYSROOT="$out/qnx800" QNX_MAC_CORE_STORE="$out/cores"
export QNX_MAC_CMAKE_TOOLCHAIN="$root/share/qnx-mac/qnx-mac.toolchain.cmake"
export PATH="$root/bin:$PATH"

# The finished code, as a reader ends up with it, without anything a build left in the repository.
project="$out/memo"
cp -R "$root/docs/codelabs/resource-manager" "$project"
rm -rf "$project/build" "$project/cmake/qnx-mac.local.cmake"
cd "$project" || exit 1

(cmake --preset qnx && cmake --build --preset qnx) >"$out/build.log" 2>&1
check "the finished code configures and builds" 0 "$?"
check "the build has no warnings" 0 "$(grep -c 'warning:' "$out/build.log")"

server=""
cleanup() {
  if [[ -n "$server" ]]; then
    kill -TERM "$server" 2>/dev/null
    wait "$server" 2>/dev/null
  fi
  "$qnx_mac" vm stop >/dev/null 2>&1
}
trap cleanup EXIT

if ! "$qnx_mac" vm start >"$out/vm-start.log" 2>&1; then
  cat "$out/vm-start.log" >&2
  echo "codelab-resource-manager: vm start failed, so nothing ran on QNX" >&2
  exit 1
fi

ctest --preset qnx --output-on-failure >"$out/ctest.log" 2>&1
check "ctest --preset qnx passes" 0 "$?"
"$qnx_mac" run --file build/memo --file build/memo_client build/memo_test >"$out/test.out" 2>&1
check "memo_test: exit 0" 0 "$?"
check "memo_test: 17 checks, all ok" "17 0" "$(grep -c '^ok - ' "$out/test.out") $(grep -c '^not ok' "$out/test.out")"
check "memo_test: the summary line" 1 "$(grep -cx 'memo_test: 0 failures' "$out/test.out")"

# Runs a command in QNX's shell; its output (both streams) in $shell_out, its status in $shell_status.
vm_shell() {
  shell_out="$("$qnx_mac" vm shell -- "$@" 2>&1)"
  shell_status=$?
}

# The server, in the background with SIGINT at its default, as Ctrl-C finds it in a terminal.
perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$qnx_mac" run --timeout 600 build/memo >"$out/server.out" 2>&1 &
server=$!
for ((i = 0; i < 150; i++)); do
  grep -q '^memo: serving /dev/memo$' "$out/server.out" 2>/dev/null && break
  kill -0 "$server" 2>/dev/null || break
  sleep 0.2
done
check "step 2: the server serves /dev/memo" "memo: serving /dev/memo" "$(head -1 "$out/server.out")"
vm_shell ls -l /dev/memo
check "step 2: a character device that everyone may read and write, owned by root" "crw-rw-rw- root root /dev/memo" \
  "$(awk '{ print $1, $3, $4, $NF }' <<< "$shell_out")"
"$qnx_mac" run build/memo >"$out/second.out" 2>&1
status=$?
check "step 2: a second server refuses the path" "1 memo: /dev/memo already exists" "$status $(head -1 "$out/second.out")"
vm_shell pidin
check "step 3: the server waits in RECEIVE on channel 1" "RECEIVE 1" \
  "$(grep '/memo ' <<< "$shell_out" | awk '{ print $5, $6 }')"

vm_shell cat /dev/memo
check "step 4: cat reads the first memo" "0 no memo yet" "$shell_status $shell_out"
vm_shell dd if=/dev/memo bs=5
check "step 4: dd reads it five bytes at a time" "no memo yet|2+1 records in|12 bytes" \
  "$(grep -E '^(no memo yet|2\+1 records in|12 bytes)' <<< "$shell_out" | sed 's/^12 bytes.*/12 bytes/' | paste -sd'|' -)"
# shellcheck disable=SC2016  # expanded by QNX's shell
vm_shell sh -c 'echo "buy milk" > /dev/memo; cat /dev/memo'
check "step 5: echo leaves a memo and cat reads it" "0 buy milk" "$shell_status $shell_out"
vm_shell sh -c 'head -c 300 /dev/zero > /dev/memo'
check "step 5: a memo too long is refused" "1 head: xwrite: File too large" "$shell_status $shell_out"
vm_shell cat /dev/memo
check "step 5: and the memo stays" "buy milk" "$shell_out"

"$qnx_mac" run build/memo_client "call home" >"$out/client.out" 2>&1
status=$?
check "step 6: memo_client writes and reads back" "0 wrote 10 bytes|read back: call home" \
  "$status $(grep -v '^qnx-mac:' "$out/client.out" | paste -sd'|' -)"
vm_shell cat /dev/memo
check "step 6: cat reads the client's memo" "call home" "$shell_out"

vm_shell id
check "step 7: vm shell runs as root" "uid=0(root) gid=0(root) groups=0(root)" "$shell_out"
"$qnx_mac" vm shell -- sh -c 'cat > /tmp/memo && chmod 755 /tmp/memo' <build/memo
check "step 7: the server is copied into the VM" 0 "$?"
vm_shell su qnxuser -c '/tmp/memo /dev/memo2'
check "step 7: qnxuser can't attach /dev/memo2" "1 memo: resmgr_attach: Operation not permitted" "$shell_status $shell_out"
vm_shell su qnxuser -c '/tmp/memo /tmp/memo2'
check "step 7: nor /tmp/memo2" "1 memo: resmgr_attach: Operation not permitted" "$shell_status $shell_out"
vm_shell su qnxuser -c 'id; echo "from qnxuser" > /dev/memo; cat /dev/memo'
check "step 7: qnxuser can use the device" "uid=1000(qnxuser) gid=1000(qnxuser) groups=1000(qnxuser)|from qnxuser" \
  "${shell_out//$'\n'/|}"
vm_shell rm /tmp/memo
check "step 7: the copy is removed" 0 "$shell_status"

kill -INT "$server"
wait "$server"
status=$?
server=""
check "Ctrl-C ends the server's run with 130" "130 qnx-mac: interrupted" "$status $(tail -1 "$out/server.out")"
for ((i = 0; i < 25; i++)); do
  vm_shell ls /dev/memo
  [[ $shell_status == 0 ]] || break
  sleep 0.2
done
check "the path goes away with the server" "No such file or directory" "$(grep -o 'No such file or directory' <<< "$shell_out")"

check "no core was kept" "" "$(ls -A "$QNX_MAC_CORE_STORE" 2>/dev/null)"
check "the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null)"

if [[ $failures -gt 0 ]]; then
  echo "codelab-resource-manager: $failures check(s) failed"
  exit 1
fi
echo "codelab-resource-manager: all checks passed"
