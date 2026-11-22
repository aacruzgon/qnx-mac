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
#   --cut-by <reason>    tracelogger stopped before the program ended, and why: max_mb (the file
#                        reached --max-mb), seconds (--seconds ran out), memory (QNX's /dev/shmem
#                        filled up first) or tracelogger (it failed: --tracelogger-error says how)
#   --cut-if-unended <reason>  The trace is cut, for this reason (max_mb, seconds or memory), if the
#                        program's end (its PROCDESTROY) isn't in it: tracelogger stopped first. The
#                        trace is what can say so: qnx-mac stops tracelogger only after the program
#                        has ended
#   --seconds-span <min>:<max>  After a timeout, when qnx-mac stopped tracelogger before the program,
#                        so that the program's end is never in the trace: the trace is cut by
#                        --seconds (reason: seconds) if it lasts at least <min> and less than <max>
#                        seconds, unless it is a ring that lost the program's start (and so lasts
#                        only as long as the ring held)
#   --tracelogger-error <text>  tracelogger's own error, when it failed
#   --ring               The trace was recorded in ring mode: it is cut if the program's start is
#                        missing from it (reason: ring)
# Exits 0, or 1 with a message on standard error when nothing could be converted.
# A trace file larger than QNX_MAC_TRACE_LARGE_BYTES (default 500 MB; tests set it lower) gets a
# warning in the summary: Perfetto may not open it.
#
# traceprinter is run with -n (an event on one line) and -p 'E %c %C %Z|%z|', so each event line is
#   E <64-bit cycle count, hex> <CPU> <class>|<event>| <name:value parameters>
# and the header before them has TRACE_CYCLES_PER_SEC::, TRACE_CPU_NUM:: and the tracelogger
# command line. A line that is neither is counted in the summary's unparsed_lines rather than
# failing, so that a newer traceprinter degrades instead of breaking.
#
# What the trace holds:
# - a track per thread, named after its thread (a thread's life, from its THCREATE to its end: QNX
#   reuses a thread id once its thread has ended, and a later thread with the same id gets a track
#   of its own, with an id of LIFETIME times its rank plus the thread id), in a process named after its program, with one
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
    'cut-by=s', 'cut-if-unended=s', 'seconds-span=s', 'tracelogger-error=s', 'ring') && @ARGV == 1 && defined $opt{output}
    && (!defined $opt{'cut-by'} || $opt{'cut-by'} =~ /^(?:max_mb|seconds|memory|tracelogger)$/)
    && (!defined $opt{'cut-if-unended'} || $opt{'cut-if-unended'} =~ /^(?:max_mb|seconds|memory)$/)
    && (!defined $opt{'seconds-span'} || $opt{'seconds-span'} =~ /^\d+(?:\.\d+)?:\d+(?:\.\d+)?$/)
    or do { print STDERR "usage: trace-json.pl --output <file> [--summary <file>] [--pid <n>] [options] <traceprinter output>\n"; exit 2 };
my $input = $ARGV[0];

