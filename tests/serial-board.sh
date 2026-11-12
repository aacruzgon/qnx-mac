#!/bin/bash
# Checks qnx-mac's serial bridge against a real ESP32-style board (one whose DTR and RTS drive its
# reset and boot-mode pins, as ESP32 DevKits' are), on the Mac side only: the guest is the fake QEMU
# of tests/serial-host.sh, so no VM is needed. Opt-in, never run in CI:
#
#   QNX_MAC_TEST_SERIAL_BOARD=/dev/cu.usbserial-XXXX /bin/bash tests/serial-board.sh
#
# It needs only the ESP32 ROM's boot line at 115200 baud ("rst:0x1 (POWERON_RESET),boot:0x13
# (SPI_FAST_FLASH_BOOT)"), not the firmware's protocol. It checks that TIOCEXCL keeps other programs
# out, that attaching and detaching never reboot the board (ten times), that --reset and vm serial
# reset reboot it exactly once each into a normal boot, and that rates termios hasn't (IOSSIOSPEED)
# read back. With QNX_MAC_TEST_SERIAL_UNPLUG=1 it also asks you to unplug the board and plug it back
# in, and checks that the bridge opens it again; QNX_MAC_TEST_SERIAL_UNPLUG_SECONDS (default 60) is
# how long it waits for each. It leaves the board running.
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT

board="${QNX_MAC_TEST_SERIAL_BOARD:-}"
if [[ -z "$board" ]]; then
  echo "serial-board: skipped (set QNX_MAC_TEST_SERIAL_BOARD=/dev/cu.<your board> to run it)"
  exit 0
fi
[[ -e "$board" ]] || { echo "serial-board: $board doesn't exist: is the board plugged in?" >&2; exit 2; }
if holders="$(lsof -t "$board" 2>/dev/null)" && [[ -n "$holders" ]]; then
  echo "serial-board: $board is open in another program (process $holders): close it first" >&2
  exit 2
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
qnx_mac="$root/bin/qnx-mac"
tmp="$(mktemp -d)"
home="$tmp/home"
mkdir -p "$home" "$tmp/bin" "$tmp/fake"
trap '"$qnx_mac" vm stop >/dev/null 2>&1; pkill -f "$tmp/" 2>/dev/null; rm -rf "$tmp"' EXIT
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

# A fake VM, as in tests/serial-host.sh: fake docker and ssh, and the fake QEMU serving the ports.
cat > "$tmp/bin/docker" <<'EOF'
#!/bin/bash
case "$1" in
  info) exit 0 ;;
  image) [[ "$*" != *--format* ]] || echo sha256:fake; exit 0 ;;
