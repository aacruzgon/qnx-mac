#!/bin/bash
# Checks qnx-mac's serial ports on the Mac alone, without QNX: a fake QEMU (tests/fake-serial-qemu)
# serves the ports' sockets and plays the guest, and fake boards (tests/fake-serial-device) are
# pseudo-terminals behind symlinks. Fake docker and ssh stand in for the image build and the VM's SSH.
# Covers the QEMU command line, the serial directory, and its cleanup. Needs nothing but macOS.
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT
# The person's own core store isn't this test's: its scratch QNX_MAC_HOME holds one.
unset QNX_MAC_CORE_STORE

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
# Numbers are JSON numbers, not strings: the MCP server's types need them so.
check "list: numbers are numbers" yes "$(grep -q '"port":2,' "$tmp/list.json" && grep -q '"bytes_to_vm":14,' "$tmp/list.json" && grep -q '"baud":115200,' "$tmp/list.json" && echo yes || echo "no: $(head -c 300 "$tmp/list.json")")"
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
# The counters are written once a second.
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  dropped="$(port_field 3 dropped_to_vm)"
  [[ $dropped -gt 0 ]] && break
  sleep 0.2
done
sleep 1.2
dropped="$(port_field 3 dropped_to_vm)"
check "a guest that doesn't read: bytes are dropped past the buffer" yes "$([[ $dropped -gt 0 && $dropped -lt 1048576 ]] && echo yes || echo "no: $dropped")"
rm "$FAKE_DIR/guest/3.stop"
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  received="$(wc -c < "$FAKE_DIR/guest/3.in" | tr -d ' ')"
  [[ $((received + dropped)) -ge 1048576 ]] && break
  sleep 0.2
done
check "a guest that doesn't read: what wasn't dropped arrives" 1048576 "$((received + dropped))"

# A board that doesn't read: the helper keeps 64 KiB for it, then stops reading the guest, whose
# writes then wait (flow control) instead of piling up on the Mac; nothing is dropped. The guest
# writes 2 MB: with the limit it gets 80 KB out in 2 s (the 64 KiB and the sockets' buffers),
# without it 600 KB and more.
: > "$tmp/devs/a0.d/in"
dropped_before="$(port_field 3 dropped_to_device)"
touch "$tmp/devs/a0.d/stop"
echo 2000000 > "$FAKE_DIR/guest/3.flood.tmp" && mv "$FAKE_DIR/guest/3.flood.tmp" "$FAKE_DIR/guest/3.flood"
sleep 2
flooded="$(cat "$FAKE_DIR/guest/3.flooded" 2>/dev/null)"
check "a board that doesn't read: the guest's writes wait once 64 KiB are kept" yes \
  "$([[ -n $flooded && $flooded -gt 65536 && $flooded -lt 200000 ]] && echo yes || echo "no: the guest wrote ${flooded:-nothing}")"
rm "$tmp/devs/a0.d/stop"
for _ in $(seq 1 100); do
  [[ "$(wc -c < "$tmp/devs/a0.d/in" | tr -d ' ')" -ge 2000000 ]] && break
  sleep 0.2
done
check "a board that doesn't read: then all of it reaches the board, in order, nothing dropped" "ok $dropped_before" \
  "$(perl -e 'local $/; open(my $f, "<", $ARGV[0]) or die; my $d = <$f>; my $want = join "", map { sprintf "%07d\n", $_ } 0 .. 249_999;
    print $d eq $want ? "ok" : "no: " . length($d) . " bytes"' "$tmp/devs/a0.d/in") $(port_field 3 dropped_to_device)"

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

# ------------------------------------------------------------------------------------ recording

