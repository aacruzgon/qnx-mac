#!/bin/bash
# Checks qnx-mac vm forward on the Mac alone, without QNX. The fake ssh hands the forwards' connection
# master and its -O requests to tests/fake-ssh-master, which really listens for each forward and
# relays to a local server that stands in for the QNX program, so that curl through a forward works;
# for anything else it answers as the VM would, netstat with $FAKE_DIR/netstat. The fake QEMU
# (tests/fake-serial-qemu) and docker stand in for the VM and the image build, and a netstat wrapper
# adds listeners of "other users" that only netstat shows. Covers add, list and rm with the VM
# running and stopped, the saved list, vm start, vm stop and vm status, the master's options and
# control socket, a master that dies or hangs, and the errors. Needs nothing but macOS and curl.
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
# Background shells of the test's own (the vm status pollers, an add interrupted with SIGINT), which
# pkill -f "$tmp/" wouldn't match.
background=""
# Ends what the test started and waits for it to be gone before removing $tmp: a fake master or
# QEMU still running writes into it, and rm -rf would then leave it behind.
cleanup() {
  local _
  touch "$tmp/stop-polling" 2>/dev/null
  # shellcheck disable=SC2086  # process ids
  [[ -z "$background" ]] || kill $background 2>/dev/null
  pkill -f "$tmp/" 2>/dev/null
  for _ in $(seq 1 50); do
    pgrep -f "$tmp/" >/dev/null || break
    sleep 0.1
  done
  pkill -KILL -f "$tmp/" 2>/dev/null
  wait 2>/dev/null
  rm -rf "$tmp" 2>/dev/null || { sleep 0.5; rm -rf "$tmp"; }
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 129' HUP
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
# "valid" if a file holds exactly one JSON object, on one line.
valid_json() {
  perl -MJSON::PP -e 'local $/; my $t = <STDIN>; $t =~ /\A[^\n]*\n\z/ or exit; ref JSON::PP->new->utf8->decode($t) eq "HASH" and print "valid"' < "$1" 2>/dev/null
}
# The state of the forward from a port on the Mac, in a result with a forwards array.
state_of() {  # Usage: state_of <file> <host port>
  perl -MJSON::PP -e 'local $/; open(my $f, "<", shift) or die; my ($e) = grep { $_->{host_port} == $ARGV[0] } @{decode_json(<$f>)->{forwards}};
    print $e ? $e->{state} : "absent"' "$1" "$2"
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
# Who listens on 127.0.0.1:<port> on the Mac, any user: the command names, or "nobody".
listener_of() {
  local who
  who="$(/usr/sbin/netstat -anv -p tcp | awk -v p="$1" '$6 == "LISTEN" && ($4 == "127.0.0.1." p || $4 == "*." p) { print $11 }' | sed 's/:.*//' | sort -u | tr '\n' ' ')"
  echo "${who:-nobody}"
}
# Every listener on <port> on the Mac, any address and user, as <address>:<pid> words.
listening_on() {
  /usr/sbin/netstat -anv -p tcp | awk -v p="$1" '$6 == "LISTEN" { n = split($4, a, "."); if (a[n] == p) { sub("\\." p "$", "", $4); sub(".*:", "", $11); printf "%s%s:%s", sep, $4, $11; sep = " " } }'
}
# Waits up to five seconds for a file to appear.
wait_for() {
  local _
  for _ in $(seq 1 50); do [[ -e "$1" ]] && return 0; sleep 0.1; done
  return 1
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
# The VM's SSH: the forwards' master and its requests go to fake-ssh-master; netstat prints what the
# test wrote; a shutdown stops the fake QEMU.
cat > "$tmp/bin/ssh" <<'EOF'
#!/bin/bash
case " $* " in
  *" -O "* | *" ControlMaster=yes "*) exec perl "$FAKE_SSH_MASTER" "$@" ;;
esac
case "$*" in
  *"shutdown -S reboot"*) kill "$(cat "$FAKE_DIR/qemu-pid")" 2>/dev/null; exit 255 ;;
  *"ls -d /tmp/qnx-mac-"*) echo 0 ;;
  *netstat*)
    # A QNX that is slow to answer, so that add can be interrupted while it asks.
    [[ ! -e "$FAKE_DIR/guest-netstat-slow" ]] || { touch "$FAKE_DIR/guest-netstat-asked"; sleep 10; }
    [[ -e "$FAKE_DIR/netstat" ]] || exit 1; cat "$FAKE_DIR/netstat" ;;
