#!/bin/bash
# Checks libexec/qnx-mac/trace-json.pl, the converter qnx-mac trace runs on what traceprinter prints,
# with no QNX: tests/trace/traceprinter.txt is qnx-mac's own text, written by hand in traceprinter's
# format (two CPUs, a mutex hand-off with priority inheritance, a message with its reply, a pulse,
# user events with both forms of string and with numbers, a failed kernel call, an interrupt, lines it
# doesn't know). Checks the trace's slices, flows and names, and the summary.
# The queries are Perl, in single quotes.
# shellcheck disable=SC2016
set -uo pipefail
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests/trace-json"
rm -rf "$out"
mkdir -p "$out"
converter="$root/libexec/qnx-mac/trace-json.pl"
fixture="$root/tests/trace/traceprinter.txt"
failures=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}

# Evaluates a Perl expression with $j, the file's JSON, and @e, its traceEvents; prints the result,
# arrays joined with ",". Usage: query <file> <expression>
query() {
  perl -MJSON::PP -e '
    local $/; open(my $f, "<", $ARGV[0]) or die "cannot read $ARGV[0]\n";
    our $j = JSON::PP->new->utf8->decode(<$f>);
    our @e = ref $j eq "HASH" && $j->{traceEvents} ? @{$j->{traceEvents}} : ();
    sub b { JSON::PP::is_bool($_[0]) ? ($_[0] ? "true" : "false") : defined $_[0] ? $_[0] : "null" }
    my @r = eval $ARGV[1]; die $@ if $@;
    print join(",", map { b($_) } @r);' "$1" "$2" 2>&1
}

# Usage: convert <name> [converter options...]: the trace in $out/<name>.json, the summary in
# $out/<name>.summary.json, the status in $status. Reads $input (default: the fixture).
convert() {
  local name="$1"
  shift
  perl "$converter" --output "$out/$name.json" --summary "$out/$name.summary.json" "$@" "${input:-$fixture}" 2>"$out/$name.err"
  status=$?
}

# The program's trace.
convert probe --pid 8200 --bytes-kev 4096
check "converts the fixture" 0 "$status"
check "no warnings" "" "$(cat "$out/probe.err")"
trace="$out/probe.json"
summary="$out/probe.summary.json"
check "the trace is JSON with traceEvents" yes "$(query "$trace" '@e > 50 ? "yes" : "no"')"
check "the trace's time unit" ms "$(query "$trace" '$j->{displayTimeUnit}')"
check "the trace says its timing is emulated" emulated "$(query "$trace" '$j->{otherData}{timing}')"
check "no temporary file is left" "" "$(cd "$out" && ls ./*.tmp-* 2>/dev/null)"

# Thread states, with their priorities: high-30 waits on the mutex while low-10 runs at its priority.
check "high-30 blocked on the mutex for 769 us" "MUTEX 30:769" \
  "$(query "$trace" 'map { "$_->{name}:$_->{dur}" } grep { $_->{ph} eq "X" && $_->{pid} == 8200 && $_->{tid} == 3 && $_->{name} =~ /^MUTEX/ } @e')"
check "low-10 ran at the inherited priority 30" "RUNNING 30:1025:770" \
  "$(query "$trace" 'map { "$_->{name}:$_->{ts}:$_->{dur}" } grep { $_->{ph} eq "X" && $_->{pid} == 8200 && $_->{tid} == 2 && $_->{name} eq "RUNNING 30" } @e')"
check "a state slice's arguments" "1:30" \
  "$(query "$trace" 'map { "$_->{args}{cpu}:$_->{args}{priority}" } grep { $_->{ph} eq "X" && $_->{tid} == 2 && $_->{pid} == 8200 && $_->{name} eq "RUNNING 30" } @e')"
check "every slice has a duration of zero or more" 0 \
  "$(query "$trace" 'scalar grep { $_->{ph} eq "X" && !(defined $_->{dur} && $_->{dur} >= 0) } @e')"
check "a thread that ended has no slice after it" 0 \
  "$(query "$trace" 'scalar grep { $_->{ph} eq "X" && $_->{pid} == 8200 && $_->{tid} == 3 && $_->{ts} >= 0x710 } @e')"

