#!/bin/bash
# Checks qnx-mac trace on real QNX 8.0 in QEMU, in a persistent VM of its own (a scratch QNX_MAC_HOME
# under build/tests, so that it doesn't touch yours): traces tests/trace-probe.c and checks the named
# threads, a MUTEX slice in the high thread, the low thread running at the priority it inherited,
# message flows, user events, the exit status, --max-mb, --ring, --seconds with and without a program,
# fast events, threads that reuse a thread id, a busy tracelogger, a timeout (also after --seconds or
# --max-mb stopped tracelogger first), a trace of 15 seconds, Ctrl-C (also with tracelogger
# stopped), and that nothing is left in the VM: no program, no tracelogger, nothing in QNX's
# /dev/shmem. Takes about four minutes. Needs the installed SDP.
# The queries are Perl, in single quotes.
# shellcheck disable=SC2016
set -uo pipefail
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests/trace"
qnx_mac="$root/bin/qnx-mac"
failures=0

# The target files are found from the person's QNX_MAC_HOME, before it points at the scratch one.
export QNX_MAC_SYSROOT="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}"
# Tests never write to the person's core store: the probe doesn't crash, and a store of this test's
# own is checked to stay empty.
user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null)"
rm -rf "$out"
mkdir -p "$out"
export QNX_MAC_HOME="$out/home" QNX_MAC_CORE_STORE="$out/cores"

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}
# Evaluates a Perl expression with $j, the file's JSON, $t, its trace object (for a result), and @e,
# its traceEvents (for a trace); prints the result, arrays joined with ",". Usage: query <file> <expression>
query() {
  perl -MJSON::PP -e '
    local $/; open(my $f, "<", $ARGV[0]) or die "cannot read $ARGV[0]\n";
    our $j = JSON::PP->new->utf8->decode(<$f>);
    our $t = ref $j eq "HASH" ? $j->{trace} : undef;
    our @e = ref $j eq "HASH" && $j->{traceEvents} ? @{$j->{traceEvents}} : ();
    sub b { JSON::PP::is_bool($_[0]) ? ($_[0] ? "true" : "false") : defined $_[0] ? $_[0] : "null" }
    sub thread { my ($name) = @_; my ($x) = grep { ($_->{name} // "") eq $name } @{$t->{process}{threads}}; $x }
    my @r = eval $ARGV[1]; die $@ if $@;
    print join(",", map { b($_) } @r);' "$1" "$2" 2>&1
}
result="$out/result.json"
# Usage: trace [trace options...]: the result in $result, the status in $status.
trace() {
  (cd "$out" && "$qnx_mac" trace --json --no-core "$@" >"$result" 2>"$out/trace.err")
  status=$?
}
# What a trace may leave in the VM: files in /dev/shmem other than slogger2's, a running
# tracelogger or trace-probe, deploy directories. Filtered on the Mac: QNX's image may have no grep.
vm_left() {
  local listing
  listing="$("$qnx_mac" vm shell -- /bin/sh -c 'ls /dev/shmem /tmp; pidin -F "%N" 2>/dev/null' 2>&1)" ||
    { echo "couldn't look: $listing"; return; }
  listing="$(printf '%s\n' "$listing" | grep -E '\.kev$|tracelogger|trace-probe|qnx-mac-' || true)"
  echo "${listing//$'\n'/ }"
}

"$qnx_mac" build -std=gnu17 -g -O1 -Wall -Wextra "$root/tests/trace-probe.c" -o "$out/trace-probe" >/dev/null || exit 1
probe="$out/trace-probe"

trap '"$qnx_mac" vm stop >/dev/null 2>&1' EXIT
"$qnx_mac" vm start --json >"$result" 2>"$out/trace.err"
check "vm start in a home of its own" 0 "$?"

# The probe: three priorities and a mutex, a server, a client and a timer.
trace -o probe.json "$probe"
trace_file="$out/probe.json"
wide_bytes="$(query "$result" '$t->{bytes_kev}')"
check "trace: the probe's status" 0 "$status"
check "trace: the output and the trace's path" "trace-probe: done $trace_file" \
  "$(query "$result" '($j->{stdout} =~ /(trace-probe: done)/)[0] . " $t->{path}"')"
check "trace: wide, emulated, not cut, nothing left out" "wide emulated false 0 null" \
  "$(query "$result" 'join " ", map { b($t->{$_}) } qw(mode timing truncated unparsed_lines error)')"
check "trace: QNX's two CPUs and clock" "2 62500000" "$(query "$result" '"$t->{cpus} $t->{cycles_per_second}"')"
check "trace: the program's process" trace-probe "$(query "$result" '$t->{process}{name}')"
check "trace: the threads, by name" "client-15 high-30 low-10 main-40 medium-20 server-25" \
  "$(query "$result" 'join " ", sort map { $_->{name} // "?" } @{$t->{process}{threads}}')"
check "trace: high-30 waited longest on the mutex" MUTEX "$(query "$result" 'thread("high-30")->{longest_blocked}{state}')"
check "trace: low-10 ran at 30, inherited through the mutex" yes \
  "$(query "$result" '(grep { $_ == 30 } @{thread("low-10")->{priorities}}) ? "yes" : "no"')"
check "trace: client-15 was in SEND or REPLY" yes \
  "$(query "$result" 'my $s = thread("client-15")->{seconds}; ($s->{REPLY} || $s->{SEND}) ? "yes" : "no"')"
check "trace: messages sent and pulses received" "yes yes" \
  "$(query "$result" 'my $p = $t->{process}; ($p->{messages_sent} >= 10 ? "yes" : "no") . " " . ($p->{pulses_received} >= 20 ? "yes" : "no")')"
check "trace: user events, with strings that fill their words" "trace-probe: start|low: releasing the mutex|trace-probe: end" \
  "$(query "$result" 'join "|", grep { defined && /^(trace-probe: start|low: releasing the mutex|trace-probe: end)$/ } map { $_->{text} } @{$t->{user_events}}')"
check "trace: the trace_logi values" "0,1,2,3,4,5,6,7,8,9" \
  "$(query "$result" 'map { $_->{values}[0] } grep { $_->{code} == 6 } @{$t->{user_events}}')"
check "the trace file: high-30's MUTEX slice" yes \
  "$(query "$trace_file" 'my ($h) = grep { $_->{name} eq "thread_name" && $_->{args}{name} =~ /^high-30\b/ } @e; (grep { $_->{ph} eq "X" && $_->{pid} == $h->{pid} && $_->{tid} == $h->{tid} && $_->{name} eq "MUTEX 30" } @e) ? "yes" : "no"')"
check "the trace file: low-10's RUNNING 30 slices" yes \
  "$(query "$trace_file" 'my ($l) = grep { $_->{name} eq "thread_name" && $_->{args}{name} =~ /^low-10\b/ } @e; (grep { $_->{ph} eq "X" && $_->{pid} == $l->{pid} && $_->{tid} == $l->{tid} && $_->{name} eq "RUNNING 30" } @e) ? "yes" : "no"')"
check "the trace file: every message flow has both ends" "yes 0" \
  "$(query "$trace_file" 'my %f; $f{$_->{id}}{$_->{ph}}++ for grep { $_->{ph} =~ /^[sf]$/ } @e; (keys %f >= 20 ? "yes" : "no") . " " . scalar(grep { !$_->{s} || !$_->{f} } values %f)')"
check "the trace file: main-40 is thread 1, on the track Perfetto gives the main thread" "main-40 (tid 1) yes" \
  "$(query "$trace_file" 'my ($m) = grep { $_->{ph} eq "M" && $_->{name} eq "thread_name" && $_->{args}{name} =~ /^main-40/ } @e; "$m->{args}{name} " . ($m->{tid} == $m->{pid} && $m->{tid} == $j->{otherData}{pid} ? "yes" : "no")')"
check "the trace file: the CPUs' tracks" "CPU 0,CPU 1" \
  "$(query "$trace_file" 'map { $_->{args}{name} } grep { $_->{ph} eq "M" && $_->{pid} == 0 && $_->{name} eq "thread_name" } @e')"
check "the trace file: the exec's loader is named, and ends before the program starts" "exec of trace-probe yes" \
  "$(query "$trace_file" 'my ($l) = grep { $_->{ph} eq "M" && $_->{name} eq "process_name" && $_->{args}{name} =~ /^exec of trace-probe/ } @e; my ($u) = grep { $_->{ph} eq "i" && $_->{name} =~ /trace-probe: start/ } @e; my @s = grep { $_->{ph} eq "X" && $_->{pid} == $l->{pid} } @e; my $end = 0; for (@s) { $end = $_->{ts} + $_->{dur} if $_->{ts} + $_->{dur} > $end } ($l->{args}{name} =~ /^(exec of trace-probe)/)[0] . " " . (@s && $end < $u->{ts} ? "yes" : "no: ends at $end, start at $u->{ts}")')"
check "the trace file: says its timing is emulated" emulated "$(query "$trace_file" '$j->{otherData}{timing}')"
check "trace: nothing left in the VM" "" "$(vm_left)"
(cd "$out" && "$qnx_mac" trace --no-core -o text.json "$probe" >/dev/null 2>"$out/trace.err")
check "trace: the text output" 2 "$(grep -cE '^qnx-mac: (trace of [0-9]+ events \([0-9.]+s, 2 CPUs\) in text.json: open it in https://ui.perfetto.dev|QEMU emulates the CPU: the trace shows order and priorities, not real-time durations)$' "$out/trace.err")"

# The program's status, and the default name in the current directory.
trace "$probe" exit 7
check "trace: exit 7, with a trace" "7 $out/trace-probe-trace.json" "$status $(query "$result" '$t->{path}')"

# --max-mb: the recording stops at about that size; the trace is the run's first part.
trace --max-mb 1 -o max.json "$probe" busy 3
check "--max-mb 1: the program's status, cut by --max-mb" "0 true max_mb" "$status $(query "$result" 'b($t->{truncated}) . " " . b($t->{truncated_by})')"
check "--max-mb 1: about a megabyte" yes "$(query "$result" '$t->{bytes_kev} > 900000 && $t->{bytes_kev} <= 1048576 ? "yes" : "no: $t->{bytes_kev}"')"
check "--max-mb 1: the start, not the end" "busy: start|" \
  "$(query "$result" 'join "|", grep { defined && /busy: (start|end)/ } map { $_->{text} } @{$t->{user_events}}')|"
# --ring: only the last --max-mb, written when the program ends.
trace --ring --max-mb 1 -o ring.json "$probe" busy 3
check "--ring --max-mb 1: the program's status, cut by the ring" "0 true ring" "$status $(query "$result" 'b($t->{truncated}) . " " . b($t->{truncated_by})')"
check "--ring --max-mb 1: the end, not the start" "busy: end|" \
  "$(query "$result" 'join "|", grep { defined && /busy: (start|end)/ } map { $_->{text} } @{$t->{user_events}}')|"
check "--ring --max-mb 1: about a megabyte" yes "$(query "$result" '$t->{bytes_kev} > 500000 && $t->{bytes_kev} < 1600000 ? "yes" : "no: $t->{bytes_kev}"')"
# --seconds with a program that runs longer.
trace --seconds 1 -o seconds.json "$probe" spin 3
check "--seconds 1 with a longer program: cut at about a second" "0 true seconds yes" \
  "$status $(query "$result" 'b($t->{truncated}) . " " . b($t->{truncated_by}) . " " . ($t->{seconds} > 0.8 && $t->{seconds} < 1.6 ? "yes" : "no: $t->{seconds}")')"
# --ring --seconds with a longer program: the program's start is there, its end is what is missing.
trace --ring --seconds 1 -o ring-seconds.json "$probe" spin 3
check "--ring --seconds 1 with a longer program: cut by --seconds, with the program's start" "0 seconds spin: start|" \
  "$status $(query "$result" 'b($t->{truncated_by}) . " " . join("|", grep { defined && /^spin: start$/ } map { $_->{text} } @{$t->{user_events}})')|"
# --seconds alone: the whole system, the busiest processes.
trace --seconds 1
check "--seconds alone: the whole system" "0 null yes" \
  "$status $(query "$result" 'b($t->{process}) . " " . (@{$t->{processes}} > 2 ? "yes" : "no")')"
check "--seconds alone: about a second, in qnx-trace.json" "yes $out/qnx-trace.json" \
  "$(query "$result" '($t->{seconds} > 0.8 && $t->{seconds} < 1.6 ? "yes" : "no: $t->{seconds}") . " $t->{path}"')"
check "--seconds alone: QNX's own processes" yes "$(query "$result" '(grep { $_->{name} eq "procnto-smp-instr" || $_->{name} eq "io-sock" } @{$t->{processes}}) ? "yes" : "no"')"
# Fast events without kernel calls or interrupts.
trace --fast --no-kernel-calls --no-interrupts -o fast.json "$probe"
check "--fast --no-kernel-calls --no-interrupts: the summary" "0 fast false false" \
  "$status $(query "$result" 'join " ", map { b($t->{$_}) } qw(mode kernel_calls interrupts)')"
check "--fast: no priorities" "" "$(query "$result" 'map { @{$_->{priorities}} } @{$t->{process}{threads}}')"
check "--fast --no-kernel-calls --no-interrupts: none in the trace" "0 0" \
  "$(query "$out/fast.json" 'scalar(grep { ($_->{cat} // "") eq "kernel" } @e) . " " . scalar(grep { ($_->{cat} // "") eq "interrupt" } @e)')"
check "--fast --no-kernel-calls --no-interrupts: a smaller .kev" yes \
  "$(query "$result" '$t->{bytes_kev}' | awk -v wide="$wide_bytes" '{ print ($1 < wide / 2) ? "yes" : "no: " $1 " against " wide }')"
# --kev keeps the raw trace.
trace --kev "$out/probe.kev" -o kev.json "$probe"
check "--kev: the raw trace is kept" "0 yes" "$status $([[ -s "$out/probe.kev" && "$(query "$result" '$t->{kev_path}')" == "$out/probe.kev" ]] && echo yes || echo no)"

# Threads created and joined one after another: QNX gives them the same thread id, and each is a
# thread of its own, with its own name and time.
trace -o sequence.json "$probe" sequence
check "sequence: three threads with one thread id, each of which ran" "0 first second third 1 yes" \
  "$status $(query "$result" 'my @s = grep { $_->{name} =~ /^(first|second|third)$/ } @{$t->{process}{threads}}; my %tid = map { $_->{tid} => 1 } @s; join(" ", map { $_->{name} } @s) . " " . scalar(keys %tid) . " " . ((grep { ($_->{seconds}{RUNNING} // 0) > 0.02 } @s) == 3 ? "yes" : "no")')"
check "sequence: a track for each in the trace file" "first second third 3" \
  "$(query "$out/sequence.json" 'my @n = grep { $_->{ph} eq "M" && $_->{name} eq "thread_name" && $_->{args}{name} =~ /^(first|second|third)\b/ } @e; my %track = map { $_->{tid} => 1 } @n; join(" ", map { $_->{args}{name} =~ /^(\w+)/ } sort { $a->{tid} <=> $b->{tid} } @n) . " " . scalar(keys %track)')"

# Strings and names that could be misread: quotes, UTF-8, a tab and a newline, text that looks like an
# event's fields, and a thread named "evil pid:1 tid:1", which must name itself and not pid 1's thread.
trace -o strings.json "$probe" strings
check "strings: the user events' text as the program logged it" \
  '["say \"hi\" now","caf\u00e9 \u2713","a\tb\nc","x\" pid:5 tid:9 d0:0x1","ok"]' \
  "$(query "$result" 'JSON::PP->new->ascii->encode([map { $_->{text} } grep { $_->{code} >= 10 && $_->{code} <= 14 } @{$t->{user_events}}])')"
check "strings: the thread named like fields is the program's" "evil pid:1 tid:1 yes" \
  "$(query "$out/strings.json" 'my @n = grep { $_->{ph} eq "M" && $_->{name} eq "thread_name" && $_->{args}{name} =~ /^evil/ } @e; my $p = $j->{otherData}{pid}; ($n[0]{args}{name} =~ /^(evil pid:1 tid:1)/)[0] . " " . (@n == 1 && $n[0]{pid} == $p ? "yes" : "no")')"

# Another tracelogger running in the VM: refused before the program starts.
"$qnx_mac" vm shell -- /bin/sh -c 'tracelogger -c -s 60 -f /dev/shmem/other.kev </dev/null >/dev/null 2>&1 &' 2>/dev/null
sleep 1
trace -o busy.json "$probe"
check "a busy tracelogger: 126" 126 "$status"
check "a busy tracelogger: says so" "tracelogger is already running in the VM (only one trace can be recorded at a time)" \
  "$(query "$result" '$j->{error}')"
check "a busy tracelogger: the program didn't run" "" "$(query "$result" '$j->{stdout}')"
"$qnx_mac" vm shell -- /bin/sh -c 'slay -s INT tracelogger; sleep 1; rm -f /dev/shmem/other.kev' >/dev/null 2>&1

# tracelogger failing just after its header: a ring QNX can't allocate, here because /dev/shmem
# holds 600 MB of the VM's 1 GB. Refused before the program starts, with tracelogger's own error.
"$qnx_mac" vm shell -- dd if=/dev/zero of=/dev/shmem/qnx-mac-test-fill bs=1048576 count=600 >/dev/null 2>&1
trace --ring --max-mb 300 -o nomem.json "$probe" exit 3
"$qnx_mac" vm shell -- rm -f /dev/shmem/qnx-mac-test-fill >/dev/null 2>&1
check "a ring QNX can't allocate: 126, tracelogger's error, the program not run" \
  "126 tracelogger couldn't start: tracelogger: tracelog_start: Not enough memory|" \
  "$status $(query "$result" '$j->{error}')|$(query "$result" '$j->{stdout}')"
check "a ring QNX can't allocate: nothing left in the VM" "" "$(vm_left)"

# A hung program: at the timeout, tracelogger is told to stop, the program is killed, and the trace
# shows where it was stuck: main blocked on the mutex until the end.
trace --timeout 6 -o hang.json "$probe" hang
check "a timeout: 124, with a trace" "124 yes" "$status $(query "$result" 'defined $t->{path} ? "yes" : "no"')"
# Main's longest state is MUTEX, from the moment it says it waits (within 10 ms) to the trace's end.
# Not a length: the timeout counts from the deploy's start, which a loaded Mac makes slower (0.4 s
# idle, 2.4 s with every CPU busy), so the trace, and the wait in it, can be under 4 s of the 6.
check "a timeout: main blocked on the mutex for the rest of the run" "MUTEX 10 yes yes" \
  "$(query "$out/hang.json" 'my ($m) = grep { $_->{name} eq "thread_name" && $_->{args}{name} =~ /^main-hang\b/ } @e; my ($s) = sort { $b->{dur} <=> $a->{dur} } grep { $_->{ph} eq "X" && $_->{cat} eq "state" && $_->{pid} == $m->{pid} && $_->{tid} == $m->{tid} } @e; my ($w) = grep { $_->{ph} eq "i" && $_->{pid} == $m->{pid} && $_->{name} =~ /main: waiting for the mutex/ } @e; my $end = 0; for (@e) { my $x = ($_->{ts} // 0) + ($_->{dur} // 0); $end = $x if $x > $end } "$s->{name} " . ($w && $s->{ts} >= $w->{ts} && $s->{ts} - $w->{ts} < 1e4 ? "yes" : "no: from $s->{ts}, waiting at " . ($w ? $w->{ts} : "none")) . " " . (abs($s->{ts} + $s->{dur} - $end) < 1 ? "yes" : "no: to " . ($s->{ts} + $s->{dur}) . ", the trace to $end")')"
# The check above passes a trace that is cut short (1 s after the wait), so the trace must also last
# to the timeout: it starts after the deploy and ends as the timeout tells tracelogger to stop, within
# a second (5.7 s of trace after a 0.4 s deploy idle, 5.25 after 0.86 s under load).
check "a timeout: the trace lasts until the timeout" yes \
  "$(query "$result" 'my $want = 6 - $j->{deploy_seconds} - 1; $t->{seconds} >= $want ? "yes" : "no: $t->{seconds} s, the timeout less the deploy and a second $want s"')"
check "a timeout: the summary is about the program, main longest in MUTEX" "trace-probe MUTEX" \
  "$(query "$result" 'my $p = $t->{process}; ref $p ? "$p->{name} " . (thread("main-hang") // {})->{longest_blocked}{state} : "null"')"
check "a timeout: nothing left in the VM" "" "$(vm_left)"
check "a timeout: no claim that the trace was cut" "false null" "$(query "$result" 'b($t->{truncated}) . " " . b($t->{truncated_by})')"
# After a timeout the program's end is never in the trace, but tracelogger that stopped by itself well
# before it still cut the trace: at --seconds (a trace of 2.005 s, the program had 5.7), or at --max-mb
# (busy writes about a megabyte a second).
trace --timeout 6 --seconds 2 -o hang-seconds.json "$probe" hang
check "a timeout after --seconds stopped tracelogger: cut by seconds" "124 true seconds" \
  "$status $(query "$result" 'b($t->{truncated}) . " " . b($t->{truncated_by})')"
trace --timeout 6 --max-mb 1 -o hang-max.json "$probe" busy 30
check "a timeout after --max-mb stopped tracelogger: cut by max_mb" "124 true max_mb" \
  "$status $(query "$result" 'b($t->{truncated}) . " " . b($t->{truncated_by})')"
check "a timeout after tracelogger stopped: nothing left in the VM" "" "$(vm_left)"

# A longer trace: 15 seconds of a program.
trace -o long.json "$probe" spin 15
check "a trace of 15 seconds" "0 yes false" \
  "$status $(query "$result" '($t->{seconds} > 14 ? "yes" : "no: $t->{seconds}") . " " . b($t->{truncated})')"
check "a trace of 15 seconds: every user event" "152 0" "$(query "$result" 'scalar(@{$t->{user_events}}) . " $t->{user_events_omitted}"')"

# Ctrl-C (SIGINT to the process group): the program and tracelogger stopped, nothing left.
# In a process group of its own, with SIGINT back to its default: bash ignores it in a background
# command.
perl -e '$SIG{INT} = "DEFAULT"; chdir(shift) or die; setpgrp(0, 0); exec @ARGV' "$out" \
  "$qnx_mac" trace --json --no-core -o int.json "$probe" spin 30 >"$result" 2>"$out/trace.err" &
runner=$!
sleep 6
kill -INT -- "-$runner"
wait "$runner"
status=$?
check "Ctrl-C: 130, one result, no trace" "130 interrupted null no" \
  "$status $(query "$result" '$j->{error} . " " . b($t)') $([[ -e "$out/int.json" ]] && echo yes || echo no)"
sleep 1
check "Ctrl-C: nothing left in the VM" "" "$(vm_left)"

# Ctrl-C with tracelogger stopped (SIGSTOP), so that it can't answer SIGINT: the program is stopped
# all the same, at once.
perl -e '$SIG{INT} = "DEFAULT"; chdir(shift) or die; setpgrp(0, 0); exec @ARGV' "$out" \
  "$qnx_mac" trace --json --no-core -o int.json "$probe" spin 40 >"$result" 2>"$out/trace.err" &
runner=$!
sleep 6
"$qnx_mac" vm shell -- slay -s STOP tracelogger >/dev/null 2>&1
interrupted_at=$SECONDS
kill -INT -- "-$runner"
wait "$runner"
status=$?
check "Ctrl-C, tracelogger stopped: 130 within 10 seconds" "130 yes" \
  "$status $([[ $((SECONDS - interrupted_at)) -le 10 ]] && echo yes || echo "no: $((SECONDS - interrupted_at))s")"
check "Ctrl-C, tracelogger stopped: the program and tracelogger are gone" "" "$(vm_left)"

# Ctrl-C while traceprinter decodes: its container is stopped too, not only docker's client.
perl -e '$SIG{INT} = "DEFAULT"; chdir(shift) or die; setpgrp(0, 0); exec @ARGV' "$out" \
  "$qnx_mac" trace --no-core -o decode.json "$probe" busy 4 >/dev/null 2>"$out/trace.err" &
runner=$!
until grep -q 'decoding the trace' "$out/trace.err" 2>/dev/null || ! kill -0 "$runner" 2>/dev/null; do sleep 0.2; done
sleep 1
container="$(docker ps --latest --filter name=-traceprinter --format '{{.Names}}' 2>/dev/null)"
kill -INT -- "-$runner"
wait "$runner"
status=$?
sleep 1
check "Ctrl-C while decoding: 130, and traceprinter's container is gone" "130 qnx-mac- " \
  "$status ${container:0:8} $(docker ps --filter "name=^/$container\$" --format '{{.Names}}' 2>/dev/null)"

check "no core was kept" "" "$(ls -A "$QNX_MAC_CORE_STORE" 2>/dev/null)"
check "the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null)"

if [[ $failures -gt 0 ]]; then
  echo "trace-tests: $failures check(s) failed"
  exit 1
fi
echo "trace-tests: all checks passed"
