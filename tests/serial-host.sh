#!/bin/bash
# Checks qnx-mac's serial ports on the Mac alone, without QNX: a fake QEMU (tests/fake-serial-qemu)
# serves the ports' sockets and plays the guest, and fake boards (tests/fake-serial-device) are
# pseudo-terminals behind symlinks. Fake docker and ssh stand in for the image build and the VM's SSH.
# Covers the QEMU command line, the serial directory, and its cleanup. Needs nothing but macOS.
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
qnx_mac="$root/bin/qnx-mac"
tmp="$(mktemp -d)"
# A QNX_MAC_HOME whose sockets' absolute paths are longer than macOS's 104-byte limit.
home="$tmp/a-long-directory-name-so-that-the-socket-paths-pass-the-104-byte-limit-of-macos/home"
mkdir -p "$home" "$tmp/bin" "$tmp/fake"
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
json() {  # Usage: json <file> <field>
  perl -MJSON::PP -e 'local $/; open(my $f, "<", shift) or die; my $v = JSON::PP->new->utf8->decode(<$f>)->{$ARGV[0]};
    print defined $v ? (JSON::PP::is_bool($v) ? ($v ? "true" : "false") : $v) : "null"' "$1" "$2"
}

cat > "$tmp/bin/docker" <<'EOF'
#!/bin/bash
case "$1" in
  info) exit 0 ;;
  image) [[ "$*" != *--format* ]] || echo sha256:fake; exit 0 ;;
esac
[[ "$*" == *mkqnximage* ]] || exit 0
while [[ $# -gt 0 && "$1" != -w ]]; do shift; done
mkdir -p "$2/output"
echo image > "$2/output/ifs.bin"
echo disk > "$2/output/disk-qemu"
echo descriptor > "$2/output/disk-qemu.vmdk"
EOF
# The VM's SSH: every command succeeds; a shutdown stops the fake QEMU.
cat > "$tmp/bin/ssh" <<'EOF'
#!/bin/bash
case "$*" in
  *"shutdown -S reboot"*) kill "$(cat "$FAKE_DIR/qemu-pid")" 2>/dev/null; exit 255 ;;
  *"ls -d /tmp/qnx-mac-"*) echo 0 ;;
esac
exit 0
EOF
ln -s "$root/tests/fake-serial-qemu" "$tmp/bin/qemu-system-aarch64"
chmod +x "$tmp/bin/docker" "$tmp/bin/ssh"
export PATH="$tmp/bin:$PATH" QNX_MAC_HOME="$home" FAKE_DIR="$tmp/fake" FAKE_TEST_PID=$$
vm_p="$home/vm/persistent"
result="$tmp/result.json"
# Runs qnx-mac's internal functions, by sourcing it: usage: helper <command> [args...]
helper() { (
  # shellcheck source=/dev/null
  source "$qnx_mac"
  "$@"
) }

# ------------------------------------------------------------------------------------- the ports

"$qnx_mac" vm start --json >"$result" 2>"$tmp/err"
check "vm start" true "$(json "$result" ok)"
check "the serial directory is mode 700" 700 "$(stat -f %Lp "$vm_p/serial")"
# shellcheck disable=SC2012  # the names are known
check "a socket per port, at a path over 104 bytes" "2.sock 3.sock 4.sock 5.sock 6.sock 7.sock 8.sock" \
  "$(ls "$vm_p/serial" | paste -sd' ' -)"
check "the socket paths really are over the limit" yes "$([[ ${#vm_p} -gt 104 ]] && echo yes || echo no)"
# The devices' order fixes their virtio-mmio slots, which the image's driver lines name: the disk,
# the network and the random number generator first, then the six virtio-serial devices.
check "QEMU: the virtio devices in slot order" \
  "virtio-blk-device virtio-net-device virtio-rng-device $(printf 'virtio-serial-device,id=vs%d virtconsole,chardev=qser%d,bus=vs%d.0 ' 3 3 3 4 4 4 5 5 5 6 6 6 7 7 7 8 8 8)" \
  "$(grep -A1 -x -- -device "$FAKE_DIR/qemu-args" | grep -v -x -e -device -e -- | sed -E 's/,(drive|netdev|rng)=.*//' | paste -sd' ' -) "
