#!/bin/bash
# Checks qnx-mac vm forward on the Mac alone, without QNX: a fake QEMU (tests/fake-serial-qemu) serves
# the QMP socket and really listens and relays for each forward, to a local server that stands in for
# the QNX program, so that curl through a forward works. Fake docker and ssh stand in for the image
# build and the VM's SSH; the fake ssh answers netstat with $FAKE_DIR/netstat. Covers add, list and
# rm with the VM running and stopped, the saved list, vm start and vm status, the QMP socket's
# directory, and the errors. Needs nothing but macOS and curl.
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT
unset QNX_MAC_CORE_STORE

root="$(cd "$(dirname "$0")/.." && pwd)"
qnx_mac="$root/bin/qnx-mac"
tmp="$(mktemp -d)"
# A QNX_MAC_HOME whose sockets' absolute paths are longer than macOS's 104-byte limit.
home="$tmp/a-long-directory-name-so-that-the-socket-paths-pass-the-104-byte-limit-of-macos/home"
mkdir -p "$home" "$tmp/bin" "$tmp/fake/guest/tcp"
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
# A field of a JSON result, as a path of keys and array indexes: json <file> forward.state, forwards.0.host_port
json() {
  perl -MJSON::PP -e 'local $/; open(my $f, "<", shift) or die; my $v = JSON::PP->new->utf8->decode(<$f>);
    for my $k (split /\./, shift) { $v = ref $v eq "ARRAY" ? $v->[$k] : $v->{$k} }
    print defined $v ? (JSON::PP::is_bool($v) ? ($v ? "true" : "false") : ref $v eq "ARRAY" ? scalar @$v : $v) : "null"' "$1" "$2"
}
valid_json() {
  perl -MJSON::PP -e 'local $/; JSON::PP->new->utf8->decode(<STDIN>); print "valid"' < "$1" 2>/dev/null
}
# A free port on 127.0.0.1, other than any already given out by this script.
given=" "
free_port() {
  local port
  while :; do
    port="$(perl -MIO::Socket::INET -e 'print IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", LocalPort => 0)->sockport')"
    [[ "$given" == *" $port "* ]] || break
  done
  given+="$port "
  echo "$port"
}
# What curl gets from a port on 127.0.0.1, or "curl <exit status>".
get() {
  local body
  body="$(curl -s -m 5 "http://127.0.0.1:$1/")" && echo "$body" || echo "curl $?"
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
# The VM's SSH: netstat prints what the test wrote; a shutdown stops the fake QEMU.
cat > "$tmp/bin/ssh" <<'EOF'
#!/bin/bash
case "$*" in
  *"shutdown -S reboot"*) kill "$(cat "$FAKE_DIR/qemu-pid")" 2>/dev/null; exit 255 ;;
  *"ls -d /tmp/qnx-mac-"*) echo 0 ;;
  *netstat*) [[ -e "$FAKE_DIR/netstat" ]] || exit 1; cat "$FAKE_DIR/netstat" ;;
