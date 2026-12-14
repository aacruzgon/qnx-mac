#!/bin/bash
# Checks the message-passing codelab (docs/codelabs/message-passing.md) on real QNX 8.0 in QEMU: builds
# its finished code (docs/codelabs/message-passing/) with CMake, starts a persistent VM in a home of
# its own (a scratch QNX_MAC_HOME under build/tests, so that it doesn't touch yours), runs ctest, and
# runs the server and the client as the codelab does, checking the outputs it shows: the replies, an
# error, the counters, the pulse, a second server, Ctrl-C, the client without a server, the SEND and
# REPLY states in pidin, and the messages, states and pulses in a trace. About two minutes. Needs the
# installed SDP and CMake 3.24 or later.
set -uo pipefail
# Ctrl-C ends the test; the EXIT trap still cleans up.
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests/codelab-message-passing"
qnx_mac="$root/bin/qnx-mac"
failures=0

if ! command -v cmake >/dev/null; then
  echo "skipped: codelab-message-passing (needs cmake: brew install cmake)"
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
  echo "codelab-message-passing: no QNX target files in $sysroot: run qnx-mac setup" >&2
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
project="$out/shout"
cp -R "$root/docs/codelabs/message-passing" "$project"
rm -rf "$project/build" "$project/cmake/qnx-mac.local.cmake"
cd "$project" || exit 1

(cmake --preset qnx && cmake --build --preset qnx) >"$out/build.log" 2>&1
check "the finished code configures and builds" 0 "$?"
check "the build has no warnings" 0 "$(grep -c 'warning:' "$out/build.log")"

# The servers this test runs in the background, which the EXIT trap stops.
servers=""
cleanup() {
  local pid
  for pid in $servers; do kill -TERM "$pid" 2>/dev/null; done
  for pid in $servers; do wait "$pid" 2>/dev/null; done
  "$qnx_mac" vm stop >/dev/null 2>&1
}
trap cleanup EXIT

if ! "$qnx_mac" vm start >"$out/vm-start.log" 2>&1; then
  cat "$out/vm-start.log" >&2
  echo "codelab-message-passing: vm start failed, so nothing ran on QNX" >&2
  exit 1
fi

ctest --preset qnx --output-on-failure >"$out/ctest.log" 2>&1
check "ctest --preset qnx passes" 0 "$?"
"$qnx_mac" run --file build/shout_server --file build/shout_client build/shout_test >"$out/test.out" 2>&1
check "shout_test: exit 0" 0 "$?"
check "shout_test: 10 checks, all ok" "10 0" "$(grep -c '^ok - ' "$out/test.out") $(grep -c '^not ok' "$out/test.out")"
check "shout_test: the summary line" 1 "$(grep -cx 'shout_test: 0 failures' "$out/test.out")"

# Starts shout_server with the arguments given, in the background, with SIGINT at its default, as
# Ctrl-C finds it in a terminal; its output goes to $out/server.<n>.out. Waits for its first line.
# Sets $server (the qnx-mac run's pid) and $server_out.
server_count=0
start_server() {
  server_count=$((server_count + 1))
  server_out="$out/server.$server_count.out"
  perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$qnx_mac" run --timeout 600 build/shout_server "$@" >"$server_out" 2>&1 &
  server=$!
  servers="$servers $server"
  local i
  for ((i = 0; i < 150; i++)); do
    grep -q '^shout_server: serving shout$' "$server_out" 2>/dev/null && return 0
    kill -0 "$server" 2>/dev/null || return 1
    sleep 0.2
  done
  return 1
}
# Stops a server as Ctrl-C would; sets $stop_status.
stop_server() {
  kill -INT "$server" 2>/dev/null
  wait "$server"
  stop_status=$?
}
# Runs the client; its output in $client_out and $client_err, its status in $client_status.
client() {
  "$qnx_mac" run build/shout_client "$@" >"$out/client.out" 2>"$out/client.err"
  client_status=$?
  client_out="$(cat "$out/client.out")"
  client_err="$(grep -v '^qnx-mac: exit status' "$out/client.err")"
}
shout_threads() {
  "$qnx_mac" vm shell -- pidin 2>&1 | grep 'shout_' || true
}

# Steps 3, 4, 6 and 7.
start_server
check "step 3: the server starts" "shout_server: serving shout" "$(head -1 "$server_out")"
check "step 3: its name is in /dev/name/local" shout "$("$qnx_mac" vm shell -- ls /dev/name/local 2>&1 | grep -x shout)"
"$qnx_mac" run build/shout_server >"$out/second.out" 2>&1
status=$?
check "step 3: a second server is refused" "1 shout_server: name_attach: File exists" "$status $(head -1 "$out/second.out")"
client "hello, qnx"
check "step 4: the reply is in capitals" "0 HELLO, QNX" "$client_status $client_out"
client ""
check "step 6: an empty text gives EINVAL" "1 shout_client: MsgSend: Invalid argument" "$client_status $client_err"
client -s
check "step 6: the counters" "0 1 shouts, 1 errors" "$client_status $client_out"
client -r
check "step 7: the pulse is sent" "0 sent a reset pulse" "$client_status $client_out"
for ((i = 0; i < 10; i++)); do
  client -s
  [[ "$client_out" != "0 shouts, 0 errors" ]] || break
  sleep 0.2
done
check "step 7: the pulse resets the counters" "0 shouts, 0 errors" "$client_out"
check "step 7: the server says so" 1 "$(grep -cx 'shout_server: counters reset by a pulse' "$server_out")"
client one two
check "the client's usage" "2 usage: shout_client <text> | -s | -r" "$client_status $client_err"