check "QEMU: the console is the first UART, port 2 the second" "file:$vm_p/console.log chardev:qser2" \
  "$(grep -A1 -x -- -serial "$FAKE_DIR/qemu-args" | grep -v -x -e -serial -e -- | paste -sd' ' -)"
check "QEMU: port 2's socket, relative to the VM directory" "socket,id=qser2,path=serial/2.sock,server=on,wait=off" \
  "$(grep -m1 '^socket,id=qser2,' "$FAKE_DIR/qemu-args")"
# The image's driver lines match those slots and interrupts.
check "the image starts the UART and six virtio drivers" \
  "devc-serpl011 -E -F -u2 0x9040000,40|devc-virtio -E -u3 0xa003800,76|devc-virtio -E -u4 0xa003600,75|devc-virtio -E -u5 0xa003400,74|devc-virtio -E -u6 0xa003200,73|devc-virtio -E -u7 0xa003000,72|devc-virtio -E -u8 0xa002e00,71" \
  "$(helper vm_snippet post_start.custom | grep '^devc-' | paste -sd'|' -)"
check "the image links /dev/ser3 to /dev/ser8 to the virtio ports" \
  "$(for n in 3 4 5 6 7 8; do printf 'ln -sP /dev/vcon%d /dev/ser%d|' "$n" "$n"; done)" \
  "$(helper vm_snippet post_start.custom | grep '^ln ' | paste -sd'|' -)|"
check "the image has devc-virtio" "[perms=755] bin/devc-virtio=sbin/devc-virtio" \
  "$(helper vm_snippet system_files.custom | grep devc-virtio)"

# vm stop removes the directory; a QEMU killed outright leaves its sockets, which vm start removes.
"$qnx_mac" vm stop --json >"$result" 2>"$tmp/err"
check "vm stop" true "$(json "$result" ok)"
check "vm stop removes the serial directory" gone "$([[ -e "$vm_p/serial" ]] && echo there || echo gone)"
"$qnx_mac" vm start --json >"$result" 2>"$tmp/err"
kill -9 "$(cat "$FAKE_DIR/qemu-pid")"
sleep 0.3
check "a killed QEMU leaves its sockets" 7 "$(find "$vm_p/serial" -name '*.sock' | wc -l | tr -d ' ')"
: > "$vm_p/serial/3.state"
"$qnx_mac" vm start --json >"$result" 2>"$tmp/err"
check "vm start after a killed QEMU" true "$(json "$result" ok)"
check "vm start removes what the old VM left" gone "$([[ -e "$vm_p/serial/3.state" ]] && echo there || echo gone)"
"$qnx_mac" vm stop >/dev/null 2>&1

# ------------------------------------------------------------------------------------ the bridge

# Fake boards: start_device <name> makes $tmp/devs/<name>, controlled through $tmp/devs/<name>.d.
mkdir -p "$tmp/devs"
start_device() {
  mkdir -p "$tmp/devs/$1.d"
  "$root/tests/fake-serial-device" "$tmp/devs/$1" "$tmp/devs/$1.d" &
  wait_for "the fake board $1" exists "$tmp/devs/$1"
}
# Sends bytes as a board would: dev_send <name> <text>; or as a program in QNX would: guest_send <port> <text>.
dev_send() { printf '%s' "$2" > "$tmp/devs/$1.d/out.tmp" && mv "$tmp/devs/$1.d/out.tmp" "$tmp/devs/$1.d/out"; }
guest_send() { printf '%s' "$2" > "$FAKE_DIR/guest/$1.out.tmp" && mv "$FAKE_DIR/guest/$1.out.tmp" "$FAKE_DIR/guest/$1.out"; }
# Waits up to 5 seconds for a condition. Usage: wait_for <what> exists|gone|content <file> [<content>]
wait_for() {
  local i
  for ((i = 0; i < 100; i++)); do
    case "$2" in
      exists) [[ -e "$3" ]] && return 0 ;;
      gone) [[ -e "$3" ]] || return 0 ;;
      content) [[ "$(cat "$3" 2>/dev/null)" == "$4" ]] && return 0 ;;
    esac
    sleep 0.05
  done
  echo "(waited 5s for $1)"
  return 1
}
# A field of a port in vm serial list --json. Usage: port_field <port> <field>
port_field() {
  "$qnx_mac" vm serial list --json > "$tmp/list.json"
  perl -MJSON::PP -e 'local $/; open(my $f, "<", shift) or die; my ($p) = grep { $_->{port} == $ARGV[0] } @{decode_json(<$f>)->{ports}};
    my $v = $p ? $p->{$ARGV[1]} : "no port"; print defined $v ? (JSON::PP::is_bool($v) ? ($v ? "true" : "false") : $v) : "null", "\n"' "$tmp/list.json" "$1" "$2"
}
# Waits for the helper's once-a-second counters. Usage: wait_field <port> <field> <value>
wait_field() {
  local i
  for ((i = 0; i < 40; i++)); do
    [[ "$(port_field "$1" "$2")" == "$3" ]] && return 0
    sleep 0.1
  done
}
helper_pid() { port_field "$1" pid; }

