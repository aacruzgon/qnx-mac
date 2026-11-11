#!/bin/bash
# Check `qnx-mac run` on the Mac alone, without booting QNX: fake docker and qemu-system-aarch64
# commands on PATH stand in for the image build and the virtual machine. Covers the cleanup, the
# lock, the payload, the exit statuses and the JSON results. Needs LLVM and the target files, to build
# the program, and cc, for the stale-QEMU check. Exits 0 only if every check passes.
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'pkill -f "$tmp/" 2>/dev/null; rm -rf "$tmp"' EXIT
failures=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}

# The program, built before QNX_MAC_HOME points elsewhere, since the target files are found from it.
printf '#include <stdio.h>\nint main(void) { puts("hi"); return 0; }\n' > "$tmp/prog.c"
"$root/bin/qnx-mac" build "$tmp/prog.c" -o "$tmp/prog" >/dev/null || exit 1

mkdir "$tmp/bin"
cat > "$tmp/bin/docker" <<'EOF'
#!/bin/bash
case "$1" in info | image) exit 0 ;; esac
echo "$*" >> "$FAKE_DIR/docker-args"
sleep "${FAKE_DOCKER_SLEEP:-0}"
exit "${FAKE_DOCKER_STATUS:-0}"
EOF
# FAKE_QEMU: die (the default) stops at once; hang never prints; exit:<n> prints the run's markers around some
# output, as QNX would, with the program exiting n. Like QEMU on macOS, SIGTERM kills it.
cat > "$tmp/bin/qemu-system-aarch64" <<'EOF'
#!/bin/bash
echo $$ > "$FAKE_DIR/qemu-pid"
printf '%s\n' "$@" > "$FAKE_DIR/qemu-args"
[[ "$FAKE_QEMU" == die ]] && exit 1
trap 'trap - TERM; kill -TERM $$' TERM
if [[ "$FAKE_QEMU" == exit:* ]]; then
  for arg in "$@"; do [[ "$arg" == file:* ]] && console="${arg#file:}"; done
  token="$(sed -n 's/^echo "\(qnx-mac-[0-9a-f]*\) start"$/\1/p' \
    "$QNX_MAC_HOME/vm/image/local/snippets/post_start.custom")"
  printf 'booting\r\n%s start\r\na\rb\r\n\xff\xfe\r\n%s exit %s\r\n' \
    "$token" "$token" "${FAKE_QEMU#exit:}" > "$console"
fi
while :; do sleep 0.1 & wait $!; done  # wait, unlike sleep, is cut short by SIGTERM
EOF
chmod +x "$tmp/bin/docker" "$tmp/bin/qemu-system-aarch64"
export PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp" FAKE_QEMU=die

home="$tmp/home"
run() {
  rm -f "$tmp/qemu-pid" "$tmp/docker-args"
  QNX_MAC_HOME="$home" "$root/bin/qnx-mac" run "$@" >"$tmp/out" 2>"$tmp/err"
  status=$?
}
# The kernel lock is held while a run is in progress, so this checks it's free.
lock() {
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; print flock($f, LOCK_EX|LOCK_NB) ? "removed" : "left"' \
    "$home/vm/vm.lock" 2>/dev/null
}
qemu_left() {
  local pid
  pid="$(cat "$tmp/qemu-pid" 2>/dev/null)" || { echo "not started"; return; }
  sleep 0.3
  kill -0 "$pid" 2>/dev/null && echo running || echo stopped
}
valid_json() {
  perl -MJSON::PP -e 'local $/; JSON::PP->new->utf8->decode(<STDIN>); print "valid"' < "$1" 2>/dev/null
}
json_field() {
  perl -MJSON::PP -e 'local $/; my $r = JSON::PP->new->utf8->decode(<STDIN>);
    my $v = $r->{$ARGV[0]}; print defined $v ? $v : "null"' "$1" < "$tmp/out" 2>/dev/null
}

# QEMU stops early: 125 and the lock removed, also with a quote in QNX_MAC_HOME.
FAKE_QEMU=die run "$tmp/prog"
check "QEMU stopping gives 125" 125 "$status"
check "QEMU stopping removes the lock" removed "$(lock)"
check "no empty console heading" "" "$(grep 'last console lines' "$tmp/err")"
home="$tmp/it's home"
FAKE_QEMU=die run "$tmp/prog"
check "a quote in QNX_MAC_HOME: 125" 125 "$status"
check "a quote in QNX_MAC_HOME: lock removed" removed "$(lock)"
home="$tmp/home"
FAKE_QEMU=die run --json "$tmp/prog"
check "QEMU stopping: valid JSON" valid "$(valid_json "$tmp/out")"