# The CPUs' tracks: which thread ran on each.
check "the CPUs process" "CPUs" "$(query "$trace" 'map { $_->{args}{name} } grep { $_->{ph} eq "M" && $_->{pid} == 0 && $_->{name} eq "process_name" } @e')"
check "a track per CPU" "CPU 0,CPU 1" \
  "$(query "$trace" 'map { $_->{args}{name} } grep { $_->{ph} eq "M" && $_->{pid} == 0 && $_->{name} eq "thread_name" } @e')"
check "CPU 1 ran low-10, named after it although it named itself later" "probe/low-10:528:1296" \
  "$(query "$trace" 'my $d = 0; my $s; for (grep { $_->{ph} eq "X" && $_->{cat} eq "cpu" && $_->{tid} == 2 && $_->{args}{tid} == 2 && $_->{args}{pid} == 8200 } @e) { $s //= "$_->{name}:$_->{ts}"; $d += $_->{dur} } "$s:$d"')"
check "a CPU track starts with the thread that ran" "procnto-smp-instr/idle_cpu_0" \
  "$(query "$trace" 'map { $_->{name} } grep { $_->{ph} eq "X" && $_->{cat} eq "cpu" && $_->{tid} == 1 && $_->{ts} == 0 } @e')"
check "CPU 0 is idle while main waits for its reply" "" \
  "$(query "$trace" 'map { $_->{name} } grep { $_->{ph} eq "X" && $_->{cat} eq "cpu" && $_->{tid} == 1 && $_->{args}{pid} == 8200 && $_->{args}{tid} == 1 && $_->{ts} < 0x504 && $_->{ts} + $_->{dur} > 0x504 } @e')"

# Names: the program's last one (after exec), and a thread name with spaces.
check "the program's process name, without a pid (Perfetto adds it)" "probe" \
  "$(query "$trace" 'map { $_->{args}{name} } grep { $_->{ph} eq "M" && $_->{name} eq "process_name" && $_->{pid} == 8200 } @e')"
check "the program's process comes first" "-2" \
  "$(query "$trace" 'map { $_->{args}{sort_index} } grep { $_->{ph} eq "M" && $_->{name} eq "process_sort_index" && $_->{pid} == 8200 } @e')"
check "a thread name with a space, and an unnamed reused thread's name" "io-sock main (tid 1):1|thread (tid 2):2" \
  "$(query "$trace" 'join "|", map { "$_->{args}{name}:$_->{args}{tid}" } grep { $_->{ph} eq "M" && $_->{name} eq "thread_name" && $_->{pid} == 300 } @e')"
check "the names come before the events" "yes" \
  "$(query "$trace" 'my ($m) = grep { $e[$_]{name} eq "thread_name" && $e[$_]{pid} == 8200 } 0 .. $#e; my ($x) = grep { $e[$_]{ph} eq "X" } 0 .. $#e; $m < $x ? "yes" : "no"')"
check "the program's threads are named; thread 1's track is the process id's" "low-10:2,high-30:3,server-25:4,main (tid 1):8200,shortlived (tid 3):1000003" \
  "$(query "$trace" 'map { "$_->{args}{name}:$_->{tid}" } sort { $a->{tid} <=> $b->{tid} } grep { $_->{ph} eq "M" && $_->{name} eq "thread_name" && $_->{pid} == 8200 } @e')"

# QNX reuses a thread id once its thread has ended: a later thread with tid 3 has a track of its own.
check "a reused thread id: the later thread's track" "1000003" \
  "$(query "$trace" 'map { $_->{tid} } grep { $_->{ph} eq "M" && $_->{name} eq "thread_name" && $_->{args}{name} =~ /^shortlived/ } @e')"
check "a reused thread id: the later thread's states" "READY 10,RUNNING 10,NANOSLEEP 15,RUNNING 15" \
  "$(query "$trace" 'map { $_->{name} } sort { $a->{ts} <=> $b->{ts} } grep { $_->{ph} eq "X" && $_->{pid} == 8200 && $_->{tid} == 1000003 } @e')"
check "a reused thread id: the CPU's slice names the later thread" "probe/shortlived,probe/shortlived" \
  "$(query "$trace" 'map { $_->{name} } grep { $_->{ph} eq "X" && $_->{cat} eq "cpu" && $_->{args}{pid} == 8200 && $_->{args}{tid} == 3 && $_->{ts} > 0x712 } @e')"