attach() { "$qnx_mac" vm serial attach --json "$@" >"$result" 2>"$tmp/err"; status=$?; }
start_device a0
start_device a1

attach "$tmp/devs/a0"
check "attach with the VM stopped: refused" "1 the persistent VM isn't running; start it with: qnx-mac vm start" "$status $(json "$result" error)"
"$qnx_mac" vm start --json >"$result" 2>"$tmp/err"
"$qnx_mac" vm status --json >"$result"
check "vm status: seven serial ports, none attached" "7 0" "$(json "$result" serial_ports) $(json "$result" serial_attached)"

# attach returns at once even when its output is read through a pipe that the caller also left open
# on another descriptor: the helper keeps no copy of either.
# The reader gives up after 5 seconds, so that a helper holding the pipe fails the check, not the test.
"$qnx_mac" vm serial attach --json "$tmp/devs/a0" 5>&1 2>"$tmp/err" |
  perl -e '$SIG{ALRM} = sub { print "(the pipe stayed open)\n"; exit 1 }; alarm 5; local $/; print <STDIN>' > "$result"
check "attach doesn't keep the caller's output open" 0 "${PIPESTATUS[1]}"
check "attach: ok" true "$(json "$result" ok)"
check "attach: the first virtio port" "3 /dev/ser3 /dev/vcon3 virtio" \
  "$(json "$result" port) $(json "$result" guest_device) $(json "$result" driver_device) $(json "$result" kind)"
check "attach: 115200 baud by default, the device open" "115200 open false" \
  "$(json "$result" baud) $(json "$result" device_state) $(json "$result" reset)"
check "attach: the helper's process" running "$(kill -0 "$(json "$result" pid)" 2>/dev/null && echo running || echo gone)"
dev_send a0 "from the board"
wait_for "the guest's bytes" content "$FAKE_DIR/guest/3.in" "from the board"
check "the board's bytes reach the guest" "from the board" "$(cat "$FAKE_DIR/guest/3.in" 2>/dev/null)"
guest_send 3 "from QNX"
wait_for "the board's bytes" content "$tmp/devs/a0.d/in" "from QNX"
check "the guest's bytes reach the board" "from QNX" "$(cat "$tmp/devs/a0.d/in" 2>/dev/null)"
wait_field 3 bytes_to_device 8
check "list: the counters" "true bridge 14 8 0 0 0" "$(for f in attached mode bytes_to_vm bytes_to_device dropped_to_vm dropped_to_device reopens; do port_field 3 $f; done | paste -sd' ' -)"
check "list: the device and its port" "$tmp/devs/a0 3" "$(perl -MJSON::PP -e 'local $/; my ($d) = grep { $_->{attached} } @{decode_json(<STDIN>)->{ports}}; print "$d->{device} $d->{port}"' < "$tmp/list.json")"
check "list: the other ports are free" "false false" "$(port_field 2 attached) $(port_field 4 attached)"
"$qnx_mac" vm status --json >"$result"
check "vm status: one attached" 1 "$(json "$result" serial_attached)"