esac
exit 0
EOF
ln -s "$root/tests/fake-serial-qemu" "$tmp/bin/qemu-system-aarch64"
chmod +x "$tmp/bin/docker" "$tmp/bin/ssh"
export PATH="$tmp/bin:$PATH" QNX_MAC_HOME="$home" FAKE_DIR="$tmp/fake" FAKE_TEST_PID=$$
vm_p="$home/vm/persistent"
result="$tmp/result.json"
err="$tmp/err"
# QNX's netstat: listen <address>.<port>... lines for netstat -an -f inet.
listening() {
  {
    printf 'Active Internet connections (including servers)\n'
    printf 'Proto Recv-Q Send-Q Local Address          Foreign Address        (state)    \n'
    printf 'tcp4       0      0 10.0.2.15.22           10.0.2.2.62710         ESTABLISHED\n'
    printf 'tcp4       0      0 *.22                   *.*                    LISTEN     \n'
    local where
    for where in "$@"; do printf 'tcp4       0      0 %-22s *.*                    LISTEN     \n' "$where"; done
    printf 'udp4       0      0 *.*                    *.*                    \n'
  } > "$FAKE_DIR/netstat"
}
# The stand-in for the QNX program: an HTTP server on 127.0.0.1, which guest port P leads to once
# $FAKE_DIR/guest/tcp/P names its port.
# In a subshell of its own, so that the EXIT trap's pkill makes no job report.
(perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 64, LocalAddr => "127.0.0.1", LocalPort => 0, ReuseAddr => 1) or die $!;
  open(my $f, ">", "$ARGV[0].tmp") or die; print $f $s->sockport, "\n"; close $f; rename "$ARGV[0].tmp", $ARGV[0];
  my $n = 0; while (my $c = $s->accept) { while (my $l = <$c>) { last if $l =~ /^\r?$/ } $n++;
  print $c "HTTP/1.0 200 OK\r\nContent-Length: ", length("hello from QNX $n\n"), "\r\n\r\nhello from QNX $n\n"; close $c }' \
  "$tmp/guest-port" "$tmp/" &)
for _ in $(seq 1 50); do [[ -s "$tmp/guest-port" ]] && break; sleep 0.1; done
guest_server="$(cat "$tmp/guest-port")"
serve() { echo "$guest_server" > "$FAKE_DIR/guest/tcp/$1"; }

p1="$(free_port)" p2="$(free_port)" p3="$(free_port)" taken="$(free_port)" spare="$(free_port)"

# ---------------------------------------------------------------------------- with the VM stopped

"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "list, no VM ever started: an empty list" "0 true stopped 0 0" \
  "$? $(json "$result" ok) $(json "$result" vm) $(json "$result" forwards) $(json "$result" extra)"
check "list, no forwards: says how to add one" "No forwards; qnx-mac vm forward add <port on QNX> adds one." \
  "$("$qnx_mac" vm forward list 2>&1)"

"$qnx_mac" vm forward add --json "$p1" >"$result" 2>"$err"
check "add with the VM stopped: exit 0, valid JSON" "0 valid" "$? $(valid_json "$result")"
check "add with the VM stopped: waiting, on the same port" "waiting 127.0.0.1 $p1 $p1 http://127.0.0.1:$p1/ null null" \
  "$(json "$result" forward.state) $(json "$result" forward.address) $(json "$result" forward.host_port) $(json "$result" forward.guest_port) $(json "$result" forward.url) $(json "$result" forward.error) $(json "$result" guest_listener)"
check "add with the VM stopped: saved" "proto=tcp address=127.0.0.1 host_port=$p1 guest_port=$p1" \
  "$(sed -E 's/ created=[0-9]+$//' "$vm_p/forwards")"
check "the saved list is private" 600 "$(stat -f %Lp "$vm_p/forwards")"
check "add with the VM stopped: says it applies at vm start" \
  "qnx-mac: saved 127.0.0.1:$p3 on the Mac to port $p3 on QNX, for when the persistent VM runs (qnx-mac vm start): http://127.0.0.1:$p3/" \
  "$("$qnx_mac" vm forward add "$p3" 2>&1)"
"$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1

# A guest port below 1024 has no same-numbered port on the Mac: one is chosen and saved.
"$qnx_mac" vm forward add --json 80 >"$result" 2>"$err"
low="$(json "$result" forward.host_port)"
check "add 80 with the VM stopped: a port from 1024 up is chosen" "0 yes" "$? $([[ "$low" -ge 1024 ]] && echo yes || echo no)"
check "add 80: saved with that port" 1 "$(grep -c "host_port=$low guest_port=80 " "$vm_p/forwards")"
"$qnx_mac" vm forward add --json 80 >"$result" 2>"$err"
check "add 80 again: the same forward, already there" "0 $low true" "$? $(json "$result" forward.host_port) $(json "$result" already)"
check "add 80 again: not saved twice" 1 "$(grep -c "guest_port=80 " "$vm_p/forwards")"