esac
exit 0
EOF
# The Mac's netstat, with the listeners of other users in $FAKE_DIR/mac-netstat-extra added: lsof
# wouldn't show those, and a bind with SO_REUSEADDR beside a listener on any address succeeds.
cat > "$tmp/bin/netstat" <<'EOF'
#!/bin/bash
[[ ! -e "$FAKE_DIR/mac-netstat-fail" ]] || { echo "netstat: sysctl: Cannot allocate memory" >&2; exit 1; }
# As macOS shows a process descended from an ad-hoc-signed program (a locally built MCP server, for
# one): headers and no sockets, or nothing at all, with exit status 0.
[[ ! -e "$FAKE_DIR/mac-netstat-blind" ]] || { /usr/sbin/netstat "$@" | head -2; exit 0; }
[[ ! -e "$FAKE_DIR/mac-netstat-empty" ]] || exit 0
/usr/sbin/netstat "$@" || exit
[[ ! -e "$FAKE_DIR/mac-netstat-extra" ]] || cat "$FAKE_DIR/mac-netstat-extra"
EOF
# The Mac's lsof, which can be made to fail.
cat > "$tmp/bin/lsof" <<'EOF'
#!/bin/bash
[[ ! -e "$FAKE_DIR/mac-lsof-fail" ]] || { echo "lsof: can't read the kernel's process table" >&2; exit 2; }
exec /usr/sbin/lsof "$@"
EOF
ln -s "$root/tests/fake-serial-qemu" "$tmp/bin/qemu-system-aarch64"
chmod +x "$tmp/bin/docker" "$tmp/bin/ssh" "$tmp/bin/netstat" "$tmp/bin/lsof"
export PATH="$tmp/bin:$PATH" QNX_MAC_HOME="$home" FAKE_DIR="$tmp/fake" FAKE_TEST_PID=$$
export FAKE_SSH_MASTER="$root/tests/fake-ssh-master"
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
wait_for "$tmp/guest-port"
guest_server="$(cat "$tmp/guest-port")"
serve() { echo "$guest_server" > "$FAKE_DIR/guest/tcp/$1"; }
# Listens on 127.0.0.1:<port> until killed, and prints its process id once it does.
hold() {
  rm -f "$tmp/held"
  perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", LocalPort => shift, ReuseAddr => 1) or die $!;
    open(my $f, ">", shift) or die; close $f; sleep 600' "$1" "$tmp/held" </dev/null >/dev/null 2>&1 &
  local pid=$!
  wait_for "$tmp/held"
  echo "$pid"
}
master_pid() { sed -n 's/^pid=//p' "$vm_p/control/fwd.master" 2>/dev/null; }
# The fake master's last arguments, one per line.
master_args() { awk 'BEGIN { RS = ""; FS = "\n" } { last = $0 } END { print last }' "$FAKE_DIR/ssh-master-args"; }
# Runs a command with a time limit, printing nothing but its own output. Usage: within <seconds> <command...>
within() {
  perl -e 'my $s = shift; my $pid = fork; if (!$pid) { exec @ARGV } local $SIG{ALRM} = sub { kill "KILL", $pid; exit 124 };
    alarm $s; waitpid $pid, 0; exit($? >> 8)' "$@"
}

p1="$(free_port)" p2="$(free_port)" p3="$(free_port)" taken="$(free_port)" spare="$(free_port)" wild="$(free_port)"
refused="$(free_port)" zero_guest=7070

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
check "add with the VM stopped: no ssh master" absent "$([[ -e "$FAKE_DIR/ssh-master-args" ]] && echo started || echo absent)"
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
# --host-port 0 asks for any port, as qnx_vm_forward_add does: twice is still one forward.
"$qnx_mac" vm forward add --json --host-port 0 "$zero_guest" >"$result" 2>"$err"
zero="$(json "$result" forward.host_port)"
"$qnx_mac" vm forward add --json --host-port 0 "$zero_guest" >"$result" 2>"$err"
check "add --host-port 0 twice: the same forward, already there" "0 $zero true 1" \
  "$? $(json "$result" forward.host_port) $(json "$result" already) $(grep -c "guest_port=$zero_guest " "$vm_p/forwards")"
"$qnx_mac" vm forward rm "$zero" >/dev/null 2>&1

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
usage_case "--address" "a forward always listens on 127.0.0.1, so that only programs on this Mac can reach it" add --address 0.0.0.0 8080
usage_case "an unknown option" "unknown option for vm forward add: --udp" add --udp 8080
usage_case "rm needs ports or --all" "usage: qnx-mac vm forward rm" rm
usage_case "rm ports and --all" "usage: qnx-mac vm forward rm" rm --all 8080
usage_case "list takes no ports" "unknown option for vm forward list: 8080" list 8080
"$qnx_mac" vm forward bogus >/dev/null 2>"$err"
check "an unknown vm forward command: exit 2 and the usage" "2 1" "$? $(grep -c 'qnx-mac vm forward add' "$err")"
check "the usage errors saved nothing" 2 "$(wc -l < "$vm_p/forwards" | tr -d ' ')"

# A port on the Mac that something else listens on: exit 1, who holds it, and nothing saved.
holder="$(hold "$taken")"
"$qnx_mac" vm forward add --json --host-port "$taken" 8080 >"$result" 2>"$err"
check "add to a taken port, VM stopped: exit 1, the holder" "1 false $holder perl" \
  "$? $(json "$result" ok) $(json "$result" holder.pid) $(json "$result" holder.command)"
check "add to a taken port: says who and what to do" \
  "can't forward 127.0.0.1:$taken to port 8080 on QNX: port $taken on the Mac is in use by perl (process $holder, listening on 127.0.0.1:$taken); choose another port with --host-port" \
  "$(json "$result" error)"
check "add to a taken port: nothing saved" 0 "$(grep -c "host_port=$taken " "$vm_p/forwards")"
# Another user's listener on any address, which only netstat shows: a 127.0.0.1 bind would succeed
# beside it and take its connections from 127.0.0.1.
printf 'tcp46      0      0  *.%-20s *.*                    LISTEN                 0            0  131072  131072          sshd:1    00100 00000006 0000000000000001 00000000 00000800      1      0 000000\n' \
  "$wild" > "$FAKE_DIR/mac-netstat-extra"