# A program killed by SIGSEGV (QNX: 11).
FAKE_QEMU=exit:139 run "$tmp/prog"
check "the program's status is returned" 139 "$status"
check "the status line names the signal" 1 "$(grep -c 'exit status 139 (probably SIGSEGV)' "$tmp/err")"
check "only the \\r ending a line is removed" "$(printf 'a\rb')" "$(head -1 "$tmp/out")"
check "QEMU is stopped after the run" stopped "$(qemu_left)"
check "the lock is removed after the run" removed "$(lock)"
FAKE_QEMU=exit:139 run --json "$tmp/prog"
check "invalid UTF-8 output: valid JSON" valid "$(valid_json "$tmp/out")"
check "JSON signal" SIGSEGV "$(json_field signal)"
check "JSON output" "$(printf 'a\rb\n\xef\xbf\xbd\xef\xbf\xbd')" "$(json_field output)"
FAKE_QEMU=exit:1 run --json "$tmp/prog"
check "JSON signal for exit 1" null "$(json_field signal)"

# The virtual devices: QEMU hands out the virtio slots in reverse order, and the image's fixed
# addresses need the disk, the network and the random number generator in that order.
devices="$(grep -E '^virtio-(blk|net|rng)-device' "$tmp/qemu-args" | sed 's/,.*//')"
check "devices in slot order" "$(printf '%s\n' virtio-blk-device virtio-net-device virtio-rng-device)" "$devices"
check "the network is isolated" 1 "$(grep -c '^user,id=net0,restrict=on$' "$tmp/qemu-args")"
check "no -nic none" "" "$(grep -x -- '-nic' "$tmp/qemu-args")"

# The payload: its own directory, and arguments that the C preprocessor or $(...) would change.
# shellcheck disable=SC2016  # $HOME and the backticks are meant literally
args=("it's __BIN_PATH__" $'cont\\\nnext' $'line1\n#define FOO bar' $'trail\n' '' '$HOME `x` *')
FAKE_QEMU=exit:0 run "$tmp/prog" "${args[@]}"
snippets="$home/vm/image/local/snippets"
check "the program goes in /system/qnx-mac" 1 "$(grep -c "^\[perms=755\] qnx-mac/prog=" "$snippets/system_files.custom")"
check "no arguments in the preprocessed snippet" "" "$(grep -e BIN_PATH -e define "$snippets/post_start.custom")"
check "arguments reach the command line verbatim" "$(printf '[%s]\n' /system/qnx-mac/prog "${args[@]}")" \
  "$(sed -e '1d' -e "2s/^exec /printf '[%s]\\\\n' /" "$home/vm/payload/.qnx-mac-run" | /bin/sh)"

# Names in the image.
mkdir "$tmp/other"
cp "$tmp/prog" "$tmp/other/prog"
cp "$tmp/prog" "$tmp/my prog"
run --file "$tmp/other/prog" "$tmp/prog"
check "duplicate names: 126" 126 "$status"
check "duplicate names: message" 1 "$(grep -c 'two of the files to install are named prog' "$tmp/err")"
run "$tmp/my prog"
check "a space in a name: 126" 126 "$status"

# qnx-mac's own errors: 126, and JSON with --json, even when --json comes after the bad option.
run --bogus --json "$tmp/prog"
check "unknown option: 126" 126 "$status"
check "unknown option: JSON error" "unknown run option: --bogus" "$(json_field error)"
check "unknown option: JSON exit_code" 126 "$(json_field exit_code)"
run --timeout 0 "$tmp/prog"
check "--timeout 0 is refused" 126 "$status"
FAKE_DOCKER_STATUS=1 run --json "$tmp/prog"
check "a failed build: 126" 126 "$status"
check "a failed build: valid JSON" valid "$(valid_json "$tmp/out")"
check "the build container passes on Ctrl-C" 1 "$(grep -c -- '--init -e TINI_KILL_PROCESS_GROUP=1' "$tmp/docker-args")"
FAKE_DOCKER_STATUS=130 FAKE_QEMU=exit:0 run "$tmp/prog"
check "an interrupted build: 130" 130 "$status"
check "an interrupted build: no boot" "not started" "$(qemu_left)"
check "an interrupted build: lock removed" removed "$(lock)"

