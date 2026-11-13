#!/usr/bin/perl
# Converts what the SDP's traceprinter prints for a QNX kernel event trace (.kev) into the Chrome
# Trace Event Format (JSON), which ui.perfetto.dev and chrome://tracing open, and writes a summary of
# it for qnx-mac trace --json. It reads only traceprinter's documented text, never the .kev file.
#
# Usage: trace-json.pl [options] <traceprinter output>
#   --output <file>      The trace to write (required). Written next to it first, then renamed.
#   --summary <file>     Where to write the summary, the JSON result's "trace" object (default:
#                        standard output)
#   --pid <n>            The traced program's process id on QNX: the summary describes its process.
#                        Without it, the summary lists the ten busiest processes
#   --path <path>        The trace's path as the summary gives it (default: --output's)
#   --kev-path <path>    The raw .kev file that was kept, if any
#   --bytes-kev <n>      The .kev file's size
#   --stopped-early      tracelogger stopped before the program ended (--max-mb or --seconds)
#   --ring               The trace was recorded in ring mode: it is cut if the program's start is
#                        missing from it
# Exits 0, or 1 with a message on standard error when nothing could be converted.
#
# traceprinter is run with -n (an event on one line) and -p 'E %c %C %Z|%z|', so each event line is
#   E <64-bit cycle count, hex> <CPU> <class>|<event>| <name:value parameters>
# and the header before them has TRACE_CYCLES_PER_SEC::, TRACE_CPU_NUM:: and the tracelogger
# command line. A line that is neither is counted in the summary's unparsed_lines rather than
# failing, so that a newer traceprinter degrades instead of breaking.
#
# What the trace holds:
# - a track per thread, named after its thread, in a process named after its program, with one
#   slice per thread state (RUNNING, READY, MUTEX, REPLY, RECEIVE, ...), named with the thread's
#   priority in wide mode: "RUNNING 30";
# - a "CPUs" process with a track per CPU showing which thread ran;
# - flow arrows from a message's sender to its receiver, and from the reply back to the sender;
# - instants for pulses, signals, interrupts, user events (with their string), kernel calls and
#   kernel calls that failed.
# An event with no pid and tid of its own (a kernel call, a message sent) belongs to the thread that
# last started RUNNING on its CPU.
use strict;
use warnings;
no warnings 'portable';    # 64-bit cycle counts in hex
use File::Basename ();
use lib File::Basename::dirname(__FILE__);
use Cwd ();
use Encode ();
use Getopt::Long ();
use JSON::PP ();
use RunResult qw(json_string);

# A signal ends it through exit, so that the END block removes the half-written trace.
$SIG{$_} = sub { exit 1 } for qw(INT TERM HUP);

# Ends with status 1 and a message: nothing could be converted.
sub fail { print STDERR $_[0]; exit 1 }

my %opt;
Getopt::Long::GetOptions(\%opt, 'output=s', 'summary=s', 'pid=i', 'path=s', 'kev-path=s', 'bytes-kev=i',
    'stopped-early', 'ring') && @ARGV == 1 && defined $opt{output}
    or do { print STDERR "usage: trace-json.pl --output <file> [--summary <file>] [--pid <n>] [options] <traceprinter output>\n"; exit 2 };
my $input = $ARGV[0];

my $CPU_PID = 0;            # QNX process ids start at 1, so 0 is free for the CPU tracks.
my $USER_EVENTS_KEPT = 200; # user events in the summary
my $BUSIEST = 10;           # processes in a summary without a program

# ------------------------------------------------------------------------------------------- parsing

# The parts of an event line, or nothing if it isn't one.
sub event_line {
    return $_[0] =~ /^E ([0-9a-fA-F]+) (\d+) ([A-Z_0-9]+)\|([^|]*)\|\s*(.*?)\s*$/ ? ($1, $2, $3, $4, $5) : ();
}