"$qnx_mac" vm forward add --json --host-port "$wild" 8080 >"$result" 2>"$err"
check "add to a port another user listens on at *: refused, with the holder" \
  "1 1 sshd can't forward 127.0.0.1:$wild to port 8080 on QNX: port $wild on the Mac is in use by sshd (process 1, listening on *:$wild); choose another port with --host-port" \
  "$? $(json "$result" holder.pid) $(json "$result" holder.command) $(json "$result" error)"
rm -f "$FAKE_DIR/mac-netstat-extra"
"$qnx_mac" vm forward add --host-port "$p1" 9090 >/dev/null 2>"$err"
check "add to a port already forwarded: exit 1" "1 qnx-mac: port $p1 on the Mac is already forwarded, to port $p1 on QNX; choose another with --host-port, or remove that one: qnx-mac vm forward rm $p1" \
  "$? $(cat "$err")"

# A saved list with a line qnx-mac never writes, such as one on another address: never applied.
echo "proto=tcp address=0.0.0.0 host_port=$spare guest_port=$spare created=1" >> "$vm_p/forwards"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "list: a line on another address is ignored, with a warning" \
  "0 2 ignored line 3 of $vm_p/forwards, which isn't a forward qnx-mac makes (a forward always listens on 127.0.0.1): proto=tcp address=0.0.0.0 host_port=$spare guest_port=$spare created=1" \
  "$? $(json "$result" forwards) $(json "$result" warnings.0)"

# ------------------------------------------------------------------------------ vm start applies

serve "$p1"
serve 80
"$qnx_mac" vm start --json >"$result" 2>"$err"
check "vm start: ok, with the forwards active" "0 true 2 active active" \
  "$? $(json "$result" ok) $(json "$result" forwards) $(json "$result" forwards.0.state) $(json "$result" forwards.1.state)"
check "vm start: the 0.0.0.0 line is still not applied" "absent nobody 0" \
  "$(state_of "$result" "$spare") $(listener_of "$spare") $(grep -c ":$spare:" "$FAKE_DIR/ssh-control-log")"
check "vm start: QEMU has no QMP socket" 0 "$(grep -c -x -- -qmp "$FAKE_DIR/qemu-args")"
check "vm start: no human monitor" none "$(grep -A1 -x -- -monitor "$FAKE_DIR/qemu-args" | tail -1)"
check "vm start: one ssh master" 1 "$(grep -c -x -- -N "$FAKE_DIR/ssh-master-args")"
args="$(master_args)"
for option in ControlMaster=yes ControlPersist=no ExitOnForwardFailure=yes GatewayPorts=no BatchMode=yes \
  ServerAliveInterval=10 ServerAliveCountMax=3 IdentityAgent=none PasswordAuthentication=no; do
  check "the master: -o $option" 1 "$(grep -c -x -- "$option" <<<"$args")"
done
check "the master: -F /dev/null, so that the user's ssh config is left out" /dev/null "$(grep -x -A1 -- -F <<<"$args" | tail -1)"
check "the master: its control socket, relative to the VM's directory" control/fwd.sock "$(grep -x -A1 -- -S <<<"$args" | tail -1)"
check "the master: the VM's own key" "$vm_p/id_ed25519" "$(grep -x -A1 -- -i <<<"$args" | tail -1)"
check "the control directory is mode 700" 700 "$(stat -f %Lp "$vm_p/control")"
check "the control socket's absolute path is over 104 bytes" yes \
  "$([[ -S "$vm_p/control/fwd.sock" && ${#vm_p} -gt 90 ]] && echo yes || echo no)"
check "every forward asked of ssh binds 127.0.0.1 on the Mac and connects to 127.0.0.1 on QNX" "2 0" \
  "$(grep -c '^forward' "$FAKE_DIR/ssh-control-log") $(grep '^forward' "$FAKE_DIR/ssh-control-log" | grep -vcE '^forward 127\.0\.0\.1:[0-9]+:127\.0\.0\.1:[0-9]+$')"
check "vm start: the chosen port is asked for again" 1 "$(grep -c -x "forward 127.0.0.1:$low:127.0.0.1:80" "$FAKE_DIR/ssh-control-log")"
check "the forwards listen on 127.0.0.1 only, held by the master" "127.0.0.1:$(master_pid) 127.0.0.1:$(master_pid)" \
  "$(listening_on "$p1") $(listening_on "$low")"
check "curl through a forward reaches the program" "hello from QNX 1" "$(get "$p1")"
check "curl through the forward of port 80" "hello from QNX 2" "$(get "$low")"

"$qnx_mac" vm status --json >"$result" 2>"$err"
check "vm status: the forwards" "0 2 $p1 active" "$? $(json "$result" forwards) $(json "$result" forwards.0.host_port) $(json "$result" forwards.0.state)"
check "vm status: a line for the forwards" "forwards: 2 (2 active) (qnx-mac vm forward list)" \
  "$("$qnx_mac" vm status 2>&1 | grep '^forwards:')"
"$qnx_mac" vm start --json >"$result" 2>"$err"
check "vm start, already running: the forwards" "true 2" "$(json "$result" already_running) $(json "$result" forwards)"
check "vm start, already running: the same master" 1 "$(grep -c -x -- -N "$FAKE_DIR/ssh-master-args")"
sed -i '' '/address=0.0.0.0/d' "$vm_p/forwards"

# ---------------------------------------------------------------------------- with the VM running