# Usage errors: exit 2, and a JSON result with --json.
usage_case() {  # Usage: usage_case <what> <expected error start> <vm forward arguments...>
  local what="$1" expected="$2"
  shift 2
  "$qnx_mac" vm forward "$@" --json >"$result" 2>"$err"
  check "usage: $what" "2 false $expected" "$? $(json "$result" ok) $(json "$result" error | cut -c1-${#expected})"
}
usage_case "add needs a port" "usage: qnx-mac vm forward add" add
usage_case "add 0" "the guest port must be a port number from 1 to 65535" add 0
usage_case "add 65536" "the guest port must be a port number from 1 to 65535" add 65536
usage_case "add two ports" "vm forward add takes one guest port" add 8080 8081
usage_case "--host-port 70000" "--host-port must be a port number from 0 to 65535" add --host-port 70000 8080
usage_case "--host-port with no value" "--host-port must be a port number" add 8080 --host-port
usage_case "--address" "a forward always listens on 127.0.0.1" add --address 0.0.0.0 8080
usage_case "an unknown option" "unknown option for vm forward add: --udp" add --udp 8080
usage_case "rm needs ports or --all" "usage: qnx-mac vm forward rm" rm
usage_case "rm ports and --all" "usage: qnx-mac vm forward rm" rm --all 8080
usage_case "list takes no ports" "unknown option for vm forward list: 8080" list 8080
"$qnx_mac" vm forward bogus >/dev/null 2>"$err"
check "an unknown vm forward command: exit 2 and the usage" "2 1" "$? $(grep -c 'qnx-mac vm forward add' "$err")"
check "the usage errors saved nothing" 2 "$(wc -l < "$vm_p/forwards" | tr -d ' ')"

# A port on the Mac that something else listens on: exit 1, who holds it, and nothing saved.
perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", LocalPort => shift, ReuseAddr => 1) or die $!;
  open(my $f, ">", shift) or die; close $f; sleep 600' "$taken" "$tmp/taken-ready" &
holder=$!
for _ in $(seq 1 50); do [[ -e "$tmp/taken-ready" ]] && break; sleep 0.1; done
"$qnx_mac" vm forward add --json --host-port "$taken" 8080 >"$result" 2>"$err"
check "add to a taken port, VM stopped: exit 1, the holder" "1 false $holder perl" \
  "$? $(json "$result" ok) $(json "$result" holder.pid) $(json "$result" holder.command)"
check "add to a taken port: says who and what to do" \
  "can't forward 127.0.0.1:$taken to port 8080 on QNX: port $taken on the Mac is in use by perl (process $holder, listening on 127.0.0.1:$taken); choose another port with --host-port" \
  "$(json "$result" error)"
check "add to a taken port: nothing saved" 0 "$(grep -c "host_port=$taken " "$vm_p/forwards")"
"$qnx_mac" vm forward add --host-port "$p1" 9090 >/dev/null 2>"$err"
check "add to a port already forwarded: exit 1" "1 qnx-mac: port $p1 on the Mac is already forwarded, to port $p1 on QNX; choose another with --host-port, or remove that one: qnx-mac vm forward rm $p1" \
  "$? $(cat "$err")"

# ------------------------------------------------------------------------------ vm start applies

serve "$p1"
serve 80
"$qnx_mac" vm start --json >"$result" 2>"$err"
check "vm start: ok, with the forwards active" "0 true 2 active active" \
  "$? $(json "$result" ok) $(json "$result" forwards) $(json "$result" forwards.0.state) $(json "$result" forwards.1.state)"
check "vm start: QEMU has a QMP socket, relative to the VM's directory" 1 \
  "$(grep -c -x 'unix:control/qmp.sock,server=on,wait=off' "$FAKE_DIR/qemu-args")"