# A recording's blocks, one line each: packet <interface> <in|out> <bytes>, event <interface>
# <comment> <dropped>, interface <index> <name> <label> <baud>. Usage: blocks <file>
blocks() {
  perl -I"$root/libexec/qnx-mac" -MPcapng -e 'my $r = Pcapng::Reader->open($ARGV[0]);
    while (my $b = $r->next_block) {
      if ($b->{type} eq "packet") { print "packet $b->{if} ", $b->{direction} // "none", " $b->{data}\n" }
      elsif ($b->{type} eq "event") { print "event $b->{if} $b->{comment} $b->{dropped}\n" }
      elsif ($b->{type} eq "interface") { print "interface $b->{index} $b->{name} ", $b->{description} // "-", " $b->{speed}\n" }
    }
    print "truncated\n" if $r->truncated' "$1"
}
info() { "$qnx_mac" serial info --json "$1" > "$tmp/info.json" 2>"$tmp/err"; }
# A value in serial info's JSON, by its path: info_field interfaces.0.device; a list's length with
# a path ending in .length; each item's field, joined with commas, with a * in the path.
info_field() {
  perl -MJSON::PP -e 'local $/; open(my $f, "<", shift) or die; my @v = (decode_json(<$f>));
    for my $k (split /\./, $ARGV[0]) {
      @v = map { $k eq "*" ? @$_ : $k eq "length" ? scalar @$_ : ref $_ eq "ARRAY" ? $_->[$k] : $_->{$k} } @v;
    }
    print join ",", map { defined $_ ? (JSON::PP::is_bool($_) ? ($_ ? "true" : "false") : $_) : "null" } @v' "$tmp/info.json" "$1"
}

"$qnx_mac" vm start --json >"$result" 2>"$tmp/err"
attach "$tmp/devs/a0" --record rec1.pcapng --label A0 --baud 460800
recording="$home/recordings/rec1.pcapng"
check "attach --record: a bare name goes in QNX_MAC_HOME/recordings" "0 $recording" "$status $(json "$result" record)"
check "the recordings directory is mode 700" 700 "$(stat -f %Lp "$home/recordings")"
: > "$FAKE_DIR/guest/3.in"
: > "$tmp/devs/a0.d/in"
dev_send a0 "board says hi"
wait_for "the guest's bytes" content "$FAKE_DIR/guest/3.in" "board says hi"
guest_send 3 "qnx answers"
wait_for "the board's bytes" content "$tmp/devs/a0.d/in" "qnx answers"
touch "$tmp/devs/a0.d/unplug"
wait_field 3 device_state waiting
rm "$tmp/devs/a0.d/unplug"
wait_field 3 device_state open
"$qnx_mac" vm serial detach 3 --json >"$result"
check "detach: names the recording" "$recording" "$(perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{detached}[0]{record}' < "$result")"
check "the recording: the device, its label and rate, both directions, the events in order" \
  "interface 0 $tmp/devs/a0 A0 460800|packet 0 in board says hi|packet 0 out qnx answers|event 0 device gone 0|event 0 device back 0|event 0 recording stopped 0" \
  "$(blocks "$recording" | paste -sd'|' -)"
# The events' drop count (isb_ifdrop) counts packets, as pcapng defines it: here the guest's two
# writes while the board is unplugged (4 and 6 bytes).
attach "$tmp/devs/a0" --record rec-drops.pcapng
touch "$tmp/devs/a0.d/unplug"
wait_field 3 device_state waiting
guest_send 3 "lost"
wait_field 3 dropped_to_device 4
guest_send 3 "again!"
wait_field 3 dropped_to_device 10
rm "$tmp/devs/a0.d/unplug"
wait_field 3 device_state open
"$qnx_mac" vm serial detach 3 --json >"$result"
check "the events count dropped packets, not bytes" "event 0 device gone 0|event 0 device back 2|event 0 recording stopped 2" \
  "$(blocks "$home/recordings/rec-drops.pcapng" | grep '^event' | paste -sd'|' -)"
attach "$tmp/devs/a0" --record rec1.pcapng
check "attach --record to an existing file: refused" "1 $recording already exists: give the recording another name, or remove it" "$status $(json "$result" error)"
check "a refused attach leaves the port free" false "$(port_field 3 attached)"
check "a refused attach leaves the recording as it was" 6 "$(blocks "$recording" | wc -l | tr -d ' ')"
if command -v tcpdump >/dev/null; then
  check "tcpdump reads the recording" "0 2" "$(tcpdump -r "$recording" -nn >"$tmp/tcpdump" 2>/dev/null; echo "$? $(grep -c UNSUPPORTED "$tmp/tcpdump")")"
else
  echo "skipped: tcpdump isn't installed"
fi

# A recording that can't be written any more ends and says why, and the bridge goes on: a full disk,
# played by a 2 KiB file size limit, with SIGXFSZ ignored so that the write fails instead.
limited() { (ulimit -f 2; perl -e '$SIG{XFSZ} = "IGNORE"; exec @ARGV' "$@"); }
: > "$FAKE_DIR/guest/3.in"
limited "$qnx_mac" vm serial attach --json "$tmp/devs/a0" --port 3 --record "$tmp/full.pcapng" >"$result" 2>"$tmp/err"
check "attach --record with 2 KiB of room: attached" "true" "$(json "$result" ok)"
big="$(perl -e 'print "x" x 3000')"
dev_send a0 "$big"
wait_for "the guest's bytes" content "$FAKE_DIR/guest/3.in" "$big"
full_error="can't write $tmp/full.pcapng: File too large"
wait_field 3 record_error "$full_error"
wait_field 3 bytes_to_vm 3000
check "a recording that can't be written: list says why" "$full_error" "$(port_field 3 record_error)"
check "a recording that can't be written: the bridge goes on" "3000 open" "$(port_field 3 bytes_to_vm) $(port_field 3 device_state)"
"$qnx_mac" vm serial detach 3 --json >"$result"
check "a recording that can't be written: detach says why" "$full_error" \
  "$(perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{detached}[0]{record_error}' < "$result")"

# serial info: what the recording holds.
info "$recording"
check "serial info: the interface" "$tmp/devs/a0 A0 460800 1 13 1 11" \
  "$(for f in device label baud packets_from_device bytes_from_device packets_to_device bytes_to_device; do info_field "interfaces.0.$f"; echo; done | paste -sd' ' -)"
check "serial info: the events" "device gone,device back,recording stopped" "$(info_field 'events.*.event')"
check "serial info: who recorded it" yes "$([[ "$(info_field recorded_by)" == "qnx-mac vm serial attach "*"--record rec1.pcapng"* ]] && echo yes || echo no)"
check "serial info: not cut off, nothing unknown" "false 0" "$(info_field truncated) $(info_field unknown_blocks)"
# Cut in the middle of the last block, it reads up to the cut.
size="$(stat -f %z "$recording")"
head -c $((size - 10)) "$recording" > "$tmp/cut.pcapng"
info "$tmp/cut.pcapng"
check "serial info: a cut recording reads up to the cut" "true 2" "$(info_field truncated) $(info_field events.length)"
# A block of a kind qnx-mac doesn't write (another tool's) is skipped.
perl -e 'local $/; open(my $f, "<", $ARGV[0]) or die; binmode $f; my $d = <$f>;
  my $shb = unpack("V", substr($d, 4, 4)); my $idb = unpack("V", substr($d, $shb + 4, 4));
  my $odd = pack("VV", 0x0BAD, 16) . "abcd" . pack("V", 16);
  print substr($d, 0, $shb + $idb), $odd, substr($d, $shb + $idb)' "$recording" > "$tmp/odd.pcapng"
info "$tmp/odd.pcapng"
check "serial info: an unknown block is skipped" "1 1 1" "$(info_field unknown_blocks) $(info_field interfaces.0.packets_from_device) $(info_field interfaces.0.packets_to_device)"
# An interface's first and last packets are its earliest and latest, whatever order the file has.
perl -I"$root/libexec/qnx-mac" -MPcapng -e 'my $w = Pcapng->create($ARGV[0], merge_us => 0); $w->add_interface(name => "d");
  $w->packet(0, "in", "late", 3_000_000_000); $w->packet(0, "in", "early", 1_000_000_000); $w->packet(0, "in", "middle", 2_000_000_000);
  $w->close' "$tmp/unordered.pcapng"
info "$tmp/unordered.pcapng"
check "serial info: first and last are the earliest and latest packets" "0 2 2" \
  "$(info_field interfaces.0.first_seconds) $(info_field interfaces.0.last_seconds) $(info_field duration_seconds)"
# Damaged blocks are skipped and counted, never read as packets, and Perl says nothing on stderr: the
# first packet (13 bytes, "board says hi") made to say it holds 1000, a packet block of 12 bytes
# added, and the first packet's direction option made to run past its block.
damage() {  # Usage: damage <recording> caplen|short|option > <damaged copy>
  perl -e 'local $/; open(my $f, "<", $ARGV[0]) or die; binmode $f; my $d = <$f>; binmode STDOUT;
    my $shb = unpack("V", substr($d, 4, 4)); my $epb = $shb + unpack("V", substr($d, $shb + 4, 4));
    if ($ARGV[1] eq "caplen") { substr($d, $epb + 20, 4) = pack("V", 1000) }
    elsif ($ARGV[1] eq "short") { substr($d, $epb, 0) = pack("VVV", 6, 12, 12) }
    else { substr($d, $epb + 28 + 16 + 2, 2) = pack("v", 200) }
    print $d' "$1" "$2"
}
for how in caplen short option; do
  damage "$recording" "$how" > "$tmp/damaged.pcapng"
  info "$tmp/damaged.pcapng"
  check "serial info: a damaged block ($how) is counted, skipped, and nothing is said on stderr" \
    "1 $([[ $how == short ]] && echo 1 || echo 0) 1 false |" \
    "$(info_field corrupt_blocks) $(info_field interfaces.0.packets_from_device) $(info_field interfaces.0.packets_to_device) $(info_field truncated) |$(cat "$tmp/err")"
done
"$qnx_mac" serial info --json "$tmp/err" > "$tmp/info.json"
check "serial info: a file that isn't a recording" "1 $tmp/err isn't a pcapng recording" "$? $(info_field error)"

# Merging: writes towards the device within --merge-us of the first are one packet; reads from it
# never are.
perl -I"$root/libexec/qnx-mac" -MPcapng -e 'for my $merge (1000, 0) {
    my $w = Pcapng->create("$ARGV[0].$merge", merge_us => $merge); $w->add_interface(name => "d");
    my $t = 1_000_000_000;
    $w->packet(0, "out", "a", $t); $w->packet(0, "out", "b", $t + 100_000); $w->packet(0, "out", "c", $t + 900_000);
    $w->packet(0, "out", "d", $t + 1_000_000); $w->packet(0, "in", "x", $t + 1_100_000); $w->packet(0, "in", "y", $t + 1_100_010);
    $w->close }' "$tmp/merge"
check "merging: one-byte writes to the device within 1 ms are one packet" "out abc|out d|in x|in y" \
  "$(blocks "$tmp/merge.1000" | grep '^packet' | cut -d' ' -f3- | paste -sd'|' -)"
check "merging: --merge-us 0 keeps every write apart" "out a|out b|out c|out d|in x|in y" \
  "$(blocks "$tmp/merge.0" | grep '^packet' | cut -d' ' -f3- | paste -sd'|' -)"
# Timestamps are whole nanoseconds: a double holds only 256 ns steps at today's dates.
check "timestamps are whole nanoseconds, not a double's 256 ns steps" yes \
  "$(perl -I"$root/libexec/qnx-mac" -MPcapng -e 'my $w = Pcapng->create($ARGV[0]); my @t = map { $w->now_ns } 1 .. 20; $w->close;
    print((grep { /^[0-9]+$/ && $_ % 256 } @t) ? "yes" : "no: @t")' "$tmp/clock.pcapng")"
# And read back to the nanosecond at another tool's resolution, 2^-30 s: 1700000000 s and 3 units.
perl -I"$root/libexec/qnx-mac" -MPcapng -e 'my $w = Pcapng->create($ARGV[0], merge_us => 0); $w->add_interface(name => "d");
  $w->packet(0, "in", "x", 1); $w->close;
  open(my $f, "<", $ARGV[0]) or die; binmode $f; local $/; my $d = <$f>; close $f;
  my $shb = unpack("V", substr($d, 4, 4)); my $idb = unpack("V", substr($d, $shb + 4, 4));
  my $o = index($d, pack("vv", 9, 1), $shb); substr($d, $o + 4, 1) = pack("C", 0x9e);
  my $ts = (1700000000 << 30) + 3; substr($d, $shb + $idb + 12, 8) = pack("VV", $ts >> 32, $ts & 0xFFFFFFFF);
  open($f, ">", $ARGV[0]) or die; binmode $f; print $f $d' "$tmp/binary.pcapng"
check "a timestamp in 2^-30 s reads back to the nanosecond" 1700000000000000002 \
  "$(perl -I"$root/libexec/qnx-mac" -MPcapng -e 'my $r = Pcapng::Reader->open($ARGV[0]); while (my $b = $r->next_block) { print $b->{t} if $b->{type} eq "packet" }' "$tmp/binary.pcapng")"
attach "$tmp/devs/a0" --merge-us x
check "attach --merge-us x: refused" "1 --merge-us must be a whole number of microseconds, 0 to keep every write apart" "$status $(json "$result" error)"

# serial record: no VM needed; several devices, each with its label; nothing is written to them.
"$qnx_mac" vm stop >/dev/null 2>&1
: > "$tmp/devs/a0.d/in"
"$qnx_mac" serial record --json "$tmp/devs/a0" "$tmp/devs/a1" --output "$tmp/bench.pcapng" --baud 460800 \
  --label A0 --label A1 --duration 2 >"$tmp/record.json" 2>"$tmp/err" &
recorder=$!
sleep 0.7
dev_send a0 "zero"
dev_send a1 "one!"
attach "$tmp/devs/a0"
check "a device being recorded can't be attached" yes "$([[ "$(json "$result" error)" == *"in use by a qnx-mac serial record (process $recorder)" || "$(json "$result" error)" == "the persistent VM isn't running"* ]] && echo yes || echo "no: $(json "$result" error)")"
wait "$recorder"
check "serial record: exits 0 after --duration" "0 duration" "$? $(json "$tmp/record.json" stopped_by)"
check "serial record: each device's bytes" "A0 4 A1 4" \
  "$(perl -MJSON::PP -e 'local $/; print join " ", map { "$_->{label} $_->{bytes}" } @{decode_json(<STDIN>)->{interfaces}}' < "$tmp/record.json")"
check "serial record: nothing is written to the devices" "" "$(cat "$tmp/devs/a0.d/in")"
check "serial record: the recording (sorted: the two devices' bytes come in either order)" "event 0 recording stopped 0|event 1 recording stopped 0|interface 0 $tmp/devs/a0 A0 460800|interface 1 $tmp/devs/a1 A1 460800|packet 0 in zero|packet 1 in one!" \
  "$(blocks "$tmp/bench.pcapng" | sort | paste -sd'|' -)"
"$qnx_mac" serial record "$tmp/devs/a0" --output "$tmp/ctrl-c.pcapng" >"$tmp/out" 2>"$tmp/err" &
recorder=$!
sleep 0.7
kill -INT "$recorder"
wait "$recorder"
check "serial record: Ctrl-C ends it normally" "0 recorded" "$? $(head -1 "$tmp/out" | cut -d' ' -f1)"
"$qnx_mac" serial record "$tmp/devs/a0" >"$result" 2>&1
check "serial record without --output: usage" 1 "$?"

# ------------------------------------------------------------------------------------- replay

# A synthetic recording: interface 0 sends p00 to p40 every 125 ms (5 s in all), with a write to the
# device between them that a replay must not play; interface 1 sends q0 to q4, starting 0.5 s later.
perl -I"$root/libexec/qnx-mac" -MPcapng -e 'my $w = Pcapng->create($ARGV[0], merge_us => 0);
  $w->add_interface(name => "/dev/cu.fake0", description => "A0", speed => 460800);
  $w->add_interface(name => "/dev/cu.fake1", description => "A1", speed => 115200);
  my $t0 = 1_700_000_000_000_000_000;
  for my $i (0 .. 40) {
    $w->packet(0, "in", sprintf("p%02d", $i), $t0 + $i * 125_000_000);
    $w->packet(0, "out", "cmd", $t0 + $i * 125_000_000 + 1_000_000) if $i % 10 == 0;
    $w->packet(1, "in", "q$i", $t0 + 500_000_000 + $i * 250_000_000) if $i < 5;
  }
  $w->event(0, "recording stopped", 0); $w->close' "$tmp/synthetic.pcapng"
replay() { "$qnx_mac" vm serial replay --json "$@" >"$result" 2>"$tmp/err"; status=$?; }
step() { "$qnx_mac" vm serial step --json "$@" >"$result" 2>"$tmp/err"; status=$?; }
# The span between the first and the last read of a port by the guest, in seconds.
arrival_span() { perl -ne '($t) = split; $first //= $t; $last = $t; END { printf "%.3f", $last - $first }' "$FAKE_DIR/guest/$1.times"; }
# Whether a number is within a bound of another. Usage: near <value> <target> <bound>
near() { perl -e 'print abs($ARGV[0] - $ARGV[1]) <= $ARGV[2] ? "yes" : "no: $ARGV[0] for $ARGV[1]"' "$1" "$2" "$3"; }
fresh_guest() { rm -f "$FAKE_DIR/guest/$1.in" "$FAKE_DIR/guest/$1.times"; }
# Waits for a port to be free again, the replay done. Usage: wait_free <port> [<seconds>]
wait_free() {
  local i
  for ((i = 0; i < ${2:-10} * 10; i++)); do
    [[ "$(port_field "$1" attached)" == false ]] && return 0
    sleep 0.1
  done
  echo "(port $1 still attached)"
}
expected_p="$(for i in $(seq 0 40); do printf 'p%02d' "$i"; done)"

"$qnx_mac" vm start --json >"$result" 2>"$tmp/err"
replay "$tmp/synthetic.pcapng" --port 3
check "replay with two interfaces and no --interface: refused" \
  "1 $tmp/synthetic.pcapng has 2 interfaces: choose one with --interface, or several with --map (qnx-mac serial info lists them)" \
  "$status $(json "$result" error)"
replay "$tmp/synthetic.pcapng" --interface A0 --speed 0
check "replay --speed 0: refused" "1 --speed must be a factor from 0.01 to 1000, such as 1 (real time) or 4" "$status $(json "$result" error)"
replay "$tmp/synthetic.pcapng" --interface A0 --max --step
check "replay --max --step: refused" "1 choose one of --speed, --max and --step" "$status $(json "$result" error)"
replay "$tmp/synthetic.pcapng" --interface 0 --from 9
check "replay of an empty part: refused" "1 $tmp/synthetic.pcapng has no packets from the device in that part to replay" "$status $(json "$result" error)"

# Real time: the span is kept within 50 ms over 5 s, and what was written to the device isn't played.
fresh_guest 3
replay "$tmp/synthetic.pcapng" --interface A0 --port 3
check "replay: starts" "0 3 /dev/ser3 speed 1 41" \
  "$status $(perl -MJSON::PP -e 'local $/; my $j = decode_json(<STDIN>); print "$j->{ports}[0]{port} $j->{ports}[0]{guest_device} $j->{mode} $j->{speed} $j->{packets}"' < "$result")"
check "replay: the port shows it" "replay playing" "$(port_field 3 mode) $(port_field 3 state)"
attach "$tmp/devs/a0" --port 3
check "a replaying port can't be attached" "1 port 3 is in use: a replay of $tmp/synthetic.pcapng (process $(port_field 3 pid)); detach it with: qnx-mac vm serial detach 3" "$status $(json "$result" error)"
"$qnx_mac" vm serial reset 3 --json >"$result" 2>/dev/null
check "reset of a replaying port: refused" "port 3 is replaying a recording: there is no board to reset" "$(json "$result" error)"
wait_free 3 10
check "replay --speed 1: every packet from the device, in order, nothing else" "$expected_p" "$(cat "$FAKE_DIR/guest/3.in")"
check "replay --speed 1: the 5 s span is kept within 50 ms" yes "$(near "$(arrival_span 3)" 5.0 0.05)"
check "replay: the port is free when it ends" false "$(port_field 3 attached)"
check "replay: list shows its result" "41 41" "$("$qnx_mac" vm serial list --json | perl -MJSON::PP -e 'local $/; my ($p) = grep { $_->{port} == 3 } @{decode_json(<STDIN>)->{ports}}; print "$p->{last_replay}{sent_packets} ", 41 - $p->{last_replay}{remaining_packets}')"

fresh_guest 3
replay "$tmp/synthetic.pcapng" --interface 0 --port 3 --speed 4
wait_free 3 5
check "replay --speed 4: a quarter of the span" yes "$(near "$(arrival_span 3)" 1.25 0.05)"
check "replay --speed 4: every packet" "$expected_p" "$(cat "$FAKE_DIR/guest/3.in")"
fresh_guest 3
replay "$tmp/synthetic.pcapng" --interface 0 --port 3 --max
wait_free 3 5
check "replay --max: waits for nothing" yes "$(near "$(arrival_span 3)" 0 0.2)"
check "replay --max: every packet" "$expected_p" "$(cat "$FAKE_DIR/guest/3.in")"
fresh_guest 3
replay "$tmp/synthetic.pcapng" --interface 0 --port 3 --max --from 1 --to 2
wait_free 3 5
check "replay --from 1 --to 2: only that part" "p08p09p10p11p12p13p14p15" "$(cat "$FAKE_DIR/guest/3.in")"

# --map: two devices into two ports, on one clock.
fresh_guest 3
fresh_guest 4
replay "$tmp/synthetic.pcapng" --map A0=3 --map 1=4
check "replay --map: two ports" "0 3 4" "$status $(perl -MJSON::PP -e 'local $/; print join " ", map { $_->{port} } @{decode_json(<STDIN>)->{ports}}' < "$result")"
check "vm status counts both ports of a --map replay" 2 "$("$qnx_mac" vm status --json | perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{serial_attached}')"
wait_free 3 10
check "replay --map: each port gets its device's packets" "$expected_p q0q1q2q3q4" "$(cat "$FAKE_DIR/guest/3.in") $(cat "$FAKE_DIR/guest/4.in")"
check "replay --map: their relative timing is kept" yes \
  "$(near "$(perl -e 'open(my $a, "<", $ARGV[0]); open(my $b, "<", $ARGV[1]); my ($x) = split " ", <$a>; my ($y) = split " ", <$b>; printf "%.3f", $y - $x' "$FAKE_DIR/guest/3.times" "$FAKE_DIR/guest/4.times")" 0.5 0.05)"

# --loop: the part again and again, each pass starting one average packet interval (here 125 ms,
# 12.5 ms at 10x) after the previous pass's last packet, not with it.
fresh_guest 3
replay "$tmp/synthetic.pcapng" --interface 0 --port 3 --speed 10 --loop
check "replay --loop: starts" "0 true" "$status $(json "$result" loop)"
sleep 1.4
"$qnx_mac" vm serial detach 3 --json >"$result"
check "replay --loop: two passes or more, each whole and in order" "$expected_p$expected_p" "$(head -c $((2 * 41 * 3)) "$FAKE_DIR/guest/3.in")"
check "replay --loop: detach counts the passes" yes \
  "$(perl -MJSON::PP -e 'local $/; my $l = decode_json(<STDIN>)->{detached}[0]{loops}; print $l >= 2 ? "yes" : "no: $l"' < "$result")"
# When the guest read the last packet of the first pass (bytes 120 to 122) and the first of the
# second (123 to 125).
check "replay --loop: the next pass starts a packet interval after the last packet" yes \
  "$(perl -e 'my ($at, %when); while (<>) { my ($t, $n) = split; for my $b ($at .. $at + $n - 1) { $when{$b} = $t } $at += $n }
    my $gap = $when{123} - $when{120}; print $gap > 0.006 && $gap < 0.03 ? "yes" : "no: ${gap}s"' "$FAKE_DIR/guest/3.times")"
perl -I"$root/libexec/qnx-mac" -MPcapng -e 'my $w = Pcapng->create($ARGV[0]); $w->add_interface(name => "/dev/cu.one");
  $w->packet(0, "in", "only", 1_000_000_000); $w->close' "$tmp/one.pcapng"
replay "$tmp/one.pcapng" --port 3 --loop
check "replay --loop of a part with no length: refused" \
  "1 --loop needs a part that lasts, and $tmp/one.pcapng has one packet from the device there: give --to to say when each pass ends, or --max to repeat it as fast as QNX reads" \
  "$status $(json "$result" error)"
replay "$tmp/synthetic.pcapng" --interface 0 --port 3 --from 5 --loop
check "replay --loop from the last packet: refused" yes "$([[ $status == 1 && "$(json "$result" error)" == "--loop needs a part that lasts"* ]] && echo yes || echo "no: $status $(json "$result" error)")"
check "a refused replay leaves the port free" false "$(port_field 3 attached)"

# --step: nothing until asked, then exactly what was asked for.
fresh_guest 3
replay "$tmp/synthetic.pcapng" --interface 0 --port 3 --step
sleep 1
check "replay --step: nothing is sent before a step" "" "$(cat "$FAKE_DIR/guest/3.in" 2>/dev/null)"
check "replay --step: waits for a step" waiting_for_step "$(port_field 3 state)"
step 3
check "step: one packet" "0 1 3 40 false" "$status $(for f in sent_packets sent_bytes remaining_packets "done"; do json "$result" $f; echo; done | paste -sd' ' -)"
wait_for "the step's packet" content "$FAKE_DIR/guest/3.in" "p00"
check "step: the guest got it" p00 "$(cat "$FAKE_DIR/guest/3.in")"
step 3 --packets 3
check "step --packets 3" "3 0.375" "$(json "$result" sent_packets) $(json "$result" position_seconds)"
step 3 --seconds 0.3
check "step --seconds 0.3: the packets in the next 0.3 s of the recording" "2 0.675" "$(json "$result" sent_packets) $(json "$result" position_seconds)"
wait_for "the steps' packets" content "$FAKE_DIR/guest/3.in" "p00p01p02p03p04p05"
check "step: exactly the packets asked for" "p00p01p02p03p04p05" "$(cat "$FAKE_DIR/guest/3.in")"
step 3 --packets 100
check "step to the end: done" "35 0 true" "$(json "$result" sent_packets) $(json "$result" remaining_packets) $(json "$result" "done")"
wait_free 3 5
check "a stepped replay ends after its last packet" false "$(port_field 3 attached)"
# --step with --map: each port goes at its own pace; a step sends only its port's packets.
fresh_guest 3
fresh_guest 4
replay "$tmp/synthetic.pcapng" --map A0=3 --map A1=4 --step
step 4
check "step on one port of a --map replay: that port's next packet" "0 4 1 4 false" \
  "$status $(for f in port sent_packets remaining_packets "done"; do json "$result" $f; echo; done | paste -sd' ' -)"
step 3 --packets 2
check "step on the other port: its own next packets" "3 2 39" "$(json "$result" port) $(json "$result" sent_packets) $(json "$result" remaining_packets)"
step 4 --seconds 0.5
check "step --seconds on a --map port: that port's next 0.5 s" "2 1 2" "$(json "$result" sent_packets) $(json "$result" position_seconds) $(json "$result" remaining_packets)"
wait_for "port 3's packets" content "$FAKE_DIR/guest/3.in" "p00p01"
wait_for "port 4's packets" content "$FAKE_DIR/guest/4.in" "q0q1q2"
check "step with --map: each port got only its own packets" "p00p01 q0q1q2" "$(cat "$FAKE_DIR/guest/3.in") $(cat "$FAKE_DIR/guest/4.in")"
step 4 --packets 10
check "step to the end of one port: it is done, the replay goes on" "2 0 true true" \
  "$(json "$result" sent_packets) $(json "$result" remaining_packets) $(json "$result" "done") $(port_field 3 attached)"
"$qnx_mac" vm serial detach 3 --json >/dev/null
replay "$tmp/synthetic.pcapng" --interface 0 --port 3
step 3
check "step on a replay that isn't stepped: refused" "1 port 3's replay isn't stepped: start it with --step" "$status $(json "$result" error)"
"$qnx_mac" vm serial detach 3 --json >"$result"
check "detach a replay: its result" "replay $tmp/synthetic.pcapng yes" \
  "$(perl -MJSON::PP -e 'local $/; my $d = decode_json(<STDIN>)->{detached}[0]; print "$d->{mode} $d->{file} ", ($d->{sent_packets} < 41 ? "yes" : "no")' < "$result")"
step 3
check "step with nothing replaying: refused" "1 nothing is replaying on port 3: start a replay with qnx-mac vm serial replay <file> --step" "$status $(json "$result" error)"

# A guest that doesn't read: the replay waits and says so, and drops nothing.
perl -I"$root/libexec/qnx-mac" -MPcapng -e 'my $w = Pcapng->create($ARGV[0]); $w->add_interface(name => "/dev/cu.big");
  for my $i (0 .. 599) { $w->packet(0, "in", sprintf("%04d", $i) x 256, 1_000_000_000 + $i * 1000) } $w->close' "$tmp/big.pcapng"
fresh_guest 5
touch "$FAKE_DIR/guest/5.stop"
replay "$tmp/big.pcapng" --port 5 --max
sleep 1.5
check "a guest that doesn't read: the replay stalls" stalled "$(port_field 5 state)"
rm "$FAKE_DIR/guest/5.stop"
wait_free 5 10
check "a stalled replay drops nothing" 614400 "$(wc -c < "$FAKE_DIR/guest/5.in" | tr -d ' ')"
check "a stalled replay says how long it was held back" yes \
  "$("$qnx_mac" vm serial list --json | perl -MJSON::PP -e 'local $/; my ($p) = grep { $_->{port} == 5 } @{decode_json(<STDIN>)->{ports}}; print $p->{last_replay}{stalled_seconds} > 0.5 ? "yes" : "no: $p->{last_replay}{stalled_seconds}"')"

# A step that a program not reading holds back says so once the replay has been stalled for 5 s,
# instead of waiting a minute for an answer.
fresh_guest 5
touch "$FAKE_DIR/guest/5.stop"
replay "$tmp/big.pcapng" --port 5 --step
started=$SECONDS
step 5 --packets 600
waited=$((SECONDS - started))
check "step into a port QNX doesn't read: says the replay is stalled" "1 yes" \
  "$status $([[ "$(json "$result" error)" == "port 5's replay is stalled: the program in QNX isn't reading /dev/ser5, so the step's packets can't all go in"* ]] && echo yes || echo "no: $(json "$result" error)")"
check "step into a port QNX doesn't read: within seconds, not a minute" yes "$([[ $waited -le 15 ]] && echo yes || echo "no: ${waited}s")"
rm "$FAKE_DIR/guest/5.stop"
"$qnx_mac" vm serial detach 5 --json >/dev/null

# A long recording isn't held in memory: serial info adds it up as it reads, and a replay keeps an
# index and reads each packet from the file as it plays it. 150,000 packets (16 MB, about 3.5 minutes
# at 460800 baud) took 140 MB when they were read whole.
perl -I"$root/libexec/qnx-mac" -MPcapng -e 'my $w = Pcapng->create($ARGV[0], merge_us => 0); $w->add_interface(name => "/dev/cu.long");
  my $chunk = "x" x 64; for my $i (0 .. 149_999) { $w->packet(0, "in", $chunk, 1_000_000_000 + $i * 1_388_889) } $w->close' "$tmp/long.pcapng"
under() {  # Usage: under <megabytes> <bytes>
  perl -e 'print $ARGV[1] =~ /^[0-9]+$/ && $ARGV[1] < $ARGV[0] * 1048576 ? "yes" : "no: $ARGV[1] bytes"' "$1" "$2"
}
check "serial info of a long recording: under 30 MB" yes \
  "$(under 30 "$(/usr/bin/time -l "$qnx_mac" serial info --json "$tmp/long.pcapng" 2>&1 >/dev/null | awk '/maximum resident/ { print $1 }')")"
/usr/bin/time -l "$qnx_mac" vm serial replay --json "$tmp/long.pcapng" --port 7 >"$result" 2>"$tmp/time"
check "replay of a long recording: under 60 MB while it loads" yes "$(under 60 "$(awk '/maximum resident/ { print $1 }' "$tmp/time")")"
check "replay of a long recording: its helper under 30 MB" yes "$(under 30 "$(($(ps -o rss= -p "$(json "$result" pid)") * 1024))")"
"$qnx_mac" vm serial detach 7 --json >/dev/null

# --capture: what the program writes back is recorded, with what was played, until detach.
touch "$FAKE_DIR/guest/6.echo"
replay "$tmp/synthetic.pcapng" --interface 0 --port 6 --max --capture "$tmp/capture.pcapng"
check "replay --capture" "0 $tmp/capture.pcapng" "$status $(json "$result" capture)"
sleep 1
check "with --capture the replay keeps the port after its last packet" "true capturing" "$(port_field 6 attached) $(port_field 6 state)"
"$qnx_mac" vm serial detach 6 --json >"$result"
check "the capture has what was played and what came back" "41 41 $expected_p $expected_p" \
  "$(blocks "$tmp/capture.pcapng" | perl -ne '$i++, $in .= $1 if /^packet 0 in (.*)/; $o .= $1 if /^packet 0 out (.*)/; END { print "$i ", ($o =~ tr/p//), " $in $o" }')"
# A capture that can't be written any more ends and says why, and the replay goes on.
limited "$qnx_mac" vm serial replay --json "$tmp/synthetic.pcapng" --interface 0 --port 6 --max --capture "$tmp/full-capture.pcapng" >"$result" 2>"$tmp/err"
full_error="can't write $tmp/full-capture.pcapng: File too large"
wait_field 6 state capturing
check "a capture that can't be written: list says why" "$full_error" "$(port_field 6 record_error)"
check "a capture that can't be written: the replay goes on" 41 "$(port_field 6 sent_packets)"
"$qnx_mac" vm serial detach 6 --json >"$result"
check "a capture that can't be written: detach says why" "$full_error" \
  "$(perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{detached}[0]{record_error}' < "$result")"
rm "$FAKE_DIR/guest/6.echo"
"$qnx_mac" vm stop >/dev/null 2>&1
replay "$tmp/synthetic.pcapng" --interface 0
check "replay with the VM stopped: refused" "1 the persistent VM isn't running; start it with: qnx-mac vm start" "$status $(json "$result" error)"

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