# An event's name:value parameters. A value is a quoted string or runs to the next space or comma.
sub params {
    my ($text) = @_;
    my %p;
    while ($text =~ /([\w\[\]>()-]+):("(?:[^"\\]|\\.)*"|[^\s,]+)/g) {
        my ($k, $v) = ($1, $2);
        $v =~ s/^"(.*)"$/$1/s;
        $p{$k} = $v;
    }
    return \%p;
}

# The name of a PROCCREATE_NAME or PROCTHREAD_NAME event, which runs to the end of the line: thread
# names hold spaces ("io-sock main").
sub name_param { return $_[0] =~ /\bname:(.*\S)/ ? $1 : undef }

# A user event's string: traceprinter shows STR:"..." unless the string fills its words exactly, with
# no room for the terminating zero; then only the words d0, d1, ... hold it, little-endian, with no
# zero byte. An event of numbers (trace_logi) looks the same to traceprinter, so a pair of numbers
# whose bytes happen to be printable reads as text too: the summary keeps the numbers as well. Returns
# undef for an event that doesn't hold text.
sub user_string {
    my ($p) = @_;
    return length $p->{STR} ? $p->{STR} : undef if defined $p->{STR};
    my $s = '';
    for (my $i = 0; defined $p->{"d$i"}; $i++) {
        return undef unless $p->{"d$i"} =~ /^0x[0-9a-fA-F]{1,8}$/;
        $s .= pack 'V', hex $p->{"d$i"};
    }
    return $s ne '' && $s =~ /^[[:print:]]+$/ ? $s : undef;
}

# A user event's words as numbers.
sub user_values {
    my ($p) = @_;
    my @v;
    for (my $i = 0; defined $p->{"d$i"} && $p->{"d$i"} =~ /^0x[0-9a-fA-F]+$/; $i++) { push @v, hex $p->{"d$i"} }
    return \@v;
}

# The first pass: the header, and the final name of every process and thread, so that tracks and the
# CPU slices written before a thread named itself still carry its name.
my ($cps, $cpu_count, $logger_args, %proc_name, %thread_name, %created);
open(my $in, '<', $input) or fail("trace-json: can't read $input: $!\n");
while (my $line = <$in>) {
    if ($line =~ /^E /) {
        next unless $line =~ /\|PROC/;
        my ($ts, $cpu, $class, $event, $rest) = event_line($line) or next;
        next unless $class eq 'PROCESS';
        my $p = params($rest);
        if ($event =~ /^PROCCREATE/ && defined $p->{pid}) {
            $created{$p->{pid}} = 1;
            my $name = name_param($rest);
            $proc_name{$p->{pid}} = $name if defined $name;
        } elsif ($event eq 'PROCTHREAD_NAME' && defined $p->{pid} && defined $p->{tid}) {
            my $name = name_param($rest);
            $thread_name{"$p->{pid}:$p->{tid}"} = $name if defined $name;
        }
        next;
    }
    if ($line =~ /^\s*(\w+)::\s?(.*?)\s*$/) {
        my ($key, $value) = ($1, $2);
        $cps = $value + 0 if $key eq 'TRACE_CYCLES_PER_SEC' && $value =~ /^\d+$/ && $value > 0;
        $cpu_count = $value + 0 if $key eq 'TRACE_CPU_NUM' && $value =~ /^\d+$/;
        $logger_args = $value if $key eq 'TRACE_TRACELOGGER_ARGS';
    }
}
fail("trace-json: no TRACE_CYCLES_PER_SEC in traceprinter's header: is $input traceprinter's output?\n") unless $cps;

# The program as a process name: the last part of its path.
sub short_name {
    my ($pid) = @_;
    my $name = $proc_name{$pid};
    return undef unless defined $name;
    $name =~ s{.*/}{};
    return $name;
}

