#!/usr/bin/perl
# A Debug Adapter Protocol client for tests/vscode-core.sh and tests/codelab-debugging.sh: drives the Microsoft C/C++ extension's own
# adapter (OpenDebugAD7) as VS Code does, with one launch configuration, and prints what a person would
# see as lines that the test checks.
#
# Usage: vscode-dap.pl <adapter> <configuration JSON file> <transcript file> [<seconds> [<scenario>]]
#   The configuration is a launch.json entry with VS Code's ${...} values already resolved. The
#   transcript gets every message both ways, one per line, prefixed "->" or "<-". With a scenario, the
#   program is one that runs until stopped, and the scenario runs instead:
#     pause[:<source>:<line>]        the pause scenario below
#     breakpoint:<source>:[<first>:]<line>   the breakpoint scenario below, the breakpoint added while it
#                                    runs (with <first>, a breakpoint there first, replaced at its stop)
#     launch-breakpoint:<source>:<line>   the same, with the breakpoint set before the program starts
#     script:<file>                  the steps in <file>, one per line, as a person takes them in VS Code: see
#                                    script_scenario below
# It sends initialize, launch and configurationDone, waits for a stopped event (or gives up), then
# asks for the threads, the stopped thread's stack, the scopes and the variables of the frame that is
# main, and disconnects. Standard output gets lines such as:
#   event stopped reason=exception thread=1
#   frame 1 main /path/crash.c:14
#   variable main local=7
#   disconnect ok
# Exit status 0 when it got as far as disconnecting, 1 otherwise; the checks are the test's.
use strict;
use warnings;
use IPC::Open3 ();
use IO::Select ();
use JSON::PP ();
use Symbol ();
use Time::HiRes qw(time);

my ($adapter, $config_file, $transcript_file, $seconds, $scenario) = @ARGV;
die "usage: vscode-dap.pl <adapter> <configuration> <transcript> [<seconds> [<scenario>]]\n" unless defined $transcript_file;
$seconds //= 120;
my ($scenario_name, $scenario_source, $scenario_first, $scenario_line);
if (defined $scenario) {
    ($scenario_name, $scenario_source, $scenario_line) = $scenario =~ /\A(pause)(?::(.+):(\d+))?\z/;
    ($scenario_name, $scenario_source, $scenario_first, $scenario_line) = $scenario =~ /\A(breakpoint):(.+?):(?:(\d+):)?(\d+)\z/
        unless defined $scenario_name;
    ($scenario_name, $scenario_source, $scenario_line) = $scenario =~ /\A(launch-breakpoint):(.+):(\d+)\z/
        unless defined $scenario_name;
    ($scenario_name, $scenario_source) = $scenario =~ /\A(script):(.+)\z/ unless defined $scenario_name;
    die "vscode-dap.pl: the scenario is pause[:<source>:<line>], breakpoint:<source>:[<line>:]<line>, launch-breakpoint:<source>:<line> or script:<file>\n"
        unless defined $scenario_name;
}
$| = 1;

my $json = JSON::PP->new->utf8->canonical;
my $config = do {
    open(my $f, '<:raw', $config_file) or die "can't read $config_file: $!\n";
    local $/;
    $json->decode(<$f>);
};
open(my $transcript, '>', $transcript_file) or die "can't write $transcript_file: $!\n";
$transcript->autoflush(1);

my $err = Symbol::gensym();
my $pid = IPC::Open3::open3(my $to, my $from, $err, $adapter);
binmode $_ for $to, $from;
$to->autoflush(1);
my $select = IO::Select->new($from, $err);
my $buffer = '';
my $seq = 0;
my @queue;    # messages read but not yet taken
my $deadline = time + $seconds;

sub send_message {
    my ($message) = @_;
    my $body = $json->encode($message);
    print $transcript "-> $body\n";
    print $to 'Content-Length: ' . length($body) . "\r\n\r\n" . $body;
}

