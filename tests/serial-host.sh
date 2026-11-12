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

if [[ $failures -gt 0 ]]; then
  echo "serial-host: $failures FAILED"
  exit 1
fi
echo "serial-host: PASS"