sub label {
    my ($pid, $tid) = @_;
    return (short_name($pid) // "pid $pid") . '/' . ($thread_name{"$pid:$tid"} // "tid $tid");
}

my @logger_words = split ' ', $logger_args // '';
my $mode = (grep { $_ eq '-w' || /^-\w*w/ } @logger_words) ? 'wide' : 'fast';
my %filtered;
for my $i (0 .. $#logger_words) {
    $filtered{$1} = 1 if $logger_words[$i] =~ /^-F(\d)$/;
    $filtered{$logger_words[$i + 1]} = 1 if $logger_words[$i] eq '-F' && defined $logger_words[$i + 1];
}

# ------------------------------------------------------------------------------------------- writing

my $tmp = "$opt{output}.tmp-$$";
open(my $out, '>', $tmp) or fail("trace-json: can't write $tmp: $!\n");
print $out "{\"displayTimeUnit\":\"ms\",\"traceEvents\":[\n";
END { unlink $tmp if defined $tmp && -e $tmp }
my $first_written = 1;
sub emit {
    print $out ($first_written ? '' : ",\n"), $_[0];
    $first_written = 0;
}

my ($first, $last);
sub us { return sprintf '%.3f', ($_[0] - $first) * 1e6 / $cps }
sub seconds_between { my $d = ($_[1] - $_[0]) / $cps; return $d < 0 ? 0 : $d }

# An object's members, from pairs whose values are numbers (n:) or strings.
sub args_json {
    my ($p) = @_;
    return '{' . join(',', map { json_string($_) . ':' . json_string($p->{$_}) } sort keys %$p) . '}';
}

sub slice {
    my ($pid, $tid, $start, $end, $name, $cat, $args) = @_;
    my $dur = sprintf '%.3f', ($end - $start) * 1e6 / $cps;
    $dur = '0.000' if $dur < 0;
    emit(sprintf '{"ph":"X","pid":%d,"tid":%d,"ts":%s,"dur":%s,"name":%s,"cat":"%s","args":%s}',
        $pid, $tid, us($start), $dur, json_string($name), $cat, $args);
}

sub instant {
    my ($pid, $tid, $ts, $name, $cat, $args) = @_;
    emit(sprintf '{"ph":"i","s":"t","pid":%d,"tid":%d,"ts":%s,"name":%s,"cat":"%s","args":%s}',
        $pid, $tid, us($ts), json_string($name), $cat, $args);
}

sub flow {
    my ($phase, $id, $pid, $tid, $ts, $name) = @_;
    emit(sprintf '{"ph":"%s",%s"id":%d,"pid":%d,"tid":%d,"ts":%s,"name":"%s","cat":"ipc"}',
        $phase, $phase eq 'f' ? '"bp":"e",' : '', $id, $pid, $tid, us($ts), $name);
}

# ---------------------------------------------------------------------------------------- the summary

# Per thread, "pid:tid": time in each state, the priorities seen, the longest slice that wasn't RUNNING.
my (%state_time, %priorities, %longest, %messages_sent, %pulses_received);
my (@user_events, $user_events_omitted);
$user_events_omitted = 0;

# ------------------------------------------------------------------------------------- the second pass

my (%state, %oncpu, %running, %flow, %cpus);
my ($flows, $events, $unparsed) = (0, 0, 0);

sub close_state {
    my ($key, $ts) = @_;
    my $s = delete $state{$key} or return;
    my ($pid, $tid) = split /:/, $key;
    slice($pid, $tid, $s->{start}, $ts, $s->{name}, 'state', $s->{args});
    my $seconds = seconds_between($s->{start}, $ts);
    $state_time{$key}{$s->{state}} += $seconds;
    if ($s->{state} ne 'RUNNING' && (!$longest{$key} || $seconds > $longest{$key}[1])) {
        $longest{$key} = [$s->{state}, $seconds];
    }
}

sub close_cpu {
    my ($cpu, $ts) = @_;
    my $s = delete $oncpu{$cpu} or return;
    slice($CPU_PID, $cpu + 1, $s->{start}, $ts, label($s->{pid}, $s->{tid}), 'cpu',
        sprintf('{"pid":%d,"tid":%d}', $s->{pid}, $s->{tid}));
}

# The thread running on a CPU, which is the one an event without a pid and tid belongs to; the CPU's
# own track before any thread ran on it.
sub current { my $r = $running{$_[0]}; return $r ? @$r : ($CPU_PID, $_[0] + 1) }

seek($in, 0, 0) or fail("trace-json: can't read $input again: $!\n");
my $header_done = 0;
while (my $line = <$in>) {
    my ($hex, $cpu, $class, $event, $rest) = event_line($line);
    if (!defined $hex) {
        # The header and the blank lines traceprinter writes are expected; anything else isn't.
        next if $line =~ /^\s*$/ || $line =~ /^\s*\w+::/ || $line =~ /^\s*--.*--\s*$/
            || $line =~ /^TRACE(?:PRINTER|PARSER)\b/;
        $unparsed++;
        next;
    }
    my $ts = hex $hex;
    $cpu += 0;
    $first //= $ts;
    $last = $ts if !defined $last || $ts > $last;
    $events++;
    $cpus{$cpu} = 1;

    if ($class eq 'THREAD') {
        my $p = params($rest);
        if (!defined $p->{pid} || !defined $p->{tid} || $event !~ /^TH([A-Z_]+)$/) { $unparsed++; next }
        my $st = $1;
        my $key = "$p->{pid}:$p->{tid}";
        next if $st eq 'CREATE';
        close_state($key, $ts);
        # A thread that stopped running, or runs elsewhere now, leaves the CPU it was on; the next
        # RUNNING there says who took it.
        for my $c (keys %running) {
            next unless $running{$c}[0] == $p->{pid} && $running{$c}[1] == $p->{tid};
            close_cpu($c, $ts);
            delete $running{$c};
        }
        next if $st eq 'DESTROY' || $st eq 'DEAD';
        my $priority = defined $p->{priority} && $p->{priority} =~ /^-?\d+$/ ? $p->{priority} + 0 : undef;
        $priorities{$key}{$priority} = 1 if defined $priority;
        $state{$key} = {start => $ts, state => $st, name => defined $priority ? "$st $priority" : $st,
            args => sprintf('{"cpu":%d%s}', $cpu, defined $priority ? ",\"priority\":$priority" : '')};
        $state_time{$key} //= {};
        if ($st eq 'RUNNING') {
            close_cpu($cpu, $ts);
            $oncpu{$cpu} = {start => $ts, pid => $p->{pid}, tid => $p->{tid}};
            $running{$cpu} = [$p->{pid}, $p->{tid}];
        }
        next;
    }
    next if $class eq 'PROCESS' || $class eq 'CONTROL' || $class eq 'SYSTEM';

    my ($pid, $tid) = current($cpu);
    if ($class eq 'COMM') {
        my $p = params($rest);
        # SND_MESSAGE names the rcvid the receiver will see; REC_MESSAGE that rcvid again, in the
        # receiver; REPLY_MESSAGE the thread the reply goes to.
        if ($event eq 'SND_MESSAGE') {
            $messages_sent{$pid}++;
            instant($pid, $tid, $ts, 'send', 'ipc', args_json($p));
            if (defined $p->{rcvid}) {
                my $id = ++$flows;
                $flow{"rcv:$p->{rcvid}"} = $id;
                $flow{"reply:$pid:$tid"} = $id;
                flow('s', $id, $pid, $tid, $ts, 'message');
            }
        } elsif ($event eq 'REC_MESSAGE') {
            instant($pid, $tid, $ts, 'receive', 'ipc', args_json($p));
            my $id = defined $p->{rcvid} ? delete $flow{"rcv:$p->{rcvid}"} : undef;
            flow('f', $id, $pid, $tid, $ts, 'message') if defined $id;
        } elsif ($event eq 'REPLY_MESSAGE') {
            instant($pid, $tid, $ts, 'reply', 'ipc', args_json($p));
            if (defined $p->{pid} && defined $p->{tid} && delete $flow{"reply:$p->{pid}:$p->{tid}"}) {
                my $id = ++$flows;
                flow('s', $id, $pid, $tid, $ts, 'reply');
                flow('f', $id, $p->{pid}, $p->{tid}, $ts, 'reply');
            }
        } else {
            $pulses_received{$pid}++ if $event eq 'REC_PULSE';
            instant($pid, $tid, $ts, lc $event, 'ipc', args_json($p));
        }
        next;
    }
    if ($class eq 'USREVENT') {
        my $p = params($rest);
        my ($code) = $event =~ /(\d+)/;
        my $text = user_string($p);
        my $values = user_values($p);
        my $shown = defined $text ? ": $text" : @$values ? ': ' . join(', ', @$values) : '';
        instant($pid, $tid, $ts, 'user ' . ($code // '?') . $shown, 'user', args_json($p));
        if (@user_events < $USER_EVENTS_KEPT) {
            push @user_events, {seconds => seconds_between($first, $ts), pid => $pid + 0, tid => $tid + 0,
                code => defined $code ? $code + 0 : undef, text => $text, values => $values};
        } else {
            $user_events_omitted++;
        }
        next;
    }
    if ($class eq 'INTERRUPT' || $class =~ /^INT/) {
        my $p = params($rest);
        my $id = $p->{intr_id} // '';
        $id = $1 if $id =~ /\((\d+)\)/;
        my $name = $event eq 'INT_DELIVER' ? "interrupt $id" : lc($event) . ($id ne '' ? " $id" : '');
        instant($CPU_PID, $cpu + 1, $ts, $name, 'interrupt', args_json($p));
        next;
    }
    if ($class eq 'KER_CALL') {
        instant($pid, $tid, $ts, $event =~ s{/\d+$}{}r, 'kernel', args_json(params($rest)));
        next;
    }
    if ($class eq 'KER_EXIT') {
        # Only a call that failed: the call itself is already on the thread's track.
        if ($rest =~ /\berrno:(\d+)/) {
            my $errno = $1;
            instant($pid, $tid, $ts, ($event =~ s{/\d+$}{}r) . " failed: errno $errno", 'kernel', args_json(params($rest)));
        }
        next;
    }
    # A class this version doesn't know (a later kernel's) is counted, not fatal.
    $unparsed++;
}
close $in;
fail("trace-json: no events in $input: is it traceprinter -n -p 'E %c %C %Z|%z|' output?\n") unless defined $first;
close_state($_, $last) for sort keys %state;
close_cpu($_, $last) for sort { $a <=> $b } keys %oncpu;

# The tracks' names. Perfetto shows a process and a thread with the names given here.
emit('{"ph":"M","pid":0,"name":"process_name","args":{"name":"CPUs"}}');
emit('{"ph":"M","pid":0,"name":"process_sort_index","args":{"sort_index":-1}}');
emit(sprintf '{"ph":"M","pid":0,"tid":%d,"name":"thread_name","args":{"name":"CPU %d"}}', $_ + 1, $_)
    for sort { $a <=> $b } keys %cpus;
for my $pid (sort { $a <=> $b } keys %proc_name) {
    emit(sprintf '{"ph":"M","pid":%d,"name":"process_name","args":{"name":%s}}', $pid, json_string(short_name($pid) . " ($pid)"));
}
if (defined $opt{pid}) {
    # The traced program first.
    emit(sprintf '{"ph":"M","pid":%d,"name":"process_sort_index","args":{"sort_index":-2}}', $opt{pid});
}
for my $key (sort keys %thread_name) {
    my ($pid, $tid) = split /:/, $key;
    emit(sprintf '{"ph":"M","pid":%d,"tid":%d,"name":"thread_name","args":{"name":%s}}', $pid, $tid,
        json_string("$thread_name{$key} ($tid)"));
}
my $seconds = seconds_between($first, $last);
my $truncated = $opt{'stopped-early'} || ($opt{ring} && defined $opt{pid} && !$created{$opt{pid}}) ? 1 : 0;
my $json = JSON::PP->new->canonical->utf8;
# Who the trace is about, for a reader of the file (qnx_trace_query reads it too).
my %other = (source => 'qnx-mac trace', timing => 'emulated', mode => $mode, cpus => $cpu_count // scalar(keys %cpus),
    cycles_per_second => $cps, seconds => $seconds + 0, (defined $opt{pid} ? (pid => $opt{pid}) : ()),
    note => 'QEMU emulates the CPU: the trace shows order and priorities, not real-time durations');
print $out "\n],\"otherData\":", $json->encode(\%other), "}\n";
close($out) or fail("trace-json: can't write $tmp: $!\n");
rename($tmp, $opt{output}) or fail("trace-json: can't write $opt{output}: $!\n");

# ------------------------------------------------------------------------------------- the summary

sub round6 { return 0 + sprintf '%.6f', $_[0] }

# Text from QNX or the Mac as characters for the summary: bytes that aren't UTF-8 become U+FFFD.
sub text { return defined $_[0] ? Encode::decode('UTF-8', $_[0], Encode::FB_DEFAULT) : undef }

sub thread_summary {
    my ($key) = @_;
    my ($pid, $tid) = split /:/, $key;
    my %seconds = map { $_ => round6($state_time{$key}{$_}) } keys %{$state_time{$key}};
    return {tid => $tid + 0, name => text($thread_name{$key}),
        priorities => [sort { $a <=> $b } map { $_ + 0 } keys %{$priorities{$key} // {}}],
        seconds => \%seconds,
        longest_blocked => $longest{$key} ? {state => $longest{$key}[0], seconds => round6($longest{$key}[1])} : undef};
}

sub running_time {
    my ($key) = @_;
    return $state_time{$key}{RUNNING} // 0;
}

# A process's threads, those that were seen, by thread id.
sub process_summary {
    my ($pid, $only_ran) = @_;
    my @keys = sort { (split /:/, $a)[1] <=> (split /:/, $b)[1] } grep { /^\Q$pid\E:/ } keys %state_time;
    # The kernel's idle threads aren't work.
    @keys = grep { !($pid == 1 && ($thread_name{$_} // '') =~ /^idle/) } @keys;
    @keys = grep { running_time($_) > 0 } @keys if $only_ran;
    return {pid => $pid + 0, name => text(short_name($pid)), threads => [map { thread_summary($_) } @keys],
        messages_sent => $messages_sent{$pid} // 0, pulses_received => $pulses_received{$pid} // 0};
}

my %summary = (
    path => text($opt{path} // Cwd::abs_path($opt{output})),
    kev_path => text($opt{'kev-path'}),
    events => $events,
    seconds => round6($seconds),
    cpus => $cpu_count // scalar(keys %cpus),
    cycles_per_second => $cps,
    bytes_kev => $opt{'bytes-kev'},
    truncated => $truncated ? JSON::PP::true : JSON::PP::false,
    mode => $mode,
    kernel_calls => $filtered{1} ? JSON::PP::false : JSON::PP::true,
    interrupts => $filtered{2} ? JSON::PP::false : JSON::PP::true,
    timing => 'emulated',
    unparsed_lines => $unparsed,
    user_events => [map { $_->{seconds} = round6($_->{seconds}); $_->{text} = text($_->{text}); $_ } @user_events],
    user_events_omitted => $user_events_omitted,
    error => undef,
);
if (defined $opt{pid}) {
    $summary{process} = process_summary($opt{pid}, 0);
} else {
    $summary{process} = undef;
    my %busy;
    for my $key (keys %state_time) {
        my ($pid, $tid) = split /:/, $key;
        next if $pid == 1 && ($thread_name{$key} // '') =~ /^idle/;
        $busy{$pid} += running_time($key);
    }
    my @busiest = grep { $busy{$_} > 0 } sort { $busy{$b} <=> $busy{$a} || $a <=> $b } keys %busy;
    splice(@busiest, $BUSIEST) if @busiest > $BUSIEST;
    $summary{processes} = [map { my $s = process_summary($_, 1); $s->{running_seconds} = round6($busy{$_}); $s } @busiest];
}
my $text = $json->encode(\%summary) . "\n";
if (defined $opt{summary}) {
    open(my $s, '>', $opt{summary}) or fail("trace-json: can't write $opt{summary}: $!\n");
    print $s $text;
    close($s) or fail("trace-json: can't write $opt{summary}: $!\n");
} else {
    print $text;
}