sub request {
    my ($command, $arguments) = @_;
    send_message({ seq => ++$seq, type => 'request', command => $command, arguments => $arguments // {} });
    return $seq;
}

# Reads what has arrived, waiting up to <timeout> seconds for something. Returns 0 at the adapter's end.
sub pump {
    my ($timeout) = @_;
    my @ready = $select->can_read($timeout);
    for my $fh (@ready) {
        my $n = sysread($fh, my $chunk, 65536);
        if (!$n) { $select->remove($fh); next }
        if ($fh == $err) { print $transcript "stderr: $chunk"; next }
        $buffer .= $chunk;
        while ($buffer =~ /\AContent-Length: (\d+)\r\n\r\n/ && length($buffer) >= $+[0] + $1) {
            my $body = substr($buffer, $+[0], $1);
            substr($buffer, 0, $+[0] + $1, '');
            print $transcript "<- $body\n";
            my $message = $json->decode($body);
            if ($message->{type} eq 'request') {
                # A reverse request (runInTerminal): refused, as a client without a terminal does.
                send_message({ seq => ++$seq, type => 'response', request_seq => $message->{seq},
                    command => $message->{command}, success => JSON::PP::false, message => 'not supported' });
                next;
            }
            if ($message->{type} eq 'event' && $message->{event} eq 'output') {
                my $text = $message->{body}{output} // '';
                $text =~ s/\s+\z//;
                print "output $_\n" for grep { /\S/ } split /\n/, $text;
            }
            push @queue, $message;
        }
    }
    return $select->exists($from) ? 1 : 0;
}

# Waits for the first message that <match> accepts, or until the deadline. Returns it, or undef.
sub wait_for {
    my ($match, $limit) = @_;
    my $until = $limit ? time + $limit : $deadline;
    $until = $deadline if $until > $deadline;
    while (1) {
        for my $i (0 .. $#queue) {
            if ($match->($queue[$i])) { return splice(@queue, $i, 1) }
        }
        my $left = $until - time;
        return undef if $left <= 0;
        pump($left < 0.2 ? $left : 0.2) or do { pump(0); return (grep { $match->($_) } @queue)[0] };
    }
}

sub response {
    my ($request_seq, $limit) = @_;
    my $r = wait_for(sub { $_[0]{type} eq 'response' && $_[0]{request_seq} == $request_seq }, $limit);
    if (!$r) { print "no response to request $request_seq\n"; return undef }
    if (!$r->{success}) {
        print "failed $r->{command}: " . ($r->{message} // '') . "\n";
        return undef;
    }
    return $r;
}

sub finish {
    my ($status) = @_;
    close $to;
    my $until = time + 10;
    while (time < $until) { last if waitpid($pid, POSIX::WNOHANG()) > 0; pump(0.2) }
    if (kill 0, $pid) { kill 'KILL', $pid; waitpid($pid, 0) }
    exit $status;
}
use POSIX ();

# The pause scenario, for a program that runs until it is stopped: VS Code's Pause button, twice, and
# a breakpoint added while the program runs, then Stop. Each step prints a line:
#   running threads 1,2            the threads request while the program runs, as VS Code sends it
#   paused reason=pause thread=1 0.3s    pause to the first thread listed, and the stop it got
#   continued                      continue, and no stop for a second
#   breakpoint verified=1          setBreakpoints while the program runs
#   no stop after the breakpoint's internal pause    nothing stopped before the breakpoint was hit
#   breakpoint hit reason=breakpoint thread=2 line=14
#   disconnect ok
sub threads_now {
    my $threads = response(request('threads'), 20) or return ();
    return map { $_->{id} } @{ $threads->{body}{threads} };
}
sub stop_event {
    my ($limit) = @_;
    return wait_for(sub { $_[0]{type} eq 'event' && $_[0]{event} =~ /\A(?:stopped|terminated|exited)\z/ }, $limit);
}
sub pause_once {
    my @ids = threads_now();
    printf "running threads %s\n", @ids ? join(',', @ids) : 'none';
    return 0 unless @ids;
    my $asked = time;
    response(request('pause', { threadId => $ids[0] }), 20) or return 0;
    my $stopped = stop_event(20);
    if (!$stopped || $stopped->{event} ne 'stopped') {
        print $stopped ? "event $stopped->{event}\n" : "no stopped event after pause\n";
        return 0;
    }
    printf "paused reason=%s thread=%s %.1fs\n", $stopped->{body}{reason} // '', $stopped->{body}{threadId} // '', time - $asked;
    # What VS Code asks for at a stop: the threads, then the stopped thread's stack.
    threads_now();
    response(request('stackTrace', { threadId => $stopped->{body}{threadId} // $ids[0], startFrame => 0, levels => 20 }), 20);
    return $stopped->{body}{threadId} // $ids[0];
}
sub continue_on {
    my ($thread) = @_;
    response(request('continue', { threadId => $thread }), 20) or return 0;
    my $stopped = stop_event(1);
    if ($stopped) {
        printf "stopped after continue: %s reason=%s\n", $stopped->{event}, $stopped->{body}{reason} // '';
        return 0;
    }
    print "continued\n";
    return 1;
}
sub pause_scenario {
    my ($source, $line) = @_;
    # The program is running: VS Code shows its threads, if the adapter has any to show.
    sleep 2;
    my $stopped = stop_event(0.1);
    if ($stopped) { print "event $stopped->{event} before any pause\n"; return }
    my $thread = pause_once() or return;
    continue_on($thread) or return;
    sleep 1;
    $thread = pause_once() or return;
    continue_on($thread) or return;
    sleep 1;
    if (defined $line) {
        # A breakpoint added while the program runs: the adapter pauses the program, inserts it and
        # resumes the program, which shows no stop until the breakpoint is hit.
        my $set = response(request('setBreakpoints', { source => { path => $source }, breakpoints => [{ line => $line }] }), 30) or return;
        printf "breakpoint verified=%d\n", ($set->{body}{breakpoints}[0]{verified} ? 1 : 0);
        my $hit = stop_event(20);
        if (!$hit || $hit->{event} ne 'stopped') {
            print $hit ? "event $hit->{event}\n" : "no stop at the breakpoint\n";
            return;
        }
        my $frames = response(request('stackTrace', { threadId => $hit->{body}{threadId}, startFrame => 0, levels => 1 }), 20);
        my $at = $frames ? $frames->{body}{stackFrames}[0]{line} // '' : '';
        printf "%s reason=%s thread=%s line=%s\n", ($hit->{body}{reason} // '') eq 'breakpoint' ? 'breakpoint hit' : 'stopped',
            $hit->{body}{reason} // '', $hit->{body}{threadId} // '', $at;
        response(request('setBreakpoints', { source => { path => $source }, breakpoints => [] }), 30) or return;
        continue_on($hit->{body}{threadId}) or return;
        sleep 1;
    }
    # Stop, as VS Code's Stop button asks it, with the program running.
    threads_now();
}

# The breakpoint scenario, for a breakpoint in a thread that ends soon after it starts (spin churn's
# brief): the breakpoint, while the program runs or before it starts, then HITS stops at it, each with
# what VS Code asks for at a stop (the threads, the stopped thread's stack) and a continue; then the
# breakpoint is removed, the program continues, and Stop. With a first line, a breakpoint there is
# added first, while the program runs, and at its stop replaced by the breakpoint, as a person moves
# one. Each step prints a line:
#   breakpoint verified=1
#   first stop reason=breakpoint thread=1 line=34 threads=1
#   breakpoint hit 1 reason=breakpoint thread=4 line=22 threads=1,4
#   continued
use constant HITS => 5;
# A stop, with what VS Code asks for at one, as a line: <what> reason=... thread=... line=... threads=...
sub show_stop {
    my ($what, $stop) = @_;
    my $thread = $stop->{body}{threadId};
    my @ids = threads_now();
    my $frames = response(request('stackTrace', { threadId => $thread, startFrame => 0, levels => 20 }), 20);
    my $at = $frames ? $frames->{body}{stackFrames}[0]{line} // '' : '';
    printf "%s reason=%s thread=%s line=%s threads=%s\n", $what, $stop->{body}{reason} // '', $thread // '', $at, join(',', @ids);
    return $thread;
}
sub breakpoint_scenario {
    my ($source, $line, $at_launch, $first) = @_;
    my $thread;
    if (!$at_launch) {
        sleep 2;
        my $stopped = stop_event(0.1);
        if ($stopped) { print "event $stopped->{event} before the breakpoint\n"; return }
        if (defined $first) {
            response(request('setBreakpoints', { source => { path => $source }, breakpoints => [{ line => $first }] }), 30) or return;
            my $stop = stop_event(30);
            if (!$stop || $stop->{event} ne 'stopped') {
                print $stop ? "event $stop->{event} at the first breakpoint\n" : "no stop at the first breakpoint\n";
                return;
            }
            $thread = show_stop('first stop', $stop);
        }
        my $set = response(request('setBreakpoints', { source => { path => $source }, breakpoints => [{ line => $line }] }), 30) or return;
        printf "breakpoint verified=%d\n", ($set->{body}{breakpoints}[0]{verified} ? 1 : 0);
        if (defined $first) {
            response(request('continue', { threadId => $thread }), 20) or return;
            print "continued\n";
        }
    }
    for my $hit (1 .. HITS) {
        my $stop = stop_event(30);
        if (!$stop || $stop->{event} ne 'stopped') {
            print $stop ? "event $stop->{event} at hit $hit\n" : "no stop at hit $hit\n";
            return;
        }
        $thread = show_stop((($stop->{body}{reason} // '') eq 'breakpoint' ? 'breakpoint hit' : 'stopped') . " $hit", $stop);
        last if $hit == HITS;
        response(request('continue', { threadId => $thread }), 20) or return;
        print "continued\n";
    }
    response(request('setBreakpoints', { source => { path => $source }, breakpoints => [] }), 30) or return;
    continue_on($thread) or return;
    sleep 1;
    threads_now();
}

# The script scenario: the steps a person takes in VS Code, from a file, one per line (blank lines and
# lines starting with # are skipped). The breakpoints before the first other step are sent before the
# program starts, as VS Code sends the ones in the editor's margin. Each step prints what VS Code shows:
#   break <source> <line>...   setBreakpoints for <source> (none: removes them)
#                              -> breakpoint <line> verified=1
#   stop                       waits for the program to stop, and asks for the threads and the stack
#                              -> stopped reason=breakpoint thread=2 name=worker-1 function=worker line=34
#   threads                    -> thread 1 <name> (one line each, as the Call Stack view lists them)
#   thread <id>                selects a thread in the Call Stack view, and asks for its stack
#   stack                      -> frame 0 worker /path/tally.c:34 (the selected thread's, innermost first)
#   variables                  the scopes of the selected thread's top frame, as the Variables view shows them
#                              -> variable job={...} and, one level down, variable job.count=2
#   evaluate <expression>      as the Watch view and a hover ask -> evaluate job->count = 2
#   next | stepIn | stepOut    the step, then waits for the stop -> stepped line=35 function=worker
#   continue                   -> continued
#   end                        waits for the program to exit -> exited code=0
my %script_state = (thread => undef);
sub script_lines {
    my ($file) = @_;
    open(my $f, '<', $file) or die "vscode-dap.pl: can't read $file: $!\n";
    return grep { /\S/ && !/\A\s*#/ } map { s/\s+\z//r } <$f>;
}
sub script_break {
    my ($source, @lines) = @_;
    my $set = response(request('setBreakpoints', { source => { path => $source }, breakpoints => [map { { line => $_ } } @lines] }), 30)
        or return 0;
    my @got = @{ $set->{body}{breakpoints} };
    printf "breakpoint %s verified=%d\n", $lines[$_], ($got[$_]{verified} ? 1 : 0) for 0 .. $#lines;
    print "breakpoints none in $source\n" unless @lines;
    return 1;
}
sub script_threads {
    my $threads = response(request('threads'), 20) or return ();
    return @{ $threads->{body}{threads} };
}
sub script_frames {
    my ($thread) = @_;
    my $stack = response(request('stackTrace', { threadId => $thread, startFrame => 0, levels => 20 }), 20) or return ();
    return @{ $stack->{body}{stackFrames} };
}
sub script_where {
    my ($thread) = @_;
    my ($top) = script_frames($thread);
    return 'function=? line=?' unless $top;
    (my $name = $top->{name} // '') =~ s/\(.*//s;
    return "function=$name line=" . ($top->{line} // '');
}
sub script_stop {
    my ($what) = @_;
    my $stop = stop_event(60);
    if (!$stop || $stop->{event} ne 'stopped') {
        print $stop ? "event $stop->{event}\n" : "no stop\n";
        return 0;
    }
    my $thread = $stop->{body}{threadId};
    $script_state{thread} = $thread;
    my ($t) = grep { $_->{id} == ($thread // -1) } script_threads();
    printf "%s reason=%s thread=%s name=%s %s\n", $what, $stop->{body}{reason} // '', $thread // '',
        $t ? $t->{name} // '' : '', script_where($thread);
    return 1;
}
sub script_variables {
    my ($reference, $prefix, $depth) = @_;
    my $vars = response(request('variables', { variablesReference => $reference }), 20) or return;
    for my $v (@{ $vars->{body}{variables} }) {
        print "variable $prefix$v->{name}=$v->{value}\n";
        script_variables($v->{variablesReference}, "$prefix$v->{name}.", $depth - 1) if $v->{variablesReference} && $depth > 0;
    }
}
sub script_scenario {
    my ($file, @steps) = @_;
    for my $step (@steps) {
        my ($verb, $rest) = $step =~ /\A\s*(\S+)\s*(.*)\z/;
        print "step $step\n";
        if ($verb eq 'break') {
            my ($source, @lines) = split ' ', $rest;
            script_break($source, @lines) or return;
        } elsif ($verb eq 'stop') {
            script_stop('stopped') or return;
        } elsif ($verb eq 'threads') {
            printf "thread %s %s\n", $_->{id}, $_->{name} // '' for script_threads();
        } elsif ($verb eq 'thread') {
            my ($t) = grep { $_->{id} eq $rest } script_threads();
            if (!$t) { print "no thread $rest\n"; return }
            $script_state{thread} = $t->{id};
            printf "selected thread=%s name=%s %s\n", $t->{id}, $t->{name} // '', script_where($t->{id});
        } elsif ($verb eq 'stack') {
            my @frames = script_frames($script_state{thread});
            for my $i (0 .. $#frames) {
                (my $name = $frames[$i]{name} // '') =~ s/\(.*//s;
                printf "frame %d %s %s:%s\n", $i, $name, $frames[$i]{source} ? $frames[$i]{source}{path} // '' : '', $frames[$i]{line} // '';
            }
        } elsif ($verb eq 'variables') {
            my ($top) = script_frames($script_state{thread}) or return;
            my $scopes = response(request('scopes', { frameId => $top->{id} }), 20) or return;
            # The Locals; the Registers stay folded, as VS Code shows them.
            script_variables($_->{variablesReference}, '', 1) for grep { ($_->{presentationHint} // '') ne 'registers' } @{ $scopes->{body}{scopes} };
        } elsif ($verb eq 'evaluate') {
            my ($top) = script_frames($script_state{thread}) or return;
            my $r = response(request('evaluate', { expression => $rest, frameId => $top->{id}, context => 'watch' }), 20);
            printf "evaluate %s = %s\n", $rest, $r ? $r->{body}{result} // '' : '(failed)';
            # An array or a structure, unfolded one level as the Watch view does.
            script_variables($r->{body}{variablesReference}, "$rest.", 0) if $r && $r->{body}{variablesReference};
        } elsif ($verb =~ /\A(?:next|stepIn|stepOut)\z/) {
            response(request($verb, { threadId => $script_state{thread} }), 20) or return;
            script_stop('stepped') or return;
        } elsif ($verb eq 'continue') {
            response(request('continue', { threadId => $script_state{thread} }), 20) or return;
            print "continued\n";
        } elsif ($verb eq 'end') {
            my $end = wait_for(sub { $_[0]{type} eq 'event' && $_[0]{event} =~ /\A(?:stopped|exited|terminated)\z/ }, 60);
            if (!$end || $end->{event} eq 'stopped') {
                print $end ? "stopped before the end: reason=$end->{body}{reason}\n" : "no end\n";
                return;
            }
            print $end->{event} eq 'exited' ? "exited code=$end->{body}{exitCode}\n" : "terminated\n";
        } else {
            die "vscode-dap.pl: $file: no such step: $step\n";
        }
    }
}

my $init = request('initialize', { clientID => 'vscode', clientName => 'Visual Studio Code', adapterID => 'cppdbg',
    pathFormat => 'path', linesStartAt1 => JSON::PP::true, columnsStartAt1 => JSON::PP::true,
    supportsVariableType => JSON::PP::true, supportsVariablePaging => JSON::PP::true,
    supportsRunInTerminalRequest => JSON::PP::false, locale => 'en' });
response($init, 30) or finish(1);
my $launch = request('launch', $config);
wait_for(sub { $_[0]{type} eq 'event' && $_[0]{event} eq 'initialized' }, 90)
    or do { print "no initialized event\n"; finish(1) };
my @script_steps = ($scenario_name // '') eq 'script' ? script_lines($scenario_source) : ();
# The script's first breakpoints, as VS Code sends the ones in the editor's margin: between
# initialized and configurationDone.
while (@script_steps && $script_steps[0] =~ /\A\s*break\s+(.*)\z/) {
    my ($source, @lines) = split ' ', $1;
    print "step $script_steps[0]\n";
    shift @script_steps;
    script_break($source, @lines) or finish(1);
}
if (($scenario_name // '') eq 'launch-breakpoint') {
    # As VS Code sends the breakpoints it has, between initialized and configurationDone.
    my $set = response(request('setBreakpoints', { source => { path => $scenario_source }, breakpoints => [{ line => $scenario_line }] }), 30) or finish(1);
    printf "breakpoint verified=%d\n", ($set->{body}{breakpoints}[0]{verified} ? 1 : 0);
}
response(request('configurationDone'), 30) or finish(1);
response($launch, 60) or finish(1);
print "launched\n";

if (defined $scenario) {
    if ($scenario_name eq 'pause') {
        pause_scenario($scenario_source, $scenario_line);
    } elsif ($scenario_name eq 'script') {
        script_scenario($scenario_source, @script_steps);
    } else {
        breakpoint_scenario($scenario_source, $scenario_line, $scenario_name eq 'launch-breakpoint', $scenario_first);
    }
    my $disconnect = response(request('disconnect', { restart => JSON::PP::false, terminateDebuggee => JSON::PP::true }), 60);
    print $disconnect ? "disconnect ok\n" : "disconnect failed\n";
    finish($disconnect ? 0 : 1);
}

my $stopped = wait_for(sub { $_[0]{type} eq 'event' && $_[0]{event} =~ /\A(?:stopped|terminated|exited)\z/ }, 30);
if (!$stopped || $stopped->{event} ne 'stopped') {
    print $stopped ? "event $stopped->{event}\n" : "no stopped event\n";
} else {
    my $b = $stopped->{body};
    printf "event stopped reason=%s thread=%s\n", $b->{reason} // '', $b->{threadId} // '';
    my $threads = response(request('threads'), 30);
    if ($threads) {
        printf "thread %s %s\n", $_->{id}, $_->{name} // '' for @{ $threads->{body}{threads} };
    }
    my $thread = $b->{threadId} // ($threads ? $threads->{body}{threads}[0]{id} : 1);
    my $stack = response(request('stackTrace', { threadId => $thread, startFrame => 0, levels => 20 }), 30);
    my @frames = $stack ? @{ $stack->{body}{stackFrames} } : ();
    for my $i (0 .. $#frames) {
        my $f = $frames[$i];
        (my $name = $f->{name} // '') =~ s/\(.*//s;
        printf "frame %d %s %s:%s\n", $i, $name, $f->{source} ? $f->{source}{path} // '' : '', $f->{line} // '';
    }
    my ($main) = grep { ($_->{name} // '') =~ /\Amain\b/ } @frames;
    if ($main) {
        my $scopes = response(request('scopes', { frameId => $main->{id} }), 30);
        for my $scope ($scopes ? @{ $scopes->{body}{scopes} } : ()) {
            my $vars = response(request('variables', { variablesReference => $scope->{variablesReference} }), 30) or next;
            printf "variable main %s=%s\n", $_->{name}, $_->{value} for @{ $vars->{body}{variables} };
        }
    }
}
my $disconnect = response(request('disconnect', { restart => JSON::PP::false, terminateDebuggee => JSON::PP::true }), 60);
print $disconnect ? "disconnect ok\n" : "disconnect failed\n";
finish($disconnect ? 0 : 1);