# The lock: a held lock is reported as busy, in JSON too, and a dead holder doesn't block anyone.
holdlock() {
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die; sleep 60' "$1" &
  holder=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [[ "$(perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; print flock($f, LOCK_EX|LOCK_NB) ? "free" : "held"' "$1" 2>/dev/null)" == held ]] && return
    sleep 0.1
  done
}
mkdir -p "$home/vm"
holdlock "$home/vm/vm.lock"
echo 4242 > "$home/vm/vm.lock.owner"
run --json "$tmp/prog"
check "a busy lock: 126" 126 "$status"
check "a busy lock: valid JSON" valid "$(valid_json "$tmp/out")"
check "a busy lock names its holder" 1 "$(grep -c 'process 4242' "$tmp/out")"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
FAKE_QEMU=exit:0 run --json "$tmp/prog"
check "a dead holder doesn't block a run" 0 "$status"
if command -v cc >/dev/null; then
  # A run killed with kill -9 left its QEMU behind: the next run stops it, but nothing else.
  mkdir "$tmp/orphan"
  printf '#include <unistd.h>\nint main(void) { sleep(60); return 0; }\n' > "$tmp/orphan/s.c"
  cc -o "$tmp/orphan/qemu-system-aarch64" "$tmp/orphan/s.c"
  for kind in qemu other; do
    if [[ $kind == qemu ]]; then "$tmp/orphan/qemu-system-aarch64" & else sleep 60 & fi
    orphan=$!
    disown "$orphan"    # no "Terminated" notice when it's stopped
    { echo "$orphan"; ps -p "$orphan" -o lstart=; } > "$home/vm/oneshot-qemu"
    FAKE_QEMU=die run "$tmp/prog"
    alive="$(kill -0 "$orphan" 2>/dev/null && echo running || echo stopped)"
    kill "$orphan" 2>/dev/null
    check "a stale lock's $kind process" "$([[ $kind == qemu ]] && echo stopped || echo running)" "$alive"
  done
else
  echo "skipped: a stale lock's QEMU (needs cc)"
fi

# --json promises exactly one JSON result, also when something fails unexpectedly: here a file blocks
# the image directory, which makes qnx-mac's own mkdir fail.
blocker="$home/vm/image"
rm -rf "$blocker"
: > "$blocker"
run --json "$tmp/prog"
check "an unexpected failure: 126" 126 "$status"
check "an unexpected failure: one JSON result" valid "$(valid_json "$tmp/out")"
check "an unexpected failure: one line" 1 "$(grep -c . "$tmp/out")"
check "an unexpected failure: JSON exit_code" 126 "$(json_field exit_code)"
run "$tmp/prog"
check "an unexpected failure without --json: 126" 126 "$status"
rm -f "$blocker"
FAKE_DOCKER_STATUS=130 FAKE_QEMU=exit:0 run --json "$tmp/prog"
check "an interrupted --json: 130" 130 "$status"
check "an interrupted --json: one JSON result" valid "$(valid_json "$tmp/out")"
check "an interrupted --json: message" interrupted "$(json_field error)"

# Many runs at once: exactly one result each, in valid JSON, and never more than one QEMU at a time.
rm -rf "$home/vm"
runs=40
pids=()
FAKE_DOCKER_SLEEP=0.02
export FAKE_DOCKER_SLEEP
for i in $(seq 1 "$runs"); do
  (
    sleep "0.0$((RANDOM % 9))"
    FAKE_QEMU=exit:0 QNX_MAC_HOME="$home" "$root/bin/qnx-mac" run --json "$tmp/prog" >"$tmp/race.$i.out" 2>"$tmp/race.$i.err"
    echo $? > "$tmp/race.$i.status"
  ) &
  pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done
FAKE_DOCKER_SLEEP=0
broken=""
for i in $(seq 1 "$runs"); do
  [[ "$(cat "$tmp/race.$i.status")" =~ ^(0|126)$ && "$(valid_json "$tmp/race.$i.out")" == valid && \
    "$(grep -c . "$tmp/race.$i.out")" == 1 ]] || broken="$broken $i"
done
check "contention: every run gives one JSON result" "" "$broken"
check "contention: lock free afterwards" removed "$(lock)"

# The timeout includes the image build.
start=$SECONDS
FAKE_DOCKER_SLEEP=3 FAKE_QEMU=hang run --timeout 2 "$tmp/prog"
check "timeout: 124" 124 "$status"
check "timeout counted from the build" yes "$([[ $((SECONDS - start)) -le 4 ]] && echo yes || echo no)"
check "timeout: QEMU stopped" stopped "$(qemu_left)"
check "timeout: lock removed" removed "$(lock)"
check "timeout: no job message from bash" "" "$(grep -i terminated "$tmp/err")"

if [[ $failures -gt 0 ]]; then
  echo "run-host: $failures FAILED"
  exit 1
fi
echo "run-host: PASS"