# The loader of the program's exec: a process QNX names nowhere, named after the program, whose
# thread and CPU time end where the process does.
check "the exec loader is named after the program" "exec of probe" \
  "$(query "$trace" 'map { $_->{args}{name} } grep { $_->{ph} eq "M" && $_->{name} eq "process_name" && $_->{pid} == 8201 } @e')"
check "the exec loader's states end with it" "READY 10:289:1|RUNNING 10:290:19" \
  "$(query "$trace" 'join "|", map { "$_->{name}:$_->{ts}:$_->{dur}" } grep { $_->{ph} eq "X" && $_->{pid} == 8201 } @e')"
check "the exec loader's time on CPU 1 ends with it" "exec of probe/tid 1:290:19" \
  "$(query "$trace" 'map { "$_->{name}:$_->{ts}:$_->{dur}" } grep { $_->{ph} eq "X" && $_->{cat} eq "cpu" && $_->{args}{pid} == 8201 } @e')"

# Messages: a flow from the sender to the receiver, and from the replier back to the sender.
check "the message's flow" "s:8200:8200:1281,f:300:300:1286" \
  "$(query "$trace" 'map { "$_->{ph}:$_->{pid}:$_->{tid}:$_->{ts}" } grep { $_->{ph} =~ /^[sf]$/ && $_->{name} eq "message" } @e')"
check "the reply's flow" "s:300:300:1409,f:8200:8200:1409" \
  "$(query "$trace" 'map { "$_->{ph}:$_->{pid}:$_->{tid}:$_->{ts}" } grep { $_->{ph} =~ /^[sf]$/ && $_->{name} eq "reply" } @e')"
check "the flow's end binds to the enclosing slice" "e,e" "$(query "$trace" 'map { $_->{bp} } grep { $_->{ph} eq "f" } @e')"
# An rcvid is unique only within its server: here procnto (pid 1) and the program's server-25 are
# given the same one at once (the second sender is io-sock's thread 2, on the track of its second
# creation), and each receive ends its own sender's flow. A send whose receive comes after the trace
# stopped, as the shell's last one to procnto does in a real trace, gets no flow rather than a start
# with no end. REC_MESSAGE's pid is the receiver's own, as in every receive of real traces.
{ cat "$fixture"
  printf 'E 1810 0 THREAD|THRUNNING| pid:8200 tid:1 priority:10 policy:2\n'
  printf 'E 1811 0 COMM|SND_MESSAGE| rcvid:0x00000011 pid:1\n'
  printf 'E 1812 1 THREAD|THRUNNING| pid:300 tid:2 priority:21 policy:2\n'
  printf 'E 1812 1 COMM|SND_MESSAGE| rcvid:0x00000011 pid:8200\n'
  printf 'E 1813 0 THREAD|THRUNNING| pid:1 tid:1 priority:10 policy:1\n'
  printf 'E 1813 0 COMM|REC_MESSAGE| rcvid:0x00000011 pid:1\n'
  printf 'E 1814 1 THREAD|THRUNNING| pid:8200 tid:4 priority:25 policy:1\n'
  printf 'E 1814 1 COMM|REC_MESSAGE| rcvid:0x00000011 pid:8200\n'
  printf 'E 1820 0 THREAD|THRUNNING| pid:8200 tid:1 priority:10 policy:2\n'
  printf 'E 1821 0 COMM|SND_MESSAGE| rcvid:0x00000012 pid:1\n'; } > "$out/flows.txt"
input="$out/flows.txt" convert flows --pid 8200
check "flows: each receive ends its own server's message, and a send never received has none" \
  "8200:8200:1281>300:300:1286 8200:8200:2065>1:1:2067 300:1000002:2066>8200:4:2068 unmatched:0" \
  "$(query "$out/flows.json" 'my %f; for (grep { $_->{ph} =~ /^[sf]$/ && $_->{name} eq "message" } @e) { $f{$_->{id}}{$_->{ph}} = "$_->{pid}:$_->{tid}:$_->{ts}" } join(" ", map { "$_->{s}>$_->{f}" } sort { (split /:/, $a->{s})[2] <=> (split /:/, $b->{s})[2] } grep { $_->{s} && $_->{f} } values %f) . " unmatched:" . scalar(grep { !$_->{s} || !$_->{f} } values %f)')"