# What QNX listens on decides the warnings: a forward reaches 0.0.0.0 and 127.0.0.1, not 10.0.2.15.
serve "$p2"
listening "*.$p2"
"$qnx_mac" vm forward add --json "$p2" >"$result" 2>"$err"
check "add, VM running, listener on 0.0.0.0: active, no warning" "0 valid active 0.0.0.0 0 false" \
  "$? $(valid_json "$result") $(json "$result" forward.state) $(json "$result" guest_listener) $(json "$result" warnings) $(json "$result" already)"
check "add, VM running: ssh was asked for it" 1 "$(grep -c -x "forward 127.0.0.1:$p2:127.0.0.1:$p2" "$FAKE_DIR/ssh-control-log")"
check "add, VM running: saved" 1 "$(grep -c "host_port=$p2 guest_port=$p2 " "$vm_p/forwards")"
check "add, VM running: curl works at once" "hello from QNX 3" "$(get "$p2")"
check "add, VM running: the result on standard output" \
  "qnx-mac: already forwarding 127.0.0.1:$p2 on the Mac to port $p2 on QNX: http://127.0.0.1:$p2/" \
  "$("$qnx_mac" vm forward add "$p2" 2>/dev/null)"

listening "127.0.0.1.$p3"
"$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
check "add, listener on 127.0.0.1 only: active, no warning" "0 active 127.0.0.1 0" \
  "$? $(json "$result" forward.state) $(json "$result" guest_listener) $(json "$result" warnings)"
"$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1

listening "10.0.2.15.$p3"
"$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
check "add, listener on the VM's own address only: a warning" \
  "0 active 10.0.2.15 the program on QNX listens on port $p3 at 10.0.2.15 only, which a forward can't reach: a forward connects to 127.0.0.1 on QNX, so bind the program to 0.0.0.0 (INADDR_ANY) or 127.0.0.1" \
  "$? $(json "$result" forward.state) $(json "$result" guest_listener) $(json "$result" warnings.0)"
"$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1
"$qnx_mac" vm forward add "$p3" >/dev/null 2>"$err"
check "the 10.0.2.15 warning, without --json, on standard error" \
  "qnx-mac: the program on QNX listens on port $p3 at 10.0.2.15 only, which a forward can't reach: a forward connects to 127.0.0.1 on QNX, so bind the program to 0.0.0.0 (INADDR_ANY) or 127.0.0.1" \
  "$(cat "$err")"
"$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1

listening
"$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
check "add, nothing listening yet: active, with a warning" \
  "0 active null nothing listens on port $p3 on QNX yet; the forward is ready for when something does" \
  "$? $(json "$result" forward.state) $(json "$result" guest_listener) $(json "$result" warnings.0)"
check "nothing listening on QNX: the connection is closed at once" "curl 56" "$(get "$p3")"
"$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1

rm -f "$FAKE_DIR/netstat"
"$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
check "add, QNX can't be asked: active, with a warning" "0 active null couldn't ask QNX what listens on port $p3 (netstat on QNX failed)" \
  "$? $(json "$result" forward.state) $(json "$result" guest_listener) $(json "$result" warnings.0)"
"$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1
listening "*.$p2"

"$qnx_mac" vm forward add --json --host-port "$taken" 8080 >"$result" 2>"$err"
check "add to a taken port, VM running: exit 1, the holder, nothing asked of ssh" "1 $holder 0" \
  "$? $(json "$result" holder.pid) $(grep -c ":$taken:" "$FAKE_DIR/ssh-control-log")"

# ssh refusing the forward: its words in the error, exit 1, and the forward not kept.
echo "$refused" > "$FAKE_DIR/forward-refuse"
"$qnx_mac" vm forward add --json "$refused" >"$result" 2>"$err"
check "add that ssh refuses: exit 1 with ssh's reason" \
  "1 valid couldn't forward 127.0.0.1:$refused to port $refused on QNX: ssh: Port forwarding failed" \
  "$? $(valid_json "$result") $(json "$result" error)"
check "add that ssh refuses: not saved" 0 "$(grep -c "host_port=$refused " "$vm_p/forwards")"
rm -f "$FAKE_DIR/forward-refuse"

# Two adds at once, both of new forwards: the list lock keeps both.
for port in $(free_port) $(free_port) $(free_port) $(free_port) $(free_port) $(free_port); do
  "$qnx_mac" vm forward add --json "$port" >"$tmp/race.$port" 2>&1 &
done
wait
check "six adds at once: all six saved" 9 "$(grep -c . "$vm_p/forwards")"
check "six adds at once: all six active" "6" "$(cat "$tmp"/race.* | grep -c '"state":"active"')"
for f in "$tmp"/race.*; do "$qnx_mac" vm forward rm "${f##*.}" >/dev/null 2>&1; done
rm -f "$tmp"/race.*

# A forward saved but never applied, as an add killed before it asked ssh leaves: list applies it.
serve "$spare"
echo "proto=tcp address=127.0.0.1 host_port=$spare guest_port=$spare created=1" >> "$vm_p/forwards"
"$qnx_mac" vm status --json >"$result" 2>"$err"
check "vm status: a saved forward not applied is failed, saying what to do" \
  "failed nothing listens on 127.0.0.1:$spare on the Mac (an add or a vm start was interrupted); qnx-mac vm forward list applies it again" \
  "$(state_of "$result" "$spare") $(json "$result" forwards.3.error)"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "list applies a saved forward that wasn't" "0 active" "$? $(state_of "$result" "$spare")"
check "and curl reaches it" yes "$([[ "$(get "$spare")" == "hello from QNX "* ]] && echo yes || echo no)"