esac
[[ "$*" == *mkqnximage* ]] || exit 0
while [[ $# -gt 0 && "$1" != -w ]]; do shift; done
mkdir -p "$2/output"
echo image > "$2/output/ifs.bin"; echo disk > "$2/output/disk-qemu"; echo descriptor > "$2/output/disk-qemu.vmdk"
EOF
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
guest="$FAKE_DIR/guest/3.in"
"$qnx_mac" vm start --json >"$tmp/result" 2>"$tmp/err" || { cat "$tmp/err" >&2; exit 2; }

# How many times the ROM said it booted in what the guest received, and how it booted.
boots() { grep -ao 'rst:0x[0-9a-f]*' "$guest" 2>/dev/null | wc -l | tr -d ' '; }
boot_modes() { grep -ao 'boot:0x[0-9a-f]* ([A-Z_]*' "$guest" 2>/dev/null | sed 's/.*(//' | sort -u | paste -sd, -; }
attach() { "$qnx_mac" vm serial attach --json --port 3 --baud 115200 "$@" "$board" >"$tmp/result" 2>"$tmp/err"; }
detach() { "$qnx_mac" vm serial detach 3 --json >"$tmp/detached" 2>"$tmp/err"; }

# TIOCEXCL: while the bridge has the board, every other open fails with "Resource busy".
attach
check "attach the board" "true open" "$(json "$tmp/result" ok) $(json "$tmp/result" device_state)"
check "another program can't open it: Resource busy" "Resource busy" \
  "$(perl -e 'open(my $f, "+<", $ARGV[0]) ? print "opened" : print "$!"' "$board")"
check "another program can't open it read-only either" "Resource busy" \
  "$(perl -e 'open(my $f, "<", $ARGV[0]) ? print "opened" : print "$!"' "$board")"
check "lsof names the bridge as the holder" "$(json "$tmp/result" pid)" "$(lsof -t "$board" 2>/dev/null | head -1)"
sleep 2
check "attach without --reset doesn't reboot the board" 0 "$(boots)"
detach

# Ten times attach and detach: never a reboot.
: > "$guest"
for _ in 1 2 3 4 5 6 7 8 9 10; do
  attach
  sleep 0.5
  detach
done
attach
sleep 2
check "ten attaches and detaches don't reboot the board" 0 "$(boots)"
detach
check "after detach the board is free" "" "$(lsof -t "$board" 2>/dev/null)"

# --reset and vm serial reset: one normal boot each.
: > "$guest"
attach --reset
sleep 3
check "attach --reset reboots the board once" 1 "$(boots)"
check "attach --reset: a normal boot, not the bootloader" SPI_FAST_FLASH_BOOT "$(boot_modes)"
"$qnx_mac" vm serial reset 3 --json >"$tmp/reset" 2>"$tmp/err"
check "vm serial reset" true "$(json "$tmp/reset" reset)"
sleep 3
check "vm serial reset reboots it once more" 2 "$(boots)"
check "vm serial reset: a normal boot" SPI_FAST_FLASH_BOOT "$(boot_modes)"

# Unplugging, by hand.
if [[ "${QNX_MAC_TEST_SERIAL_UNPLUG:-0}" == 1 ]]; then
  limit="${QNX_MAC_TEST_SERIAL_UNPLUG_SECONDS:-60}"
  echo ">>> Unplug the board now (within $limit seconds)."
  for ((i = 0; i < limit * 10; i++)); do [[ -e "$board" ]] || break; sleep 0.1; done
  check "the board was unplugged" gone "$([[ -e "$board" ]] && echo there || echo gone)"
  sleep 1
  "$qnx_mac" vm serial list --json >"$tmp/list"
  check "unplugged: the port waits for it" waiting \
    "$(perl -MJSON::PP -e 'local $/; print((grep { $_->{port} == 3 } @{decode_json(<STDIN>)->{ports}})[0]{device_state})' < "$tmp/list")"
  echo ">>> Plug it back in now (within $limit seconds)."
  for ((i = 0; i < limit * 10; i++)); do [[ -e "$board" ]] && break; sleep 0.1; done
  : > "$guest"
  sleep 3
  "$qnx_mac" vm serial list --json >"$tmp/list"
  check "plugged back in: the bridge opened it again" "open 1" \
    "$(perl -MJSON::PP -e 'local $/; my ($p) = grep { $_->{port} == 3 } @{decode_json(<STDIN>)->{ports}}; print "$p->{device_state} $p->{reopens}"' < "$tmp/list")"
  # USB powers the board, so it rebooted: what it sends once it is up reaches the guest (its ROM's
  # first lines come before macOS has the device again).
  check "plugged back in: the board's bytes reach the guest again" yes \
    "$([[ -s "$guest" ]] && echo yes || echo "no bytes in 3s")"
else
  echo "skipped: unplugging (set QNX_MAC_TEST_SERIAL_UNPLUG=1 to be asked to unplug the board)"
fi
detach

# Rates termios hasn't go through IOSSIOSPEED and read back as set; standard ones through termios.
check "rates read back as set" "115200 460800 921600 250000 1000000 2000000" \
  "$(perl -I"$root/libexec/qnx-mac" -MSerialDevice -e 'my @got;
    for my $b (115200, 460800, 921600, 250000, 1000000, 2000000) {
      my $fh = eval { SerialDevice::open_device($ARGV[0], $b) } or do { push @got, "error:$@"; next };
      push @got, SerialDevice::speed($fh); close $fh;
    } print "@got"' "$board")"

# Leave the board at its firmware's rate, running.
"$qnx_mac" vm stop >/dev/null 2>&1
check "nothing holds the board at the end" "" "$(lsof -t "$board" 2>/dev/null)"
if [[ $failures -gt 0 ]]; then
  echo "serial-board: $failures FAILED"
  exit 1
fi
echo "serial-board: PASS"