check "vm start: the -qmp option" 1 "$(grep -c -x -- -qmp "$FAKE_DIR/qemu-args")"
check "vm start: no human monitor" none "$(grep -A1 -x -- -monitor "$FAKE_DIR/qemu-args" | tail -1)"
check "the control directory is mode 700" 700 "$(stat -f %Lp "$vm_p/control")"
check "the QMP socket's absolute path is over 104 bytes" yes \
  "$([[ -S "$vm_p/control/qmp.sock" && ${#vm_p} -gt 90 ]] && echo yes || echo no)"
check "vm start: the chosen port is asked for again" 1 \
  "$(grep -c -x "human-monitor-command hostfwd_add net0 tcp:127.0.0.1:$low-:80" "$FAKE_DIR/qmp-log")"
check "curl through a forward reaches the program" "hello from QNX 1" "$(get "$p1")"
check "curl through the forward of port 80" "hello from QNX 2" "$(get "$low")"

"$qnx_mac" vm status --json >"$result" 2>"$err"
check "vm status: the forwards" "0 2 $p1 active" "$? $(json "$result" forwards) $(json "$result" forwards.0.host_port) $(json "$result" forwards.0.state)"
check "vm status: a line for the forwards" "forwards: 2 (2 active) (qnx-mac vm forward list)" \
  "$("$qnx_mac" vm status 2>&1 | grep '^forwards:')"
"$qnx_mac" vm start --json >"$result" 2>"$err"
check "vm start, already running: the forwards" "true 2" "$(json "$result" already_running) $(json "$result" forwards)"

# ---------------------------------------------------------------------------- with the VM running

# What QNX listens on decides the warnings.
serve "$p2"
listening "*.$p2"
"$qnx_mac" vm forward add --json "$p2" >"$result" 2>"$err"
check "add, VM running, listener on 0.0.0.0: active, no warning" "0 active 0.0.0.0 0 false" \
  "$? $(json "$result" forward.state) $(json "$result" guest_listener) $(json "$result" warnings) $(json "$result" already)"
check "add, VM running: QEMU got the rule" 1 "$(grep -c -x "human-monitor-command hostfwd_add net0 tcp:127.0.0.1:$p2-:$p2" "$FAKE_DIR/qmp-log")"
check "add, VM running: saved" 1 "$(grep -c "host_port=$p2 guest_port=$p2 " "$vm_p/forwards")"
check "add, VM running: curl works at once" "hello from QNX 3" "$(get "$p2")"
check "add, VM running: the result on standard output" \
  "qnx-mac: already forwarding 127.0.0.1:$p2 on the Mac to port $p2 on QNX: http://127.0.0.1:$p2/" \
  "$("$qnx_mac" vm forward add "$p2" 2>/dev/null)"

listening "127.0.0.1.$p3"
"$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
check "add, listener on 127.0.0.1 only: active, with a warning" \
  "0 active 127.0.0.1 the program on QNX listens on port $p3 at 127.0.0.1 only, which a forward can't reach: bind it to 0.0.0.0 (INADDR_ANY) instead" \
  "$? $(json "$result" forward.state) $(json "$result" guest_listener) $(json "$result" warnings.0)"
"$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1
"$qnx_mac" vm forward add "$p3" >/dev/null 2>"$err"
check "the 127.0.0.1 warning, without --json, on standard error" \
  "qnx-mac: the program on QNX listens on port $p3 at 127.0.0.1 only, which a forward can't reach: bind it to 0.0.0.0 (INADDR_ANY) instead" \
  "$(cat "$err")"
"$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1

listening "10.0.2.15.$p3"
"$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
check "add, listener on the VM's own address: as good as 0.0.0.0" "0.0.0.0 0" "$(json "$result" guest_listener) $(json "$result" warnings)"
"$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1

listening
"$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
check "add, nothing listening yet: active, with a warning" \
  "0 active null nothing listens on port $p3 on QNX yet; the forward is ready for when something does" \
  "$? $(json "$result" forward.state) $(json "$result" guest_listener) $(json "$result" warnings.0)"