# A forward the master has that isn't saved, as an rm killed after it changed the list leaves:
# list closes it.
sed -i '' "/host_port=$spare /d" "$vm_p/forwards"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "list closes a forward that isn't saved" "0 0 absent curl 7" \
  "$? $(json "$result" extra) $(state_of "$result" "$spare") $(get "$spare")"

# rm checks that the port really closed: an ssh that says ok but keeps it open fails the rm.
"$qnx_mac" vm forward add "$spare" >/dev/null 2>&1
touch "$FAKE_DIR/cancel-ignore"
"$qnx_mac" vm forward rm --json "$spare" >"$result" 2>"$err"
check "rm whose port stays open: exit 1, saying so" \
  "1 valid couldn't remove the forward of 127.0.0.1:$spare: port $spare on the Mac is still open (it is still saved; qnx-mac vm stop closes every forward)" \
  "$? $(valid_json "$result") $(json "$result" error)"
check "rm whose port stays open: still saved" 1 "$(grep -c "host_port=$spare " "$vm_p/forwards")"
rm -f "$FAKE_DIR/cancel-ignore"
"$qnx_mac" vm forward rm --json "$spare" >"$result" 2>"$err"
check "rm, once ssh closes it: removed, the port closed" "0 removed curl 7" "$? $(json "$result" removed.0.state) $(get "$spare")"

# ------------------------------------------------------------------ the master dies or hangs

# Killed: its socket stays behind. vm status tells the truth; the next command opens a new master.
old="$(master_pid)"
kill -9 "$old"
sleep 0.2
check "master killed: its socket is left" yes "$([[ -S "$vm_p/control/fwd.sock" ]] && echo yes || echo no)"
check "master killed: the ports are closed" "curl 7" "$(get "$p1")"
"$qnx_mac" vm status --json >"$result" 2>"$err"
check "master killed: vm status says failed, and what to do" \
  "0 failed the VM's SSH connection that carries the forwards has ended; qnx-mac vm forward list opens it again" \
  "$? $(json "$result" forwards.0.state) $(json "$result" forwards.0.error)"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "master killed: list opens a new one and applies every forward" "0 active active active" \
  "$? $(json "$result" forwards.0.state) $(json "$result" forwards.1.state) $(json "$result" forwards.2.state)"
check "master killed: a new master" yes "$([[ -n "$(master_pid)" && "$(master_pid)" != "$old" ]] && echo yes || echo no)"
check "and curl works again" yes "$([[ "$(get "$p1")" == "hello from QNX "* ]] && echo yes || echo no)"
# A master whose connection is reset as it opens, as QEMU's backlog of one does to connections at the
# same instant, with nothing printed (LogLevel=ERROR): it runs no command, so it is opened again.
kill -9 "$(master_pid)"
sleep 0.2
echo 1 > "$FAKE_DIR/master-reset"
masters_before="$(grep -c -x -- -N "$FAKE_DIR/ssh-master-args")"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "a master reset silently as it opens: opened again, every forward active" "0 active active active 2 0" \
  "$? $(json "$result" forwards.0.state) $(json "$result" forwards.1.state) $(json "$result" forwards.2.state) $(($(grep -c -x -- -N "$FAKE_DIR/ssh-master-args") - masters_before)) $(cat "$FAKE_DIR/master-reset")"
rm -f "$FAKE_DIR/master-reset"

# vm status only reports: it never ends, starts or signals a master, nor removes its files.
# A master starting (its socket there, fwd.master not written yet) is left alone.
master="$(master_pid)"
mv "$vm_p/control/fwd.master" "$tmp/fwd.master"
"$qnx_mac" vm status --json >"$result" 2>"$err"
check "vm status while a master starts: leaves it and its socket alone" "0 valid alive yes" \
  "$? $(valid_json "$result") $(kill -0 "$master" 2>/dev/null && echo alive || echo gone) $([[ -S "$vm_p/control/fwd.sock" ]] && echo yes || echo no)"
mv "$tmp/fwd.master" "$vm_p/control/fwd.master"
# Polled as fast as an agent can (vm-forward.pl status, which vm status runs, in two loops) while
# add opens a new master after the old one was killed: every add succeeds.
poll_status() {
  # shellcheck source=/dev/null
  source "$qnx_mac"
  while [[ ! -e "$tmp/stop-polling" ]]; do forward_helper status --json >/dev/null 2>&1; done
}
rm -f "$tmp/stop-polling"
poll_status &
background+=" $!"
poll_status &
background+=" $!"
added=0
for _ in 1 2 3 4 5 6; do
  kill -9 "$(master_pid)" 2>/dev/null
  sleep 0.2
  "$qnx_mac" vm forward add --json "$p1" >"$result" 2>"$err" && added=$((added + 1))
done
touch "$tmp/stop-polling"
# shellcheck disable=SC2086  # process ids
wait $background
background=""
check "vm status polled while add opens a new master: all six adds succeed" 6 "$added"
check "and curl works through the last master" yes "$([[ "$(get "$p1")" == "hello from QNX "* ]] && echo yes || echo no)"
# A master that hangs (stopped): vm status answers within a few seconds, says so, and leaves it.
"$qnx_mac" vm forward list >/dev/null 2>&1
master="$(master_pid)"
kill -STOP "$master"
start=$SECONDS
within 60 "$qnx_mac" vm status --json >"$result" 2>"$err"
status=$? took=$((SECONDS - start))
kill -CONT "$master"
check "master hung: vm status answers in a few seconds, one JSON object" "0 valid yes" \
  "$status $(valid_json "$result") $([[ $took -le 5 ]] && echo yes || echo "no ($took s)")"