# Taken ports and devices are refused at once, naming the holder.
pid="$(helper_pid 3)"
attach "$tmp/devs/a1" --port 3
check "a second attach to a port is refused" "1 port 3 is in use: $tmp/devs/a0 (process $pid); detach it with: qnx-mac vm serial detach 3" "$status $(json "$result" error)"
attach "$tmp/devs/a0" --port 4
check "a second attach of a device is refused" "1 $tmp/devs/a0 is already in use by port 3 (process $pid)" "$status $(json "$result" error)"
attach "$tmp/devs/a1" --port 9
check "attach --port 9: refused" "1 --port must be a port from 2 to 8, as qnx-mac vm serial list shows" "$status $(json "$result" error)"
attach "$tmp/devs/a1" --baud 12
check "attach --baud 12: refused" "1 --baud must be a whole number of bits per second from 50 to 4000000" "$status $(json "$result" error)"
attach /dev/tty.usbserial-0001
check "attach of a /dev/tty.* name says to use /dev/cu.*" "1 use /dev/cu.usbserial-0001, not /dev/tty.usbserial-0001: opening a /dev/tty.* device waits for a carrier signal on macOS" "$status $(json "$result" error)"
attach "$tmp/devs/none"
check "attach of a missing device" "1 $tmp/devs/none doesn't exist: is the device plugged in? qnx-mac vm serial list shows the Mac's serial devices" "$status $(json "$result" error)"
attach "$tmp/err"
check "attach of a file that isn't a device" "1 $tmp/err isn't a serial device (use a /dev/cu.* device)" "$status $(json "$result" error)"
# A rate termios hasn't goes through IOSSIOSPEED, which a pseudo-terminal refuses (a USB serial
# device takes it: tests/serial-board.sh).
attach "$tmp/devs/a1" --port 2 --baud 250000
check "attach at a rate the device refuses: the reason" "1 $tmp/devs/a1 doesn't take 250000 baud: Inappropriate ioctl for device" "$status $(json "$result" error)"
check "attach refused: the port stays free" false "$(port_field 2 attached)"
attach "$tmp/devs/a1" --port 2 --baud 921600
check "attach --port 2: the UART" "0 2 /dev/ser2 uart 921600" "$status $(json "$result" port) $(json "$result" guest_device) $(json "$result" kind) $(json "$result" baud)"
"$qnx_mac" vm serial reset 2 --json >"$result" 2>/dev/null
check "reset of a device without control lines (a pseudo-terminal) says so" 1 "$(json "$result" ok | sed 's/false/1/')"
check "reset: the reason" yes "$([[ "$(json "$result" error)" == "can't reset $tmp/devs/a1: its control lines can't be set"* ]] && echo yes || echo "no: $(json "$result" error)")"
"$qnx_mac" vm serial reset 5 --json >"$result" 2>/dev/null
check "reset of a free port" "nothing is attached to port 5" "$(json "$result" error)"

# Unplugging: the guest's port stays, bytes for the board are dropped and counted, and the bridge
# opens the board again when it is back.
touch "$tmp/devs/a0.d/unplug"
wait_field 3 device_state waiting
check "unplugged: the port waits for the device" waiting "$(port_field 3 device_state)"
guest_send 3 "lost"
wait_field 3 dropped_to_device 4
check "unplugged: bytes for the board are dropped and counted" 4 "$(port_field 3 dropped_to_device)"
rm "$tmp/devs/a0.d/unplug"
wait_field 3 device_state open
check "plugged in again: the device is open, and counted" "open 1" "$(port_field 3 device_state) $(port_field 3 reopens)"
: > "$FAKE_DIR/guest/3.in"
dev_send a0 "back again"
wait_for "the guest's bytes" content "$FAKE_DIR/guest/3.in" "back again"
check "plugged in again: data flows" "back again" "$(cat "$FAKE_DIR/guest/3.in")"
guest_send 3 "+QNX"
wait_for "the board's bytes" content "$tmp/devs/a0.d/in" "from QNX+QNX"
check "plugged in again: data flows to the board" "from QNX+QNX" "$(cat "$tmp/devs/a0.d/in")"