check "flows: the sends are still on the senders' tracks" "2065 2066 2081" \
  "$(query "$out/flows.json" 'join " ", map { $_->{ts} } grep { $_->{ph} eq "i" && $_->{name} eq "send" && $_->{ts} > 2000 } @e')"

# Instants: the pulse, the interrupt, user events, kernel calls and the failed one.
check "the pulse received by server-25" "rec_pulse:8200:4" \
  "$(query "$trace" 'map { "$_->{name}:$_->{pid}:$_->{tid}" } grep { $_->{ph} eq "i" && $_->{name} eq "rec_pulse" } @e')"
check "the timer's pulse sent, on the thread that ran" "snd_pulse_exe:8200:8200" \
  "$(query "$trace" 'map { "$_->{name}:$_->{pid}:$_->{tid}" } grep { $_->{ph} eq "i" && $_->{name} eq "snd_pulse_exe" } @e')"
check "the interrupt, on CPU 0's track" "interrupt 27:0:1" \
  "$(query "$trace" 'map { "$_->{name}:$_->{pid}:$_->{tid}" } grep { $_->{ph} eq "i" && $_->{cat} eq "interrupt" } @e')"
check "user events with their strings or numbers" "user 0: probe: start|user 1: low: has the lock|user 2: low: releasing|user 3: 7, 42" \
  "$(query "$trace" 'join "|", map { $_->{name} } grep { $_->{cat} eq "user" } @e')"
check "kernel calls on the thread that made them" "THREAD_CREATE:8200:8200,SYNC_MUTEX_LOCK:8200:2,SYNC_MUTEX_LOCK:8200:3" \
  "$(query "$trace" 'my @k = map { "$_->{name}:$_->{pid}:$_->{tid}" } grep { $_->{cat} eq "kernel" } @e; @k[0..2]')"
check "a failed kernel call" "CONNECT_ATTACH failed: errno 3:8200:8200" \
  "$(query "$trace" 'map { "$_->{name}:$_->{pid}:$_->{tid}" } grep { $_->{cat} eq "kernel" && $_->{name} =~ /failed/ } @e')"
check "kernel calls, and an exit instant only for the failed one" 10 "$(query "$trace" 'scalar grep { $_->{cat} eq "kernel" } @e')"

# The summary.
check "summary: events" "$(grep -c '^E ' "$fixture")" "$(query "$summary" '$j->{events}')"
check "summary: seconds, CPUs, cycles per second" "0.002048 2 1000000" \
  "$(query "$summary" '"$j->{seconds} $j->{cpus} $j->{cycles_per_second}"')"
check "summary: mode, timing, classes" "wide emulated true true" \
  "$(query "$summary" 'join " ", map { b($j->{$_}) } qw(mode timing kernel_calls interrupts)')"
check "summary: lines not understood are counted" 2 "$(query "$summary" '$j->{unparsed_lines}')"
check "summary: path, kev_path, bytes, truncated, error" "$trace null 4096 false null" \
  "$(query "$summary" 'join " ", map { b($j->{$_}) } qw(path kev_path bytes_kev truncated error)')"
check "summary: the process" "8200 probe 1 1" \
  "$(query "$summary" 'my $p = $j->{process}; "$p->{pid} $p->{name} $p->{messages_sent} $p->{pulses_received}"')"
check "summary: no processes list with a program" null "$(query "$summary" 'b($j->{processes})')"
check "a reused thread id: the earlier thread's state ends where the later one starts" "RECEIVE 21:3:1933|RECEIVE 21:1936:112" \
  "$(query "$trace" 'join "|", map { "$_->{name}:$_->{ts}:$_->{dur}" } sort { $a->{ts} <=> $b->{ts} } grep { $_->{ph} eq "X" && $_->{pid} == 300 && $_->{tid} % 1000000 == 2 } @e')"
check "summary: threads" "1 main,2 low-10,3 high-30,3 shortlived,4 server-25" \
  "$(query "$summary" 'map { "$_->{tid} $_->{name}" } @{$j->{process}{threads}}')"
check "summary: priorities seen, with inheritance" "10,30" \
  "$(query "$summary" 'my ($t) = grep { $_->{tid} == 2 } @{$j->{process}{threads}}; @{$t->{priorities}}')"