check "master hung: vm status says it doesn't answer" \
  "failed the VM's SSH connection that carries the forwards doesn't answer; qnx-mac vm forward list opens a new one" \
  "$(json "$result" forwards.0.state) $(json "$result" forwards.0.error)"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "master hung: vm status left it, which carries on once it runs again" "0 active $master" \
  "$? $(state_of "$result" "$p1") $(master_pid)"

# Ctrl-C (SIGINT to the foreground process group) during an add that started a new master: the
# master isn't in that group, so it and every forward live on.
kill -9 "$(master_pid)"
sleep 0.2
masters="$(grep -c -x -- -N "$FAKE_DIR/ssh-master-args")"
touch "$FAKE_DIR/guest-netstat-slow"
rm -f "$FAKE_DIR/guest-netstat-asked"
# Its own process group, as a shell's foreground job has, with SIGINT not ignored as a background
# job's is.
perl -e '$SIG{INT} = "DEFAULT"; setpgrp(0, 0); exec @ARGV' "$qnx_mac" vm forward add --json "$p1" >"$result" 2>"$err" &
adder=$!
background+=" $adder"
wait_for "$FAKE_DIR/guest-netstat-asked"
master="$(master_pid)"
kill -INT -- "-$adder"
wait "$adder"
status=$?
background=""
rm -f "$FAKE_DIR/guest-netstat-slow"
check "Ctrl-C during add: add stops, after starting a new master" "yes yes" \
  "$([[ $status -ne 0 ]] && echo yes || echo no) $([[ $((masters + 1)) == "$(grep -c -x -- -N "$FAKE_DIR/ssh-master-args")" ]] && echo yes || echo no)"
check "Ctrl-C during add: the master lives on" alive "$(kill -0 "$master" 2>/dev/null && echo alive || echo gone)"
check "Ctrl-C during add: curl still works through the forwards" "yes yes" \
  "$([[ "$(get "$p1")" == "hello from QNX "* ]] && echo yes || echo no) $([[ "$(get "$p2")" == "hello from QNX "* ]] && echo yes || echo no)"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "Ctrl-C during add: list finds the same master, every forward active" "0 $master active active active" \
  "$? $(master_pid) $(json "$result" forwards.0.state) $(json "$result" forwards.1.state) $(json "$result" forwards.2.state)"

# Dying in the middle of an add: one JSON object, exit 1; the next command recovers.
echo forward > "$FAKE_DIR/master-die"
"$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
check "master dies during add: exit 1, one JSON object, ssh's words" "1 valid ssh: mux_client_request_session: read from master failed: Broken pipe" \
  "$? $(valid_json "$result") $(json "$result" error | sed 's/^.*on QNX: //')"
check "master dies during add: the forward isn't kept" 0 "$(grep -c "host_port=$p3 " "$vm_p/forwards")"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "after the master died: list recovers" "0 active active active" \
  "$? $(json "$result" forwards.0.state) $(json "$result" forwards.1.state) $(json "$result" forwards.2.state)"

# A netstat that shows no sockets at all, as macOS shows some processes: the forwards are still
# seen through lsof, and so is this user's holder of a port.
touch "$FAKE_DIR/mac-netstat-blind"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "netstat shows nothing: list still sees the forwards active" "0 active active active" \
  "$? $(json "$result" forwards.0.state) $(json "$result" forwards.1.state) $(json "$result" forwards.2.state)"
"$qnx_mac" vm forward add --json --host-port "$taken" 8080 >"$result" 2>"$err"
check "netstat shows nothing: a taken port is still refused, with its holder" "1 $holder perl" \
  "$? $(json "$result" holder.pid) $(json "$result" holder.command)"
check "netstat shows nothing: list, which checks no port, warns of nothing" 0 \
  "$("$qnx_mac" vm forward list --json >"$result" 2>"$err"; json "$result" warnings)"
rm -f "$FAKE_DIR/mac-netstat-blind"
# No rows from netstat means it can't be told what listens, not that nothing does: a port lsof and a
# bind find free is taken, with a warning that another user's listener can't be ruled out.
blind="netstat on the Mac listed no sockets, as macOS does in a process started from an ad-hoc-signed program (such as a locally built MCP server), so another user's listener on port $p3 can't be ruled out; lsof and a bind on 127.0.0.1 found none"
for how in empty blind; do
  touch "$FAKE_DIR/mac-netstat-$how"
  "$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
  check "netstat prints $([[ $how == empty ]] && echo nothing || echo "only its headers"): add works, with a warning" "0 active $blind" \
    "$? $(json "$result" forward.state) $(json "$result" warnings.0)"
  rm -f "$FAKE_DIR/mac-netstat-$how"
  "$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1
done
touch "$FAKE_DIR/mac-netstat-empty"
"$qnx_mac" vm forward add "$p3" >/dev/null 2>"$err"
check "the netstat warning, without --json, on standard error" "qnx-mac: $blind" "$(head -1 "$err")"
"$qnx_mac" vm forward rm "$p3" >/dev/null 2>&1
rm -f "$FAKE_DIR/mac-netstat-empty"