# A guest that doesn't read: the helper keeps 256 KiB, drops the rest and counts it, and keeps
# reading the board.
touch "$FAKE_DIR/guest/3.stop"
: > "$FAKE_DIR/guest/3.in"
perl -e 'print "z" x (1024 * 1024)' > "$tmp/devs/a0.d/out.tmp" && mv "$tmp/devs/a0.d/out.tmp" "$tmp/devs/a0.d/out"
wait_for "the board to send its megabyte" gone "$tmp/devs/a0.d/out"
sleep 0.5
dropped="$(port_field 3 dropped_to_vm)"
check "a guest that doesn't read: bytes are dropped past the buffer" yes "$([[ $dropped -gt 0 && $dropped -lt 1048576 ]] && echo yes || echo "no: $dropped")"
rm "$FAKE_DIR/guest/3.stop"
sleep 1
received="$(wc -c < "$FAKE_DIR/guest/3.in" | tr -d ' ')"
check "a guest that doesn't read: what wasn't dropped arrives" 1048576 "$((received + dropped))"

# detach: the result has the counters; the files go, and the device is free again.
pid="$(helper_pid 3)"
"$qnx_mac" vm serial detach 3 --json >"$result"
check "detach: one port, its counters" "1 3 $tmp/devs/a0 1" \
  "$(perl -MJSON::PP -e 'local $/; my $d = decode_json(<STDIN>)->{detached}; print scalar(@$d), " $d->[0]{port} $d->[0]{device} $d->[0]{reopens}"' < "$result")"
check "detach: the helper is gone" gone "$(kill -0 "$pid" 2>/dev/null && echo running || echo gone)"
check "detach: its state is gone" gone "$([[ -e "$vm_p/serial/3.state" ]] && echo there || echo gone)"
"$qnx_mac" vm serial detach 3 --json >"$result"
check "detach of a free port: an empty list" "true 0" "$(json "$result" ok) $(perl -MJSON::PP -e 'local $/; print scalar @{decode_json(<STDIN>)->{detached}}' < "$result")"
attach "$tmp/devs/a0" --port 4
check "a detached device can be attached again" "0 4" "$status $(json "$result" port)"

# A helper killed outright: list frees its port, and a new attach works.
pid="$(helper_pid 4)"
kill -9 "$pid"
sleep 0.2
check "a killed helper's port is free" false "$(port_field 4 attached)"
check "a killed helper's files are removed" gone "$([[ -e "$vm_p/serial/4.state" ]] && echo there || echo gone)"
attach "$tmp/devs/a0" --port 4
check "after a killed helper, attach works" "0 4" "$status $(json "$result" port)"
"$qnx_mac" vm serial detach "$tmp/devs/a0" --json >"$result"
check "detach by device" 4 "$(perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{detached}[0]{port}' < "$result")"

# vm stop stops every helper, and says how many.
attach "$tmp/devs/a0"
pid="$(json "$result" pid)"
"$qnx_mac" vm stop --json >"$result"
check "vm stop: detaches the serial ports" 2 "$(json "$result" serial_detached)"
check "vm stop: the helpers are gone" gone "$(kill -0 "$pid" 2>/dev/null && echo running || echo gone)"
"$qnx_mac" vm serial list --json >"$result"
check "list with the VM stopped: no ports" "stopped 0" "$(json "$result" vm) $(perl -MJSON::PP -e 'local $/; print scalar @{decode_json(<STDIN>)->{ports}}' < "$result")"

# A VM that goes away (QEMU killed) ends its helpers by itself.
"$qnx_mac" vm start --json >"$result" 2>"$tmp/err"
attach "$tmp/devs/a0"
pid="$(json "$result" pid)"
kill -9 "$(cat "$FAKE_DIR/qemu-pid")"
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
check "QEMU killed: the helper exits" gone "$(kill -0 "$pid" 2>/dev/null && echo running || echo gone)"
check "QEMU killed: the device is free" free "$(perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; print flock($f, LOCK_EX|LOCK_NB) ? "free" : "held"' "$home/serial/devices/a0.lock")"
"$qnx_mac" vm stop >/dev/null 2>&1

if [[ $failures -gt 0 ]]; then
  echo "serial-host: $failures FAILED"
  exit 1
fi
echo "serial-host: PASS"