check "summary: time in each state" "READY=1.5e-05 RUNNING=0.001296" \
  "$(query "$summary" 'my ($t) = grep { $_->{tid} == 2 } @{$j->{process}{threads}}; join " ", map { "$_=$t->{seconds}{$_}" } sort keys %{$t->{seconds}}')"
check "summary: a reused thread id: each thread's own priorities and times" "30:MUTEX=0.000769 READY=5e-06 RUNNING=0.000265|10,15:NANOSLEEP=5.8e-05 READY=1e-06 RUNNING=1.8e-05" \
  "$(query "$summary" 'join "|", map { my $t = $_; join(",", @{$t->{priorities}}) . ":" . join(" ", map { "$_=$t->{seconds}{$_}" } sort keys %{$t->{seconds}}) } grep { $_->{tid} == 3 } @{$j->{process}{threads}}')"
check "summary: longest blocked, a mutex" "MUTEX 0.000769" \
  "$(query "$summary" 'my ($t) = grep { $_->{tid} == 3 } @{$j->{process}{threads}}; "$t->{longest_blocked}{state} $t->{longest_blocked}{seconds}"')"
check "summary: longest blocked, READY when that is longest" "READY 0.000257" \
  "$(query "$summary" 'my ($t) = grep { $_->{tid} == 1 } @{$j->{process}{threads}}; "$t->{longest_blocked}{state} $t->{longest_blocked}{seconds}"')"
check "summary: a state still open at the end counts" "RECEIVE=0.001442" \
  "$(query "$summary" 'my ($t) = grep { $_->{tid} == 4 } @{$j->{process}{threads}}; join " ", map { "$_=$t->{seconds}{$_}" } grep { $_ eq "RECEIVE" } keys %{$t->{seconds}}')"
check "summary: user events" "0 8200 1 0.000336 probe: start|1 8200 2 0.000546 low: has the lock|2 8200 2 0.001792 low: releasing|3 8200 3 0.001799 null" \
  "$(query "$summary" 'join "|", map { "$_->{code} $_->{pid} $_->{tid} $_->{seconds} " . b($_->{text}) } @{$j->{user_events}}')"
check "summary: a user event's numbers" "7,42" "$(query "$summary" '@{$j->{user_events}[3]{values}}')"
check "summary: a string event keeps its words as numbers too" "1651470960,1931491941,1953653108" "$(query "$summary" '@{$j->{user_events}[0]{values}}')"
check "summary: no user events omitted" 0 "$(query "$summary" '$j->{user_events_omitted}')"
check "summary: the trace file's size, and no warning" "$(wc -c < "$trace" | tr -d ' ') null" "$(query "$summary" '"$j->{bytes_json} " . b($j->{warning})')"

# A trace file larger than about 500 MB (here, 10 KB) gets a warning: Perfetto may struggle.
QNX_MAC_TRACE_LARGE_BYTES=10000 convert large --pid 8200
check "a large trace: a warning" yes \
  "$(query "$out/large.summary.json" '$j->{warning} =~ /^the trace is 0\.0 GB of JSON: Perfetto may be slow to open it, or fail/ ? "yes" : "no: " . b($j->{warning})')"

# A trace whose recording stopped before the program ended, and why.
convert early --pid 8200 --cut-by max_mb
check "stopped early: truncated, by --max-mb" "true max_mb null" \
  "$(query "$out/early.summary.json" 'join " ", map { b($j->{$_}) } qw(truncated truncated_by tracelogger_error)')"
convert failed --pid 8200 --cut-by tracelogger --tracelogger-error "tracelogger stopped with status 255: out of memory"
check "stopped early by tracelogger's error: says it" "true tracelogger tracelogger stopped with status 255: out of memory" \
  "$(query "$out/failed.summary.json" 'join " ", map { b($j->{$_}) } qw(truncated truncated_by tracelogger_error)')"