# Anything else failing underneath, such as the Mac's netstat: one JSON object, exit 1.
touch "$FAKE_DIR/mac-netstat-fail"
for command in "add $p3" list; do
  # shellcheck disable=SC2086  # the command's words
  "$qnx_mac" vm forward $command --json >"$result" 2>"$err"
  check "netstat on the Mac fails: ${command%% *} gives one JSON object, exit 1" "1 valid vm forward ${command%% *} couldn't finish: netstat on the Mac failed" \
    "$? $(valid_json "$result") $(json "$result" error)"
done
rm -f "$FAKE_DIR/mac-netstat-fail"
touch "$FAKE_DIR/mac-lsof-fail"
"$qnx_mac" vm forward rm --json "$p2" >"$result" 2>"$err"
check "lsof on the Mac fails: rm gives one JSON object, exit 1, and keeps the forward" \
  "1 valid couldn't remove the forward of 127.0.0.1:$p2: lsof on the Mac failed (it is still saved; qnx-mac vm stop closes every forward)" \
  "$? $(valid_json "$result") $(json "$result" error)"
"$qnx_mac" vm status --json >"$result" 2>"$err"
check "lsof on the Mac fails: vm status --json is still one JSON object, with no forwards" "0 valid true 0" \
  "$? $(valid_json "$result") $(json "$result" ok) $(json "$result" forwards)"
rm -f "$FAKE_DIR/mac-lsof-fail"
check "netstat or lsof on the Mac failing: nothing was lost" "3 0" "$(grep -c . "$vm_p/forwards") $(grep -c "host_port=$p3 " "$vm_p/forwards")"

# Hanging: every command still ends in time with one JSON object.
echo forward > "$FAKE_DIR/master-hang"
start=$SECONDS
within 60 "$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
check "master hangs during add: exit 1 in time, one JSON object" \
  "1 valid couldn't forward 127.0.0.1:$p3 to port $p3 on QNX: ssh -O forward didn't answer within 10 seconds yes" \
  "$? $(valid_json "$result") $(json "$result" error) $([[ $((SECONDS - start)) -le 25 ]] && echo yes || echo no)"
echo check forward cancel exit > "$FAKE_DIR/master-hang"
for command in list rm; do
  start=$SECONDS
  if [[ "$command" == rm ]]; then within 90 "$qnx_mac" vm forward rm --json "$p2" >"$result" 2>"$err"; status=$?
  else within 90 "$qnx_mac" vm forward list --json >"$result" 2>"$err"; status=$?; fi
  took=$((SECONDS - start)) in_time=no
  [[ ($status == 0 || $status == 1) && $took -le 60 ]] && in_time=yes
  check "master doesn't answer at all: $command still gives one JSON object in time" "valid yes" \
    "$(valid_json "$result") $in_time"
done
check "master doesn't answer at all: list says failed, with why" "failed" \
  "$("$qnx_mac" vm forward list --json >"$result" 2>"$err"; state_of "$result" "$p1")"
rm -f "$FAKE_DIR/master-hang"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "master answers again: list recovers" "0 active" "$? $(state_of "$result" "$p1")"
check "the hung masters are gone" 1 "$(pgrep -f "$FAKE_SSH_MASTER" | wc -l | tr -d ' ')"
"$qnx_mac" vm forward add "$p2" >/dev/null 2>&1

# ------------------------------------------------------------------- vm stop, vm start, a crash

master="$(master_pid)"
: > "$FAKE_DIR/ssh-control-log"
"$qnx_mac" vm stop --json >"$result" 2>"$err"
check "vm stop: ok" true "$(json "$result" ok)"
check "vm stop: asks the master to exit, rather than waiting for QEMU to take it along" 1 "$(grep -c '^exit' "$FAKE_DIR/ssh-control-log")"
check "vm stop: the master is gone" gone "$(kill -0 "$master" 2>/dev/null && echo alive || echo gone)"
check "vm stop: the forwards are kept, waiting" "stopped waiting waiting waiting" \
  "$("$qnx_mac" vm forward list --json >"$result"; json "$result" vm) $(json "$result" forwards.0.state) $(json "$result" forwards.1.state) $(json "$result" forwards.2.state)"
check "vm stop: the ports on the Mac are closed" "curl 7" "$(get "$p1")"
check "vm stop: the control directory is removed" gone "$([[ -e "$vm_p/control" ]] && echo there || echo gone)"
check "vm status, stopped: the forwards wait" "forwards: 3 (3 waiting) (qnx-mac vm forward list)" \
  "$("$qnx_mac" vm status 2>&1 | grep '^forwards:')"

# One forward's port taken while the VM was down: that one fails, the others apply, vm start succeeds.
kill "$holder"
wait "$holder" 2>/dev/null
holder="$(hold "$p2")"
"$qnx_mac" vm start --json >"$result" 2>"$err"
check "vm start with a forward's port taken: still succeeds" "0 true" "$? $(json "$result" ok)"
check "vm start: that forward failed, the others are active" "active active failed" \
  "$(state_of "$result" "$p1") $(state_of "$result" "$low") $(state_of "$result" "$p2")"
check "vm start: the failure's reason" "port $p2 on the Mac is in use by perl (process $holder, listening on 127.0.0.1:$p2)" \
  "$(json "$result" forwards.2.error)"
check "vm start: says so on standard error" \
  "qnx-mac: couldn't forward 127.0.0.1:$p2 to port $p2 on QNX: port $p2 on the Mac is in use by perl (process $holder, listening on 127.0.0.1:$p2)" \
  "$(cat "$err")"
check "vm status: counts the failed one" "forwards: 3 (2 active, 1 failed) (qnx-mac vm forward list)" \
  "$("$qnx_mac" vm status 2>&1 | grep '^forwards:')"