check "nothing listening on QNX: curl is reset" "curl 56" "$(get "$p3")"
"$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1

rm -f "$FAKE_DIR/netstat"
"$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
check "add, QNX can't be asked: active, with a warning" "0 active null couldn't ask QNX what listens on port $p3 (netstat on QNX failed)" \
  "$? $(json "$result" forward.state) $(json "$result" guest_listener) $(json "$result" warnings.0)"
"$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1
listening "*.$p2"

"$qnx_mac" vm forward add --json --host-port "$taken" 8080 >"$result" 2>"$err"
check "add to a taken port, VM running: exit 1, the holder, nothing in QEMU" "1 $holder 0" \
  "$? $(json "$result" holder.pid) $(grep -c "hostfwd_add net0 tcp:127.0.0.1:$taken-" "$FAKE_DIR/qmp-log")"

# A rule QEMU has that the list doesn't, as a vm forward add killed at the wrong moment leaves.
qmp() {  # Sends monitor commands to the fake QEMU through its QMP socket.
  (cd "$vm_p" && perl -MIO::Socket::UNIX -e 'my $s = IO::Socket::UNIX->new(Peer => "control/qmp.sock") or die "$!";
    <$s>; print $s qq({"execute":"qmp_capabilities"}\n); <$s>;
    for my $c (@ARGV) { print $s qq({"execute":"human-monitor-command","arguments":{"command-line":"$c"}}\n);
      while (my $r = <$s>) { last if $r =~ /"return"|"error"/ } }' "$@")
}
qmp "hostfwd_add net0 tcp:127.0.0.1:$spare-:7000"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "list: a rule QEMU has but the list doesn't is extra" "0 running 3 1 $spare 7000" \
  "$? $(json "$result" vm) $(json "$result" forwards) $(json "$result" extra) $(json "$result" extra.0.host_port) $(json "$result" extra.0.guest_port)"
check "list: the extra rule, in the text" 1 "$("$qnx_mac" vm forward list 2>&1 | grep -c "127.0.0.1:$spare .*-> QNX port 7000")"
"$qnx_mac" vm forward add --host-port "$spare" 7001 >/dev/null 2>"$err"
check "add over an extra rule to another port: refused" \
  "1 qnx-mac: QEMU already forwards port $spare on the Mac, to port 7000 on QNX, but qnx-mac doesn't have it saved; remove it first: qnx-mac vm forward rm $spare" \
  "$? $(cat "$err")"
"$qnx_mac" vm forward rm --json "$spare" >"$result" 2>"$err"
check "rm of an extra rule removes it from QEMU" "0 1 $spare 0" \
  "$? $(json "$result" removed) $(json "$result" removed.0.host_port) $("$qnx_mac" vm forward list --json | perl -MJSON::PP -e 'local $/; print scalar @{decode_json(<STDIN>)->{extra}}')"
check "after rm, the port on the Mac is closed" "curl 7" "$(get "$spare")"

# A rule the list has but QEMU lost: failed, with what to do.
qmp "hostfwd_remove net0 tcp:127.0.0.1:$p2"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "list: a saved forward QEMU lacks is failed" "failed QEMU doesn't have this forward (an add or a vm start was interrupted); add it again" \
  "$(json "$result" forwards.2.state) $(json "$result" forwards.2.error)"
"$qnx_mac" vm forward add --json "$p2" >"$result" 2>"$err"
check "add again puts it back" "0 active true" "$? $(json "$result" forward.state) $(json "$result" already)"
check "and curl works again" "hello from QNX 4" "$(get "$p2")"

# ------------------------------------------------------------------- vm stop, vm start, a crash

"$qnx_mac" vm stop --json >"$result" 2>"$err"
check "vm stop: ok" true "$(json "$result" ok)"
check "vm stop: the forwards are kept, waiting" "stopped waiting waiting waiting" \
  "$("$qnx_mac" vm forward list --json >"$result"; json "$result" vm) $(json "$result" forwards.0.state) $(json "$result" forwards.1.state) $(json "$result" forwards.2.state)"
check "vm stop: the ports on the Mac are closed" "curl 7" "$(get "$p1")"
check "vm stop: the control directory is removed" gone "$([[ -e "$vm_p/control" ]] && echo there || echo gone)"
check "vm status, stopped: the forwards wait" "forwards: 3 (3 waiting) (qnx-mac vm forward list)" \
  "$("$qnx_mac" vm status 2>&1 | grep '^forwards:')"

# One forward's port taken while the VM was down: that one fails, the others apply, vm start succeeds.
kill "$holder"
wait "$holder" 2>/dev/null
perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", LocalPort => shift, ReuseAddr => 1) or die $!;
  open(my $f, ">", shift) or die; close $f; sleep 600' "$p2" "$tmp/p2-ready" &
holder=$!
for _ in $(seq 1 50); do [[ -e "$tmp/p2-ready" ]] && break; sleep 0.1; done
"$qnx_mac" vm start --json >"$result" 2>"$err"
check "vm start with a forward's port taken: still succeeds" "0 true" "$? $(json "$result" ok)"
check "vm start: that forward failed, the others are active" "active active failed" \
  "$(json "$result" forwards.0.state) $(json "$result" forwards.1.state) $(json "$result" forwards.2.state)"
check "vm start: the failure's reason" "port $p2 on the Mac is in use by perl (process $holder, listening on 127.0.0.1:$p2)" \
  "$(json "$result" forwards.2.error)"
check "vm start: says so on standard error" \
  "qnx-mac: couldn't forward 127.0.0.1:$p2 to port $p2 on QNX: port $p2 on the Mac is in use by perl (process $holder, listening on 127.0.0.1:$p2)" \
  "$(cat "$err")"
check "list after that vm start: failed, with the reason" "failed port $p2 on the Mac is in use by perl (process $holder, listening on 127.0.0.1:$p2)" \
  "$("$qnx_mac" vm forward list --json >"$result"; json "$result" forwards.2.state) $(json "$result" forwards.2.error)"
check "vm status: counts the failed one" "forwards: 3 (2 active, 1 failed) (qnx-mac vm forward list)" \
  "$("$qnx_mac" vm status 2>&1 | grep '^forwards:')"
kill "$holder"
wait "$holder" 2>/dev/null
"$qnx_mac" vm forward add --json "$p2" >"$result" 2>"$err"
check "once the port is free, add applies it" "0 active" "$? $(json "$result" forward.state)"
"$qnx_mac" vm forward list --json >"$result"
check "and list no longer has the old reason" "active null" "$(json "$result" forwards.2.state) $(json "$result" forwards.2.error)"

# QEMU killed outright: its ports close at once, and list says waiting.
kill -9 "$(cat "$FAKE_DIR/qemu-pid")"
sleep 0.3
check "QEMU killed: the port on the Mac is closed" "curl 7" "$(get "$p1")"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "QEMU killed: list says waiting" "0 stopped waiting" "$? $(json "$result" vm) $(json "$result" forwards.0.state)"
"$qnx_mac" vm start --json >"$result" 2>"$err"
check "vm start after a crash applies the list again" "0 active active active" \
  "$? $(json "$result" forwards.0.state) $(json "$result" forwards.1.state) $(json "$result" forwards.2.state)"
check "and curl works again" yes "$([[ "$(get "$p1")" == "hello from QNX "* ]] && echo yes || echo no)"

# A VM started by an older qnx-mac has no QMP socket: add saves the forward and says to restart.
mv "$vm_p/control/qmp.sock" "$tmp/qmp.sock"
"$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
check "add, VM without a QMP socket: saved, waiting, exit 0" "0 waiting" "$? $(json "$result" forward.state)"
check "add, VM without a QMP socket: says to restart the VM" \
  "this VM was started by an older qnx-mac, which gave QEMU no control socket; restart it to apply forwards: qnx-mac vm stop && qnx-mac vm start" \
  "$(json "$result" warnings.0)"
check "vm status, VM without a QMP socket: still answers" "0 waiting" \
  "$("$qnx_mac" vm status --json >"$result"; echo $?) $(json "$result" forwards.3.state)"
mv "$tmp/qmp.sock" "$vm_p/control/qmp.sock"

# Another program connected to the QMP socket: QEMU serves one client, so qnx-mac says so in time.
(cd "$vm_p/control" && exec perl -MIO::Socket::UNIX -e 'my $s = IO::Socket::UNIX->new(Peer => "qmp.sock") or die; open(my $f, ">", shift); close $f; sleep 30' "$tmp/qmp-held") &
squatter=$!
for _ in $(seq 1 50); do [[ -e "$tmp/qmp-held" ]] && break; sleep 0.1; done
start=$SECONDS
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "another QMP client: list fails in a few seconds, saying why" \
  "1 couldn't reach the VM's QEMU: QEMU's control socket didn't answer within 5 seconds (is another program connected to it?) yes" \
  "$? $(json "$result" error) $([[ $((SECONDS - start)) -le 10 ]] && echo yes || echo no)"
kill "$squatter"
wait "$squatter" 2>/dev/null

# ------------------------------------------------------------------------------------- rm

"$qnx_mac" vm forward rm --json 9 >"$result" 2>"$err"
check "rm of a port that isn't forwarded: exit 1" "1 port 9 on the Mac isn't forwarded (qnx-mac vm forward list shows the forwards)" \
  "$? $(json "$result" error)"
check "rm of an unknown port with a known one removes neither" 4 "$("$qnx_mac" vm forward rm "$p1" 9 >/dev/null 2>&1; wc -l < "$vm_p/forwards" | tr -d ' ')"
"$qnx_mac" vm forward rm --json "$p1" >"$result" 2>"$err"
check "rm: the removed forward" "0 1 $p1 removed" "$? $(json "$result" removed) $(json "$result" removed.0.host_port) $(json "$result" removed.0.state)"
check "rm: QEMU removed the rule" 1 "$(grep -c -x "human-monitor-command hostfwd_remove net0 tcp:127.0.0.1:$p1" "$FAKE_DIR/qmp-log")"
check "rm: the port on the Mac is closed" "curl 7" "$(get "$p1")"
check "rm: says what it removed" "qnx-mac: removed the forward from 127.0.0.1:$low on the Mac to port 80 on QNX" "$("$qnx_mac" vm forward rm "$low" 2>&1)"
"$qnx_mac" vm forward rm --all --json >"$result" 2>"$err"
check "rm --all: the rest" "0 2" "$? $(json "$result" removed)"
check "rm --all: an empty list" "" "$(cat "$vm_p/forwards")"
check "rm --all with none: ok" "qnx-mac: there were no forwards" "$("$qnx_mac" vm forward rm --all 2>&1)"

# A VM stopped by vm stop: a forward removed while it was down isn't applied at the next start.
"$qnx_mac" vm forward add "$p1" >/dev/null 2>&1
"$qnx_mac" vm stop >/dev/null 2>&1
"$qnx_mac" vm forward rm "$p1" >/dev/null 2>&1
: > "$FAKE_DIR/qmp-log"
"$qnx_mac" vm start --json >"$result" 2>"$err"
check "a forward removed while the VM was down isn't applied" "0 0 0" "$? $(json "$result" forwards) $(grep -c hostfwd_add "$FAKE_DIR/qmp-log")"
"$qnx_mac" vm stop >/dev/null 2>&1

if [[ $failures -gt 0 ]]; then
  echo "forward-host: $failures FAILED"
  exit 1
fi
echo "forward-host: PASS"