# Step 5: Ctrl-C stops the server on QNX too, and the client then can't find it.
stop_server
check "step 5: Ctrl-C ends the run with 130" "130 qnx-mac: interrupted" "$stop_status $(tail -1 "$server_out")"
check "step 5: the server is gone from QNX" "" "$(shout_threads)"
client "hello, qnx"
check "step 5: no server, no name" "1 shout_client: can't find shout: No such file or directory" "$client_status $client_err"

# Step 5: with a slow server, one client is REPLY-blocked on it and the next SEND-blocked.
start_server 8
"$qnx_mac" run build/shout_client one >"$out/one.out" 2>&1 &
one=$!
states=""
for ((i = 0; i < 25; i++)); do
  states="$(shout_threads)"
  [[ "$states" != *" REPLY "* ]] || break
  sleep 0.2
done
"$qnx_mac" run build/shout_client two >"$out/two.out" 2>&1 &
two=$!
for ((i = 0; i < 25; i++)); do
  states="$(shout_threads)"
  [[ "$states" != *" SEND "* ]] || break
  sleep 0.2
done
check "step 5: the server is in NANOSLEEP, one client REPLY-blocked, the other SEND-blocked" "NANOSLEEP REPLY SEND" \
  "$(awk '{ print $5 }' <<< "$states" | sort | paste -sd' ' -)"
wait "$one"
status=$?
check "step 5: the first client's reply" "0 ONE" "$status $(head -1 "$out/one.out")"
wait "$two"
status=$?
check "step 5: the second client's reply" "0 TWO" "$status $(head -1 "$out/two.out")"
stop_server

# Step 9: a trace of a client that waits behind another.
start_server 4
"$qnx_mac" run build/shout_client first >"$out/first.out" 2>&1 &
first=$!
sleep 1
"$qnx_mac" trace -o "$out/trace.json" build/shout_client second >"$out/trace.out" 2>&1
status=$?
check "step 9: the trace is made" "0 SECOND" "$status $(grep -x SECOND "$out/trace.out")"
wait "$first"
stop_server
# Prints what step 9 says to look for, each "yes" or what was found instead.
perl -MJSON::PP -e '
  local $/;
  open(my $f, "<", $ARGV[0]) or die "cannot read $ARGV[0]\n";
  my $j = JSON::PP->new->utf8->decode(<$f>);
  my @e = @{$j->{traceEvents}};
  my $me = $j->{otherData}{pid};
  my %name = map { $_->{pid} => $_->{args}{name} } grep { $_->{ph} eq "M" && $_->{name} eq "process_name" } @e;
  my ($server) = grep { $name{$_} eq "shout_server" } keys %name;
  my @states = map { $_->{name} } sort { $a->{ts} <=> $b->{ts} } grep { $_->{pid} == $me && $_->{ph} eq "X" && $_->{name} =~ /^(SEND|REPLY) / && $_->{dur} > 100000 } @e;
  my %replies = map { $_->{args}{"smsg[0]"} => 1 } grep { $_->{pid} == ($server // -1) && $_->{name} eq "MSG_REPLYV" } @e;
  my (%from, %to);
  for (grep { $_->{ph} =~ /^[sf]$/ } @e) {
    $from{"$_->{name} $_->{id}"} = $_->{pid} if $_->{ph} eq "s";
    $to{"$_->{name} $_->{id}"} = $_->{pid} if $_->{ph} eq "f";
  }
  my $flow = sub { my ($n, $a, $b) = @_; (grep { /^$n / && $from{$_} == $a && ($to{$_} // -1) == $b } keys %from) ? "yes" : "no" };
  print join("\n",
    "client-name " . ($name{$me} // "none"),
    "server " . (defined $server ? "yes" : "no"),
    "states " . join(",", @states),
    "replies " . join(",", sort keys %replies),
    "message " . $flow->("message", $me, $server // -1),
    "reply " . $flow->("reply", $server // -1, $me),
    "disconnect " . ((grep { $_->{pid} == $me && $_->{name} eq "snd_pulse_dis" } @e) && (grep { $_->{pid} == ($server // -1) && $_->{name} eq "rec_pulse" } @e) ? "yes" : "no"),
    "receive " . ((grep { $_->{pid} == ($server // -1) && $_->{ph} eq "X" && $_->{name} eq "RECEIVE 10" } @e) ? "yes" : "no")), "\n";
' "$out/trace.json" >"$out/trace.facts" 2>&1
fact() { sed -n "s/^$1 //p" "$out/trace.facts"; }
check "step 9: the traced program is the client, and the server is in the trace" "shout_client yes" "$(fact client-name) $(fact server)"
check "step 9: the client is SEND-blocked, then REPLY-blocked" "SEND 10,REPLY 10" "$(fact states)"
check "step 9: the server's replies" "FIRST,SECOND" "$(fact replies)"
check "step 9: a message arrow from the client to the server, and a reply arrow back" "yes yes" "$(fact message) $(fact reply)"
check "step 9: the disconnect pulse, sent and received" yes "$(fact disconnect)"
check "step 9: the server waits in RECEIVE" yes "$(fact receive)"

check "no core was kept" "" "$(ls -A "$QNX_MAC_CORE_STORE" 2>/dev/null)"
check "the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null)"

if [[ $failures -gt 0 ]]; then
  echo "codelab-message-passing: $failures check(s) failed"
  exit 1
fi
echo "codelab-message-passing: all checks passed"