kill "$holder"
wait "$holder" 2>/dev/null
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "once the port is free, list applies it" "0 active null" "$? $(state_of "$result" "$p2") $(json "$result" forwards.2.error)"
check "and its old reason is cleared" 0 "$(grep -c "^$p2 " "$vm_p/control/forwards.failed")"
kill -9 "$(master_pid)"
sleep 0.2
"$qnx_mac" vm status --json >"$result" 2>"$err"
check "a later failure says what it is, not the old reason" "failed the VM's SSH connection that carries the forwards has ended; qnx-mac vm forward list opens it again" \
  "$(state_of "$result" "$p2") $(json "$result" forwards.2.error)"
"$qnx_mac" vm forward list >/dev/null 2>&1

# QEMU killed outright: its master ends, the ports close, and list says waiting.
master="$(master_pid)"
kill -9 "$(cat "$FAKE_DIR/qemu-pid")"
sleep 0.6
check "QEMU killed: the master ends with it" gone "$(kill -0 "$master" 2>/dev/null && echo alive || echo gone)"
check "QEMU killed: the port on the Mac is closed" "curl 7" "$(get "$p1")"
"$qnx_mac" vm forward list --json >"$result" 2>"$err"
check "QEMU killed: list says waiting" "0 stopped waiting" "$? $(json "$result" vm) $(json "$result" forwards.0.state)"
"$qnx_mac" vm start --json >"$result" 2>"$err"
check "vm start after a crash applies the list again" "0 active active active" \
  "$? $(json "$result" forwards.0.state) $(json "$result" forwards.1.state) $(json "$result" forwards.2.state)"
check "and curl works again" yes "$([[ "$(get "$p1")" == "hello from QNX "* ]] && echo yes || echo no)"

# A VM started by an older qnx-mac has no control directory and no master: only SSH is needed.
kill "$(master_pid)" 2>/dev/null
sleep 0.2
rm -rf "$vm_p/control"
check "an older VM: the ports are closed" "curl 7" "$(get "$p1")"
serve "$p3"
listening "*.$p2" "*.$p3"
"$qnx_mac" vm forward add --json "$p3" >"$result" 2>"$err"
check "add, VM started by an older qnx-mac: active, no warning" "0 active 0" \
  "$? $(json "$result" forward.state) $(json "$result" warnings)"
check "an older VM: the control directory is made, mode 700" 700 "$(stat -f %Lp "$vm_p/control")"
check "an older VM: every forward applies" "active active active active" \
  "$("$qnx_mac" vm forward list --json >"$result"; state_of "$result" "$p1") $(state_of "$result" "$low") $(state_of "$result" "$p2") $(state_of "$result" "$p3")"

# ------------------------------------------------------------------------------------- rm

"$qnx_mac" vm forward rm --json 9 >"$result" 2>"$err"
check "rm of a port that isn't forwarded: exit 1" "1 port 9 on the Mac isn't forwarded (qnx-mac vm forward list shows the forwards)" \
  "$? $(json "$result" error)"
check "rm of an unknown port with a known one removes neither" 4 "$("$qnx_mac" vm forward rm "$p1" 9 >/dev/null 2>&1; wc -l < "$vm_p/forwards" | tr -d ' ')"
"$qnx_mac" vm forward rm --json "$p1" >"$result" 2>"$err"
check "rm: the removed forward" "0 1 $p1 removed" "$? $(json "$result" removed) $(json "$result" removed.0.host_port) $(json "$result" removed.0.state)"
check "rm: ssh was asked to cancel it" 1 "$(grep -c -x "cancel 127.0.0.1:$p1:127.0.0.1:$p1" "$FAKE_DIR/ssh-control-log")"
check "rm: the port on the Mac is closed" "curl 7" "$(get "$p1")"
check "rm: says what it removed" "qnx-mac: removed the forward from 127.0.0.1:$low on the Mac to port 80 on QNX" "$("$qnx_mac" vm forward rm "$low" 2>&1)"
"$qnx_mac" vm forward rm --all --json >"$result" 2>"$err"
check "rm --all: the rest" "0 2" "$? $(json "$result" removed)"
check "rm --all: an empty list" "" "$(cat "$vm_p/forwards")"
check "rm --all with none: ok" "qnx-mac: there were no forwards" "$("$qnx_mac" vm forward rm --all 2>&1)"
check "rm --all: nothing listens any more" "nobody nobody" "$(listener_of "$p2") $(listener_of "$p3")"

# A VM stopped by vm stop: a forward removed while it was down isn't applied at the next start.
"$qnx_mac" vm forward add "$p1" >/dev/null 2>&1
"$qnx_mac" vm stop >/dev/null 2>&1
"$qnx_mac" vm forward rm "$p1" >/dev/null 2>&1
: > "$FAKE_DIR/ssh-control-log"
"$qnx_mac" vm start --json >"$result" 2>"$err"
check "a forward removed while the VM was down isn't applied" "0 0 0" "$? $(json "$result" forwards) $(grep -c '^forward' "$FAKE_DIR/ssh-control-log")"
"$qnx_mac" vm stop >/dev/null 2>&1
check "nothing of the fake ssh is left" 0 "$(pgrep -f "$FAKE_SSH_MASTER" | wc -l | tr -d ' ')"

if [[ $failures -gt 0 ]]; then
  echo "forward-host: $failures FAILED"
  exit 1
fi
echo "forward-host: PASS"