convert bad-reason --pid 8200 --cut-by whatever
check "an unknown reason is a usage error" 2 "$status"
check "not cut: no reason" "false null" "$(query "$summary" 'b($j->{truncated}) . " " . b($j->{truncated_by})')"
# A ring trace keeps the newest events: it is cut if the program's start isn't in it.
convert ring --pid 8200 --ring
check "ring, with the program's start: not truncated" "false null" "$(query "$out/ring.summary.json" 'b($j->{truncated}) . " " . b($j->{truncated_by})')"
grep -v 'PROCCREATE.*pid:8200' "$fixture" > "$out/ring-cut.txt"
input="$out/ring-cut.txt" convert ring-cut --pid 8200 --ring
check "ring, without the program's start: truncated by the ring" "true ring" "$(query "$out/ring-cut.summary.json" 'b($j->{truncated}) . " " . b($j->{truncated_by})')"
# A ring stopped by --seconds: it has the program's start; the end is what is missing.
input="$out/ring-cut.txt" convert ring-seconds --pid 8200 --ring --cut-by seconds
check "ring stopped by --seconds: truncated by seconds" "true seconds" "$(query "$out/ring-seconds.summary.json" 'b($j->{truncated}) . " " . b($j->{truncated_by})')"
# Whether tracelogger stopped by itself first is the trace's to say: the program's end (its
# PROCDESTROY) is missing. The fixture has the loader's end (8201), not the program's.
convert unended --pid 8200 --cut-if-unended seconds
check "the program's end missing: cut, for the reason given" "true seconds" "$(query "$out/unended.summary.json" 'b($j->{truncated}) . " " . b($j->{truncated_by})')"
{ cat "$fixture"; echo 'E 1800 0 PROCESS|PROCDESTROY| ppid:77 pid:8200'; } > "$out/ended.txt"
input="$out/ended.txt" convert ended --pid 8200 --cut-if-unended max_mb
check "the program's end in the trace: not cut" "false null" "$(query "$out/ended.summary.json" 'b($j->{truncated}) . " " . b($j->{truncated_by})')"
# In a ring: the end missing outranks the start missing; with the end there, the ring's rule decides.
input="$out/ring-cut.txt" convert ring-unended --pid 8200 --ring --cut-if-unended seconds
check "ring, the program's start and end missing: cut by seconds" "true seconds" "$(query "$out/ring-unended.summary.json" 'b($j->{truncated}) . " " . b($j->{truncated_by})')"
grep -v 'PROCCREATE.*pid:8200' "$out/ended.txt" > "$out/ring-ended.txt"
input="$out/ring-ended.txt" convert ring-ended --pid 8200 --ring --cut-if-unended seconds
check "ring, the program's end there and its start missing: cut by the ring" "true ring" "$(query "$out/ring-ended.summary.json" 'b($j->{truncated}) . " " . b($j->{truncated_by})')"
convert unended-bad --pid 8200 --cut-if-unended tracelogger
check "--cut-if-unended takes only a reason tracelogger stops for by itself" 2 "$status"
# After a timeout, which stops tracelogger before the program, the program's end is never in the
# trace: it was cut by --seconds if it lasted between the two bounds vm-run.pl gives (about --seconds,
# and well short of the time the program had). The fixture lasts 0.002 s (cycles are hexadecimal).
span() {  # Usage: span <name> <options...>: the summary's truncated and truncated_by
  convert "$@"
  query "$out/$1.summary.json" 'b($j->{truncated}) . " " . b($j->{truncated_by})'
}
check "a timeout, the trace within --seconds-span: cut by seconds" "true seconds" "$(span within --pid 8200 --seconds-span 0:1)"
check "a timeout, the trace shorter than --seconds-span: no claim" "false null" "$(span short --pid 8200 --seconds-span 0.5:4)"
check "a timeout, the trace as long as --seconds-span's end: no claim" "false null" "$(span long --pid 8200 --seconds-span 0:0.002)"
check "a timeout, a ring with the program's start: cut by seconds" "true seconds" "$(span ring-span --pid 8200 --ring --seconds-span 0:1)"
check "a timeout, a ring without the program's start: cut by the ring" "true ring" "$(input="$out/ring-cut.txt" span ring-cut-span --pid 8200 --ring --seconds-span 0:1)"
check "a timeout, without --pid: no claim" "false null" "$(span no-pid --seconds-span 0:1)"
convert span-bad --pid 8200 --seconds-span 2
check "--seconds-span takes <min>:<max>" 2 "$status"

# A system-wide trace: the busiest processes, the kernel's idle threads not counted.
convert system --kev-path /tmp/x.kev
check "system: converts" 0 "$status"
check "system: no process" null "$(query "$out/system.summary.json" 'b($j->{process})')"
check "system: the busiest processes" "8200 probe 0.002935,300 io-sock 0.000129,8201 exec of probe 1.9e-05" \
  "$(query "$out/system.summary.json" 'map { "$_->{pid} $_->{name} $_->{running_seconds}" } @{$j->{processes}}')"