my $CPU_PID = 0;            # QNX process ids start at 1, so 0 is free for the CPU tracks.
my $USER_EVENTS_KEPT = 200; # user events in the summary
my $BUSIEST = 10;           # processes in a summary without a program
my $LARGE = ($ENV{QNX_MAC_TRACE_LARGE_BYTES} // '') =~ /^\d+$/ ? $ENV{QNX_MAC_TRACE_LARGE_BYTES} : 500 * 1048576;
my $LIFETIME = 1_000_000;   # a later thread with a reused thread id: its track id's step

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

# A PROCESS event's parameters and name. A name runs to the end of the line and may hold anything,
# spaces ("io-sock main") or text that looks like parameters ("evil pid:1 tid:1"), so the parameters
# are read only before the first "name:", where traceprinter puts pid and tid.
sub name_event {
    my ($rest) = @_;
    return (params($rest), undef) unless $rest =~ /^(.*?)\bname:(.*)$/s;
    my ($head, $name) = ($1, $2);
    $name =~ s/\s+\z//;
    return (params($head), $name eq '' ? undef : $name);
}

# A user event's words, d0, d1, ..., as numbers, and the string traceprinter shows (STR:"..."), if
# any. The words end the line; the string comes before them and isn't escaped (it may hold quotes,
# or text like " d0:0x1"), so the words are read from the end.
sub user_event {
    my ($rest) = @_;
    my ($before, @words) = ($rest);
    if ($rest =~ /^(.*?)((?:[,\s]+d\d+:0x[0-9a-fA-F]{1,8})+)\s*$/s) {
        $before = $1;
        my $w = $2;
        @words = map { hex } $w =~ /d\d+:(0x[0-9a-fA-F]+)/g;
    }
    my $str = $before =~ /\bSTR:"(.*)"[,\s]*$/s ? $1 : undef;
    return (\@words, $str);
}

# A user event's text, from its words: trace_logf's string, little-endian, up to its terminating
# zero, then zeros to fill the event. traceprinter shows STR:"..." only for some (not for UTF-8, a tab
# or a newline), and without escaping its quotes, so the words are what counts; STR only when there
# are none. Numbers (trace_logi) look the same: words with a byte after their first zero, or control
# characters, aren't text, but a number whose bytes happen to be printable followed by zeros reads as
# text too, so the summary keeps the numbers as well. Returns bytes, or undef.
sub user_string {
    my ($words, $str) = @_;
    return defined $str && $str ne '' ? $str : undef unless @$words;
    my $bytes = join '', map { pack 'V', $_ } @$words;
    my $end = index($bytes, "\0");
    if ($end >= 0) {
        return undef if substr($bytes, $end) =~ /[^\0]/;
        $bytes = substr($bytes, 0, $end);
    }
    return $bytes ne '' && $bytes !~ /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/ ? $bytes : undef;
}

# Threads' lives. A thread id created again (THCREATE) after it was seen is a new thread, with a
# track id of its own. QNX logs a new thread's first THREADY just before its THCREATE, so that READY
# is the new thread's; and a dying thread logs THDEAD, runs, and logs THDEAD again, so its end can't
# be told from its events. Both passes go through the same events in the same order, so they give the
# same ids. A thread is known by "pid:track" from here on; %tid_of gives its thread id on QNX.
# Thread 1's track id is the process id: Perfetto gives every process a main thread whose id is the
# process's, which would otherwise show as an extra thread with no name. A later thread's track id is
# never the process id either.
# Usage: thread_track <pid> <tid> <state: CREATE, READY, ..., or NAME>; returns the thread's track,
# and whether the READY just before was moved to a new thread.
my (%seen, %track, %reused, %tid_of, %last_state, %seen_before_ready);
sub thread_track {
    my ($pid, $tid, $st) = @_;
    my $key = "$pid:$tid";
    my $took_ready = 0;
    if ($st eq 'CREATE') {
        my $ready = ($last_state{$key} // '') eq 'READY';
        if ($ready ? $seen_before_ready{$key} : $seen{$key}) {
            my $track;
            do { $track = $tid + $LIFETIME * ++$reused{$key} } while $track == $pid;
            $track{$key} = $track;
            $took_ready = $ready;
        }
    } elsif ($st eq 'READY') {
        $seen_before_ready{$key} = $seen{$key} // 0;
    }
    $seen{$key} = 1;
    $last_state{$key} = $st;
    my $track = $track{$key} // first_track($pid, $tid);
    $tid_of{"$pid:$track"} //= $tid;
    return ($track, $took_ready);
}
# A thread id's first track.
sub first_track { my ($pid, $tid) = @_; return $tid == 1 && $pid > 0 ? $pid : $tid }
# The track of a thread an event names (a reply's receiver), without starting a life.
sub track_of { return $track{"$_[0]:$_[1]"} // first_track($_[0], $_[1]) }

# A THREAD event's thread: its process id, thread id and state, or nothing for one that isn't.
sub thread_event {
    my ($event, $p) = @_;
    return () unless defined $p->{pid} && defined $p->{tid} && $event =~ /^TH([A-Z_]+)$/;
    return ($p->{pid}, $p->{tid}, $1);
}

# The first pass: the header, and the final name of every process and thread, so that tracks and the
# CPU slices written before a thread named itself still carry its name.
my ($cps, $cpu_count, $logger_args, %proc_name, %thread_name, %created, %destroyed, %parent);
open(my $in, '<', $input) or fail("trace-json: can't read $input: $!\n");
while (my $line = <$in>) {
    if ($line =~ /^E /) {
        next unless $line =~ /\|(?:PROC|TH)/;
        my ($ts, $cpu, $class, $event, $rest) = event_line($line) or next;
        if ($class eq 'THREAD') {
            my ($pid, $tid, $st) = thread_event($event, params($rest)) or next;
            thread_track($pid, $tid, $st);
            next;
        }
        next unless $class eq 'PROCESS';
        my ($p, $name) = name_event($rest);
        if ($event =~ /^PROCCREATE/ && defined $p->{pid}) {
            $created{$p->{pid}} = 1;
            $parent{$p->{pid}} //= $p->{ppid} if defined $p->{ppid};
            $proc_name{$p->{pid}} = $name if defined $name;
        } elsif ($event eq 'PROCDESTROY' && defined $p->{pid}) {
            $destroyed{$p->{pid}} = 1;
        } elsif ($event eq 'PROCTHREAD_NAME' && defined $p->{pid} && defined $p->{tid}) {
            my ($track) = thread_track($p->{pid}, $p->{tid}, 'NAME');
            $thread_name{"$p->{pid}:$track"} = $name if defined $name;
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

# The program as a process name: the last part of its path. A process created in the trace that
# never got a name is the loader of an exec: the shell that becomes the program creates it while it
# execs, and it ends a few milliseconds later; QNX logs no name for it. It is named after its parent's
# last name, the program the exec started.
sub short_name {
    my ($pid) = @_;
    my $name = $proc_name{$pid};
    if (!defined $name) {
        my $parent = $parent{$pid};
        return undef unless $created{$pid} && defined $parent && defined $proc_name{$parent};
        return 'exec of ' . short_name($parent);
    }
    $name =~ s{.*/}{};
    return $name;
}

sub label {
    my ($pid, $track) = @_;
    return (short_name($pid) // "pid $pid") . '/' . ($thread_name{"$pid:$track"} // 'tid ' . ($tid_of{"$pid:$track"} // $track));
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

# The processes' and threads' names come first, so that a reader of the file (qnx_trace_query) knows
# each track's thread id before its events. Perfetto shows a process and a thread with the names
# given here, followed by the process id or the track id. A thread whose track id isn't its thread id
# (thread 1, and a reused id) says its thread id in its name, and gets a name in any case.
for my $pid (sort { $a <=> $b } grep { defined short_name($_) } keys %proc_name, grep { !defined $proc_name{$_} } keys %created) {
    emit(sprintf '{"ph":"M","pid":%d,"name":"process_name","args":{"name":%s}}', $pid, json_string(short_name($pid)));
}
for my $key (sort { my @x = split /:/, $a; my @y = split /:/, $b; $x[0] <=> $y[0] || $x[1] <=> $y[1] } keys %tid_of) {
    my ($pid, $track) = split /:/, $key;
    my $tid = $tid_of{$key};
    next unless defined $thread_name{$key} || $track != $tid;
    my $name = $track == $tid ? $thread_name{$key} : ($thread_name{$key} // 'thread') . " (tid $tid)";
    emit(sprintf '{"ph":"M","pid":%d,"tid":%d,"name":"thread_name","args":{"name":%s,"tid":%d}}', $pid, $track,
        json_string($name), $tid);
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

# Per thread, "pid:track": time in each state, the priorities seen, the longest slice that wasn't RUNNING.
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
    $priorities{$key}{$s->{priority}} = 1 if defined $s->{priority};
    if ($s->{state} ne 'RUNNING' && (!$longest{$key} || $seconds > $longest{$key}[1])) {
        $longest{$key} = [$s->{state}, $seconds];
    }
}

sub close_cpu {
    my ($cpu, $ts) = @_;
    my $s = delete $oncpu{$cpu} or return;
    slice($CPU_PID, $cpu + 1, $s->{start}, $ts, label($s->{pid}, $s->{track}), 'cpu',
        sprintf('{"pid":%d,"tid":%d}', $s->{pid}, $tid_of{"$s->{pid}:$s->{track}"} // $s->{track}));
}

# Ends a thread's open state, and its time on a CPU: it changes state, or it is gone. The next
# RUNNING on that CPU says who took it.
sub thread_ends {
    my ($pid, $track, $ts) = @_;
    close_state("$pid:$track", $ts);
    for my $c (keys %running) {
        next unless $running{$c}[0] == $pid && $running{$c}[1] == $track;
        close_cpu($c, $ts);
        delete $running{$c};
    }
}

# The thread running on a CPU (its process id and track), which is the one an event without a pid
# and tid belongs to; the CPU's own track before any thread ran on it.
sub current { my $r = $running{$_[0]}; return $r ? @$r : ($CPU_PID, $_[0] + 1) }

seek($in, 0, 0) or fail("trace-json: can't read $input again: $!\n");
(%seen, %track, %reused, %last_state, %seen_before_ready) = ();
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
        my ($pid, $tid, $st) = thread_event($event, $p) or do { $unparsed++; next };
        my $before = track_of($pid, $tid);
        my ($track, $took_ready) = thread_track($pid, $tid, $st);
        if ($track != $before) {
            # A thread id created again: the earlier thread is gone. The READY just before is the
            # new thread's.
            if ($took_ready && (my $ready = delete $state{"$pid:$before"})) { $state{"$pid:$track"} = $ready }
            thread_ends($pid, $before, $ts);
        }
        next if $st eq 'CREATE';
        thread_ends($pid, $track, $ts);
        next if $st eq 'DESTROY' || $st eq 'DEAD';
        my $key = "$pid:$track";
        my $priority = defined $p->{priority} && $p->{priority} =~ /^-?\d+$/ ? $p->{priority} + 0 : undef;
        $state{$key} = {start => $ts, state => $st, priority => $priority, name => defined $priority ? "$st $priority" : $st,
            args => sprintf('{"cpu":%d%s}', $cpu, defined $priority ? ",\"priority\":$priority" : '')};
        if ($st eq 'RUNNING') {
            close_cpu($cpu, $ts);
            $oncpu{$cpu} = {start => $ts, pid => $pid, track => $track};
            $running{$cpu} = [$pid, $track];
        }
        next;
    }
    if ($class eq 'PROCESS') {
        my ($p) = name_event($rest);
        # A thread's name counts as seeing it, as in the first pass.
        if ($event eq 'PROCTHREAD_NAME') {
            thread_track($p->{pid}, $p->{tid}, 'NAME') if defined $p->{pid} && defined $p->{tid};
        } elsif ($event eq 'PROCDESTROY' && defined $p->{pid}) {
            # The process is gone: so are its threads, whatever state they were last in.
            my $prefix = "$p->{pid}:";
            thread_ends($p->{pid}, (split /:/)[1], $ts) for grep { index($_, $prefix) == 0 } keys %state;
            for my $c (keys %running) {
                next unless $running{$c}[0] == $p->{pid};
                close_cpu($c, $ts);
                delete $running{$c};
            }
        }
        next;
    }
    next if $class eq 'CONTROL' || $class eq 'SYSTEM';

    my ($pid, $tid) = current($cpu);
    if ($class eq 'COMM') {
        my $p = params($rest);
        # SND_MESSAGE names the rcvid the receiver will see and the receiving process; REC_MESSAGE
        # that rcvid again, in the receiver, with the receiver's own pid; REPLY_MESSAGE the thread
        # the reply goes to. An rcvid is only unique within its server (procnto and io-sock hand out
        # the same one at once), so a message waits for its receive under both. Its flow is written
        # at the receive, both ends at once: a send whose receive comes after tracelogger stopped
        # (the shell's last message to procnto, as it waits for tracelogger) gets no flow, rather
        # than a start with no end.
        if ($event eq 'SND_MESSAGE') {
            $messages_sent{$pid}++;
            instant($pid, $tid, $ts, 'send', 'ipc', args_json($p));
            if (defined $p->{rcvid}) {
                $flow{"rcv:" . ($p->{pid} // '') . ":$p->{rcvid}"} = [$pid, $tid, $ts];
                $flow{"reply:$pid:$tid"} = 1;
            }
        } elsif ($event eq 'REC_MESSAGE') {
            instant($pid, $tid, $ts, 'receive', 'ipc', args_json($p));
            my $from = defined $p->{rcvid} ? delete $flow{"rcv:" . ($p->{pid} // '') . ":$p->{rcvid}"} : undef;
            if ($from) {
                my $id = ++$flows;
                flow('s', $id, @$from, 'message');
                flow('f', $id, $pid, $tid, $ts, 'message');
            }
        } elsif ($event eq 'REPLY_MESSAGE') {
            instant($pid, $tid, $ts, 'reply', 'ipc', args_json($p));
            my $to = defined $p->{pid} && defined $p->{tid} ? track_of($p->{pid}, $p->{tid}) : undef;
            if (defined $to && delete $flow{"reply:$p->{pid}:$to"}) {
                my $id = ++$flows;
                flow('s', $id, $pid, $tid, $ts, 'reply');
                flow('f', $id, $p->{pid}, $to, $ts, 'reply');
            }
        } else {
            $pulses_received{$pid}++ if $event eq 'REC_PULSE';
            instant($pid, $tid, $ts, lc $event, 'ipc', args_json($p));
        }
        next;
    }
    if ($class eq 'USREVENT') {
        my ($code) = $event =~ /(\d+)/;
        my ($values, $str) = user_event($rest);
        my $text = user_string($values, $str);
        my $shown = defined $text ? ": $text" : @$values ? ': ' . join(', ', @$values) : '';
        my %args = (map({ ("d$_" => sprintf '0x%08x', $values->[$_]) } 0 .. $#$values), (defined $text ? (text => $text) : ()));
        instant($pid, $tid, $ts, 'user ' . ($code // '?') . $shown, 'user', args_json(\%args));
        if (@user_events < $USER_EVENTS_KEPT) {
            push @user_events, {seconds => seconds_between($first, $ts), pid => $pid + 0, tid => ($tid_of{"$pid:$tid"} // $tid) + 0,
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

# The CPUs' tracks' names.
emit('{"ph":"M","pid":0,"name":"process_name","args":{"name":"CPUs"}}');
emit('{"ph":"M","pid":0,"name":"process_sort_index","args":{"sort_index":-1}}');
emit(sprintf '{"ph":"M","pid":0,"tid":%d,"name":"thread_name","args":{"name":"CPU %d"}}', $_ + 1, $_)
    for sort { $a <=> $b } keys %cpus;
if (defined $opt{pid}) {
    # The traced program first.
    emit(sprintf '{"ph":"M","pid":%d,"name":"process_sort_index","args":{"sort_index":-2}}', $opt{pid});
}
my $seconds = seconds_between($first, $last);
# Why the trace is cut, if it is: tracelogger stopped first (it failed, the program's end isn't in the
# trace, or after a timeout it lasted as long as --seconds and not as long as the program ran), or a
# ring lost the program's start.
my ($span_min, $span_max) = split /:/, $opt{'seconds-span'} // '';
my $truncated_by = $opt{'cut-by'}
    // (defined $opt{'cut-if-unended'} && defined $opt{pid} && !$destroyed{$opt{pid}} ? $opt{'cut-if-unended'} : undef)
    // (defined $span_max && defined $opt{pid} && (!$opt{ring} || $created{$opt{pid}})
        && $seconds >= $span_min && $seconds < $span_max ? 'seconds' : undef)
    // ($opt{ring} && defined $opt{pid} && !$created{$opt{pid}} ? 'ring' : undef);
my $json = JSON::PP->new->canonical->utf8;
# Who the trace is about, for a reader of the file (qnx_trace_query reads it too).
my %other = (source => 'qnx-mac trace', timing => 'emulated', mode => $mode, cpus => $cpu_count // scalar(keys %cpus),
    cycles_per_second => $cps, seconds => $seconds + 0, (defined $opt{pid} ? (pid => $opt{pid}) : ()),
    note => 'QEMU emulates the CPU: the trace shows order and priorities, not real-time durations');
print $out "\n],\"otherData\":", $json->encode(\%other), "}\n";
close($out) or fail("trace-json: can't write $tmp: $!\n");
my $bytes_json = -s $tmp;
rename($tmp, $opt{output}) or fail("trace-json: can't write $opt{output}: $!\n");

# ------------------------------------------------------------------------------------- the summary

sub round6 { return 0 + sprintf '%.6f', $_[0] }

# Text from QNX or the Mac as characters for the summary: bytes that aren't UTF-8 become U+FFFD.
sub text { return defined $_[0] ? Encode::decode('UTF-8', $_[0], Encode::FB_DEFAULT) : undef }

sub thread_summary {
    my ($key) = @_;
    my ($pid, $track) = split /:/, $key;
    my %seconds = map { $_ => round6($state_time{$key}{$_}) } keys %{$state_time{$key}};
    return {tid => ($tid_of{$key} // $track) + 0, name => text($thread_name{$key}),
        priorities => [sort { $a <=> $b } map { $_ + 0 } keys %{$priorities{$key} // {}}],
        seconds => \%seconds,
        longest_blocked => $longest{$key} ? {state => $longest{$key}[0], seconds => round6($longest{$key}[1])} : undef};
}

sub running_time {
    my ($key) = @_;
    return $state_time{$key}{RUNNING} // 0;
}

# A process's threads, those that were seen, by thread id, and a reused thread id's threads in order.
sub process_summary {
    my ($pid, $only_ran) = @_;
    my $order = sub { my $t = (split /:/, $_[0])[1]; return ($tid_of{$_[0]} // $t, $t) };
    my @keys = sort { my @x = $order->($a); my @y = $order->($b); $x[0] <=> $y[0] || $x[1] <=> $y[1] }
        grep { /^\Q$pid\E:/ } keys %state_time;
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
    truncated => defined $truncated_by ? JSON::PP::true : JSON::PP::false,
    truncated_by => $truncated_by,
    tracelogger_error => text($opt{'tracelogger-error'}),
    mode => $mode,
    kernel_calls => $filtered{1} ? JSON::PP::false : JSON::PP::true,
    interrupts => $filtered{2} ? JSON::PP::false : JSON::PP::true,
    timing => 'emulated',
    unparsed_lines => $unparsed,
    bytes_json => $bytes_json,
    warning => $bytes_json > $LARGE
        ? sprintf('the trace is %.1f GB of JSON: Perfetto may be slow to open it, or fail; --seconds, a lower --max-mb or --fast make a smaller one', $bytes_json / 1073741824)
        : undef,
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