check "system: only threads that ran" "1,2,3,3,4" \
  "$(query "$out/system.summary.json" 'map { $_->{tid} } @{$j->{processes}[0]{threads}}')"
check "system: kev_path" /tmp/x.kev "$(query "$out/system.summary.json" '$j->{kev_path}')"
check "system: the program isn't put first" "" \
  "$(query "$out/system.json" 'map { $_->{pid} } grep { $_->{ph} eq "M" && $_->{name} eq "process_sort_index" && $_->{pid} } @e')"

# Fast events (no -w): no priorities in the states.
sed -e 's/ priority:[0-9]* policy:[0-9]*//' -e 's/tracelogger -w -c/tracelogger -c/' "$fixture" > "$out/fast.txt"
input="$out/fast.txt" convert fast --pid 8200
check "fast: mode" fast "$(query "$out/fast.summary.json" '$j->{mode}')"
check "fast: states without priorities" "MUTEX" \
  "$(query "$out/fast.json" 'map { $_->{name} } grep { $_->{ph} eq "X" && $_->{pid} == 8200 && $_->{tid} == 3 && $_->{name} =~ /^MUTEX/ } @e')"
check "fast: no priorities seen" "" \
  "$(query "$out/fast.summary.json" 'my ($t) = grep { $_->{tid} == 2 } @{$j->{process}{threads}}; @{$t->{priorities}}')"

# Kernel calls and interrupts left out by tracelogger (-F1 -F2).
sed 's/tracelogger -w -c/tracelogger -w -c -F1 -F 2/' "$fixture" > "$out/filtered.txt"
input="$out/filtered.txt" convert filtered --pid 8200
check "filtered: classes off" "false false" \
  "$(query "$out/filtered.summary.json" 'join " ", map { b($j->{$_}) } qw(kernel_calls interrupts)')"

# Anything a program logs stays valid JSON: invalid UTF-8, quotes, control characters. The text comes
# from the words, which traceprinter prints after the string: "bad \377 "x" and "café".
{ cat "$fixture"; printf 'E 1801 0 USREVENT|EVENT:9| STR:"bad \377 "x", d0:0x20646162 d1:0x782220ff d2:0x00000000 d3:0x00000000\n'
  printf 'E 1802 0 USREVENT|EVENT:10|, d0:0xc3666163 d1:0x000000a9\n'; } > "$out/bytes.txt"
input="$out/bytes.txt" convert bytes --pid 8200
check "invalid bytes: converts" 0 "$status"
check "invalid bytes: the trace is valid JSON" yes "$(query "$out/bytes.json" '@e ? "yes" : "no"')"
check "invalid bytes: the summary is valid JSON" 6 "$(query "$out/bytes.summary.json" 'scalar @{$j->{user_events}}')"
check "invalid bytes: a byte that isn't UTF-8 becomes U+FFFD, a quote and UTF-8 stay" "65533 34 233" \
  "$(query "$out/bytes.summary.json" 'my ($bad, $ok) = map { $_->{text} } @{$j->{user_events}}[4, 5]; ord(substr($bad, 4, 1)) . " " . ord(substr($bad, 6, 1)) . " " . ord(substr($ok, 3, 1))')"

# Strings as traceprinter prints them: quotes unescaped in STR, no STR for UTF-8, a tab or a newline,
# a string that looks like the event's own fields, and a thread named like fields.
{ cat "$fixture"
  printf 'E 1801 0 USREVENT|EVENT:20| STR:"say "hi" now", d0:0x20796173 d1:0x22696822 d2:0x776f6e20 d3:0x00000000\n'
  printf 'E 1802 0 USREVENT|EVENT:21|, d0:0x0a620961 d1:0x00000063\n'
  printf 'E 1803 0 USREVENT|EVENT:22| STR:"x" pid:5 tid:9 d0:0x1", d0:0x70202278 d1:0x353a6469 d2:0x64697420 d3:0x6420393a d4:0x78303a30 d5:0x00000031\n'
  printf 'E 1804 0 USREVENT|EVENT:23|, d0:0x00016162 d1:0x00000000\n'
  printf 'E 1805 0 PROCESS|PROCTHREAD_NAME| pid:8200 tid:4 name:evil pid:1 tid:1\n'; } > "$out/strings.txt"
input="$out/strings.txt" convert strings --pid 8200
check "strings: quotes, a tab and a newline, a field-like string; a control character isn't text" \
  '["say \"hi\" now","a\tb\nc","x\" pid:5 tid:9 d0:0x1",null]' \
  "$(query "$out/strings.summary.json" 'JSON::PP->new->encode([map { $_->{text} } @{$j->{user_events}}[4 .. 7]])')"
check "strings: a field-like string adds no fields to the event" "d0 d1 d2 d3 d4 d5 text" \
  "$(query "$out/strings.json" 'map { join " ", sort keys %{$_->{args}} } grep { $_->{cat} eq "user" && $_->{name} =~ /^user 22:/ } @e')"
check "strings: a thread named like fields names itself, not pid 1's thread 1" "evil pid:1 tid:1|idle_cpu_0" \
  "$(query "$out/strings.json" 'join "|", map { $_->{args}{name} } grep { $_->{ph} eq "M" && $_->{name} eq "thread_name" && (($_->{pid} == 8200 && $_->{tid} == 4) || ($_->{pid} == 1 && $_->{tid} == 1)) } sort { $b->{pid} <=> $a->{pid} } @e')"
check "strings: the trace is valid JSON" yes "$(query "$out/strings.json" '@e ? "yes" : "no"')"

# Numbers (trace_logi) whose bytes include something after their first zero aren't text. A number
# whose bytes are printable and followed by zeros (65, 0) reads as text, "A", as a string would: the
# values say which it was.
{ cat "$fixture"; printf 'E 1801 0 USREVENT|EVENT:6|, d0:0x00000041 d1:0x00000000\n'
  printf 'E 1802 0 USREVENT|EVENT:6| STR:"", d0:0x00000000 d1:0x00000005\n'; } > "$out/numbers.txt"
input="$out/numbers.txt" convert numbers --pid 8200
check "numbers: text only when they read as a string" "A:65,0|null:0,5" \
  "$(query "$out/numbers.summary.json" 'join "|", map { b($_->{text}) . ":" . join(",", @{$_->{values}}) } @{$j->{user_events}}[4, 5]')"
check "numbers: named with their text or their values" "user 6: A|user 6: 0, 5" \
  "$(query "$out/numbers.json" 'join "|", map { $_->{name} } grep { $_->{cat} eq "user" && $_->{ts} > 0x800 } @e')"

# More than 200 user events: the first 200 are kept, the rest counted.
{ cat "$fixture"; for i in $(seq 1 205); do printf 'E %x 0 USREVENT|EVENT:5| STR:"tick %d"\n' $((0x1800 + i)) "$i"; done; } > "$out/many.txt"
input="$out/many.txt" convert many --pid 8200
check "many user events: 200 kept" "200 9" \
  "$(query "$out/many.summary.json" 'scalar(@{$j->{user_events}}) . " $j->{user_events_omitted}"')"
check "many user events: all in the trace" 209 "$(query "$out/many.json" 'scalar grep { $_->{cat} eq "user" } @e')"

# What isn't traceprinter's output fails, with a message, and leaves an earlier trace as it was.
echo "previous" > "$out/kept.json"
printf 'not a trace\n' > "$out/garbage.txt"
input="$out/garbage.txt" convert kept
check "not traceprinter's output: exit 1" 1 "$status"
check "not traceprinter's output: says why" yes "$(grep -q 'no TRACE_CYCLES_PER_SEC' "$out/kept.err" && echo yes || echo no)"
check "not traceprinter's output: the earlier file is kept" previous "$(cat "$out/kept.json")"
sed '/^E /d' "$fixture" > "$out/header-only.txt"
input="$out/header-only.txt" convert empty
check "a header with no events: exit 1" 1 "$status"
check "a header with no events: says why" yes "$(grep -q 'no events' "$out/empty.err" && echo yes || echo no)"
check "a header with no events: no trace written" "" "$(cd "$out" && ls empty.json ./*.tmp-* 2>/dev/null)"

if [[ $failures -gt 0 ]]; then
  echo "trace-json: $failures check(s) failed"
  exit 1
fi
echo "trace-json: all checks passed"
