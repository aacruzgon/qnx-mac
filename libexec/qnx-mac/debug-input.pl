#!/usr/bin/perl
# Carries an editor's requests to GDB, and GDB's replies back, for `qnx-mac debug --interpreter`.
#
# Requests: GDB can't read its input while a program runs under pdebug (the qnx target is synchronous),
# so a request to pause or end the session would wait forever. This watches for those requests and
# tells GDB with a SIGINT, which makes it stop the program and read on, and passes the rest through.
# It does the same on SIGUSR1, which qnx-mac sends when it gets a SIGINT.
#
# Ending the session (-gdb-exit, or end-of-file) with MI: the SIGINT goes only to a GDB whose program is
# running, as GDB's replies show (^running or *running, until *stopped), and never after GDB's ^exit.
# A SIGINT that GDB gets while it ends the session, as it detaches from or kills the program, ends GDB
# with "terminate called after throwing an instance of 'gdb_exception_quit'" (a bug in the SDP's GDB),
# and docker delivers it when it can, so it is never sent to a GDB that will read the request anyway:
# nor while an interrupt asked for just before (-exec-interrupt, or Ctrl-C to qnx-mac) is still on its
# way, which stops the program by itself. GDB's replies are followed by whole lines, also when a line
# reaches the editor in pieces. A command that resumed the program just before the request is caught
# by its ^running. With DAP, whose replies aren't followed here, and without the reply side, every
# request to end is signalled.
#
# A crash of GDB (MI only): after a fatal signal, or an internal error it quits for, GDB may stay until
# it reads another line. Seen in its replies, GDB gets a harmless command of qnx-mac's own, and if it is
# still there FATAL_GRACE seconds later, the end of its input; it then ends with the crash's signal.
#
# Replies (MI only): GDB reports a program it stopped for a SIGINT with signal-name="0", because of
# how pdebug reports it. VS Code's debugger treats only SIGINT or SIGTRAP as the pause it asked for, and
# anything else as the program receiving a signal: it would show an exception, and a breakpoint added
# while the program runs would leave it stopped. So the *stopped record after an interrupt asked for
# here is rewritten to say SIGINT.
#
# Thread ids (MI only): GDB names a QNX thread "pid P tid T" in target-id. VS Code's debugger doesn't
# know that form and makes up an id for each thread, counting down from 2^32 - 1, so its threads show
# as -2, -3 and " [4294967294]". A result record says "Thread T" there instead, a form it reads.
#
# A thread that ended (MI only): when a thread of the program starts or ends, pdebug stops the program
# and tells GDB, naming a thread, and GDB resumes it from that thread. Now and then the thread named is
# one that has just ended: GDB can't read its registers, prints "PC register is not available" and
# leaves the program stopped on QNX, with no *stopped record, so an editor waits for ever. (This is in
# GDB's qnx target or pdebug; qnx-mac can't change either.) Seen here, it asks GDB for the threads and
# resumes the program from one that is alive, as the command that ran asked: the same step from the
# same thread if it still lives, or else a continue. The editor sees GDB's message and a note, and its
# command goes on; the replies to these commands, with tokens of qnx-mac's own, are kept from it.
#
# A breakpoint trap reported late (MI only): when two threads reach breakpoints at the same moment, on
# two CPUs, both trap, but GDB reports one stop and QNX keeps the other thread's trap. GDB removes its
# breakpoints at each stop, and a breakpoint may be deleted, or a step's own breakpoint
# (finish, next) dropped, before the program is resumed. On the resume pdebug reports the kept trap,
# GDB finds no breakpoint there and stops the program with SIGTRAP, a stop nobody asked for. Seen here
# while the program runs, the stop is held back and GDB asked for the thread's signal and instruction:
# a breakpoint trap (si_code 1, TRAP_BRKPT) at an instruction that isn't a trap instruction (BRK) is
# one GDB had already removed. The program is then resumed as the command that ran asked, as above,
# and the editor gets a note instead of the stop. A SIGTRAP of the program's own (a BRK in its code,
# raise or kill) is passed on.
#
# A thread group started twice (MI only): when GDB starts the program on QNX (-exec-run with the qnx
# target), it reports =thread-group-started for the same group and process twice in a row. VS Code's
# debugger keeps one entry per group and showed "An item with the same key has already been added.
# Key: i1" in red at every start. The repeat, for a group already started with that process and not
# exited since, is dropped; an attach or a core reports it once.
# Every other line passes unchanged.
#
# Arguments (DAP only): GDB's DAP launch request sets the program's arguments from its "args", and to
# none without one, replacing those qnx-mac's session set. A launch request without "args", or with
# an empty list, gets the arguments given to qnx-mac debug after the program (Zed's gdb_args).
#
# Usage: debug-input.pl <mi2|dap> <container> [<GDB's output> [-- <program argument>...]]
#   standard input: the editor's requests; standard output: GDB's input;
#   <GDB's output> (a FIFO): read and passed to descriptor 3, the editor's side.
use strict;
use warnings;
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
use POSIX ();
use Time::HiRes qw(time);

my ($mode, $container, $gdb_output, $separator, @program_args) = @ARGV;
# Text, for the JSON they go into; a word that isn't UTF-8 stays as it is.
utf8::decode($_) for @program_args;
$| = 1;

# Tokens of qnx-mac's own commands to GDB: digits, as MI tokens are, that an editor won't use.
my $own = '4242424242';
# Seconds a request to end the session waits for the stop of an interrupt on its way, before GDB is
# signalled for it anyway; and seconds a GDB that reported a fatal error has to go before its input is
# closed.
use constant INTERRUPT_GRACE => 5;
use constant FATAL_GRACE => 3;
# The commands that the recovery below repeats: a step goes on from where it was.
my $step_command = qr/-exec-(?:next|step|next-instruction|step-instruction|finish|until)\b/;

# Each interrupt asked for here writes a byte to this pipe before GDB is signalled, so that the reply
# side knows of it by the time GDB reports the stop.
pipe(my $asked_read, my $asked_write) or die "qnx-mac: pipe: $!\n";
# The reply side's commands for GDB, which this side writes to GDB's input, the only writer there.
pipe(my $inject_read, my $inject_write) or die "qnx-mac: pipe: $!\n";
# Each command that resumes the program, with its token, so that the reply side knows what ran.
pipe(my $resumed_read, my $resumed_write) or die "qnx-mac: pipe: $!\n";
# A byte for each request to end the session (MI), which the reply side signals GDB for if it must.
pipe(my $exit_read, my $exit_write) or die "qnx-mac: pipe: $!\n";
if (defined $gdb_output) {
    my $pid = fork() // die "qnx-mac: fork: $!\n";
    if ($pid == 0) {
        # GDB's input must see end-of-file when the editor's does: hold no copy of it.
        close(STDIN);
        close(STDOUT);
        close($asked_write);
        close($inject_read);
        close($resumed_write);
        close($exit_write);
        # Only MI's replies say whether the program runs.
        undef $exit_read if $mode ne 'mi2';
        $SIG{PIPE} = 'IGNORE';
        replies();
        exit 0;
    }
    # Standard output is the editor's: it must close when GDB's output does, so only the reply side
    # holds it.
    POSIX::close(3);
}
close($asked_read);
close($inject_write);
close($resumed_read);
close($exit_read);
# Without the reply side, nobody reads the pipes.
unless (defined $gdb_output && $mode eq 'mi2') {
    undef $asked_write unless defined $gdb_output;
    close($inject_read);
    close($resumed_write);
    close($exit_write);
    undef $inject_read;
    undef $resumed_write;
    undef $exit_write;
}
# Never wait on the reply side: it reads this pipe when it needs to, and a lost line only makes the
# recovery above continue rather than repeat a step.
if ($resumed_write) {
    my $flags = fcntl($resumed_write, F_GETFL, 0);
    fcntl($resumed_write, F_SETFL, $flags | O_NONBLOCK);
}
# GDB may be gone by the time an interrupt or a request is written: that is no error here.
$SIG{PIPE} = 'IGNORE';
$SIG{USR1} = sub { interrupt() };
# From the reply side, when GDB crashed and stayed: GDB's input ends, which makes it go.
$SIG{USR2} = sub { exit 0 };

sub interrupt {
    syswrite($asked_write, 'i') if $asked_write;
    signal_gdb();
}

# A request to end the session: the reply side decides whether GDB needs a SIGINT to read it.
sub end_session {
    if ($exit_write) {
        syswrite($exit_write, 'x');
    } else {
        interrupt();
    }
}

sub signal_gdb {
    # The request is handled by GDB once it has stopped the program. docker's messages, such as one
    # for a container that has already gone, are of no use to the editor.
    # The reply side has no standard output of its own, so docker gets /dev/null in a process of its own.
    my $pid = fork() // return;
    if ($pid == 0) {
        open(STDIN, '<', '/dev/null');
        open(STDOUT, '>', '/dev/null');
        open(STDERR, '>', '/dev/null');
        exec('docker', 'kill', '-s', 'INT', $container) or POSIX::_exit(127);
    }
    1 while waitpid($pid, 0) == -1 && $!{EINTR};
}

sub replies {
    open(my $from_gdb, '<', $gdb_output) or exit 126;
    open(my $editor, '>&=', 3) or exit 126;
    for my $pipe ($asked_read, $resumed_read) {
        my $flags = fcntl($pipe, F_GETFL, 0);
        fcntl($pipe, F_SETFL, $flags | O_NONBLOCK);
    }
    my ($asked, $buffer) = (0, '');
    # The request side, which this process was forked from; GDB's fatal error, if it reported one, when,
    # and whether its input has been closed for it; and an internal error GDB reported, if any.
    my $request_side = getppid();
    my ($fatal_at, $fatal_closed, $internal_error);
    # Whether GDB's program is running, as GDB reports it; a request to end the session; whether GDB has
    # been signalled for it since the program last stopped; GDB's ^exit. And GDB's last output, for
    # qnx-mac to show if GDB crashes.
    my ($gdb_running, $exiting, $exit_signalled, $exited) = (0, 0, 0, 0);
    my $tail = '';
    # GDB's output, whole lines only, for the state above: a line that the editor gets in pieces is
    # read here once it is whole.
    my $track = '';
    # When a request to end the session found an interrupt still on its way (see below).
    my $interrupt_pending_since;
    my $read_asked = sub {
        while (sysread($asked_read, my $bytes, 64)) {
            $asked += length $bytes;
        }
    };
    my $end_if_running = sub {
        return unless $exiting && $gdb_running && !$exit_signalled && !$exited && !defined $fatal_at;
        # An interrupt that the request side asked for (-exec-interrupt, or Ctrl-C to qnx-mac) and that no
        # stop has answered yet is on its way: GDB stops the program for it and then reads the request.
        # A second SIGINT would reach GDB as it ends the session, and crash it. Should that stop never
        # come (an interrupt asked for while the program was already stopped is never answered), the
        # SIGINT goes after INTERRUPT_GRACE seconds.
        $read_asked->();
        if ($asked > 0) {
            $interrupt_pending_since //= time;
            return if time - $interrupt_pending_since < INTERRUPT_GRACE;
        }
        $exit_signalled = 1;
        # The stop that follows is the pause asked for, as for an interrupt from the request side.
        $asked++;
        signal_gdb();
    };
    # The commands that resumed the program, by token, as the request side saw them; what is running
    # now; the thread of the last stop; and the recovery under way, if any.
    my (%resumed, $resumed_buffer, $running, $running_command, $last_thread, $recovering, $recoveries);
    # A SIGTRAP stop held back while GDB is asked whether its breakpoint was removed.
    my $held;
    # The process of each thread group GDB has reported started, until it reports the group exited.
    my %started;
    $resumed_buffer = '';
    $recoveries = 0;
    my $read_resumed = sub {
        while (sysread($resumed_read, my $bytes, 65536)) {
            $resumed_buffer .= $bytes;
        }
        while ($resumed_buffer =~ s/\A(\d*)\t([^\n]*)\n//) {
            $resumed{$1} = $2;
        }
    };
    my $note = sub { '&"qnx-mac: ' . $_[0] . '\n"' . "\n" };
    # A stop that reaches the editor: the program is no longer being resumed.
    my $stop_seen = sub {
        $recoveries = 0;
        $last_thread = $1 if $_[0] =~ /thread-id="(\d+)"/;
        return $_[0];
    };
    while (1) {
        # What is waited for: GDB's output, requests to end the session, and the time limits above.
        my @deadlines;
        push @deadlines, $interrupt_pending_since + INTERRUPT_GRACE
            if defined $interrupt_pending_since && $exiting && $gdb_running && !$exit_signalled;
        push @deadlines, $fatal_at + FATAL_GRACE if defined $fatal_at && !$fatal_closed;
        my $timeout;
        if (@deadlines) {
            my ($first) = sort { $a <=> $b } @deadlines;
            $timeout = $first - time;
            $timeout = 0 if $timeout < 0;
        }
        my $wanted = '';
        vec($wanted, fileno($from_gdb), 1) = 1;
        vec($wanted, fileno($exit_read), 1) = 1 if $exit_read;
        my $ready = select(my $readable = $wanted, undef, undef, $timeout);
        if ($ready < 0) {
            next if $!{EINTR};
            last;
        }
        if ($ready == 0) {
            if (defined $fatal_at && !$fatal_closed && time >= $fatal_at + FATAL_GRACE) {
                # GDB is still there: its input's end makes it go.
                $fatal_closed = 1;
                kill 'USR2', $request_side if getppid() == $request_side;
            }
            $end_if_running->();
            next;
        }
        if (!vec($readable, fileno($from_gdb), 1)) {
            # A request to end the session, or the request side gone: the same at end-of-file.
            my $n = sysread($exit_read, my $bytes, 64);
            next if !defined $n && $!{EINTR};
            if (!$n) {
                close($exit_read);
                undef $exit_read;
            }
            $exiting = 1;
            $end_if_running->();
            next;
        }
        my $n = sysread($from_gdb, my $chunk, 65536);
        if (!defined $n) {
            next if $!{EINTR};
            last;
        }
        last if $n == 0;
        $tail .= $chunk;
        substr($tail, 0, length($tail) - 16384, '') if length($tail) > 16384;
        if ($mode ne 'mi2') {
            syswrite($editor, $chunk) // exit 0;
            next;
        }
        $track .= $chunk;
        while ($track =~ s/\A([^\n]*\n)//) {
            my $line = $1;
            if ($line =~ /\A\d*(?:\^running|\*running,)/) {
                $gdb_running = 1;
            } elsif ($line =~ /\A\d*\*stopped,/) {
                ($gdb_running, $exit_signalled) = (0, 0);
                $interrupt_pending_since = undef;
            } elsif ($line =~ /\A\d*\^exit\b/) {
                $exited = 1;
            }
            if (!defined $fatal_at && fatal_line($line, \$internal_error)) {
                # GDB has crashed, but may stay until it reads its next line (README, "When GDB
                # crashes"): a harmless command of qnx-mac's own now, and the end of its input later.
                $fatal_at = time;
                syswrite($inject_write, "${own}5-list-features\n");
            }
        }
        $buffer .= $chunk;
        my $out = '';
        while ($buffer =~ s/\A([^\n]*\n)//) {
            my $line = $1;
            if ($line =~ /\A$own(\d+)\^(\w+)(.*)/) {
                # A reply to qnx-mac's own command, for the recovery.
                my ($step, $class, $rest) = ($1, $2, $3);
                if ($step eq '1' && $recovering) {
                    $out .= resume_live($rest, $recovering, $note);
                    $recovering = undef;
                } elsif ($step eq '2' && $class eq 'error') {
                    $out .= $note->('the program could not be resumed; end the session');
                } elsif ($step eq '3' && $held) {
                    $held->{code} = $class eq 'done' && $rest =~ /\A,value="(-?\d+)"/ ? $1 : undef;
                } elsif ($step eq '4' && $held) {
                    my $word = $class eq 'done' && $rest =~ /contents="([0-9a-f]{8})"/ ? unpack('V', pack('H8', $1)) : undef;
                    if (defined $held->{code} && $held->{code} == 1 && defined $word && ($word & 0xffe0001f) != 0xd4200000) {
                        $recoveries++;
                        $recovering = {command => $held->{command} // '-exec-continue', thread => $last_thread};
                        $out .= $note->("thread $held->{thread} reported a breakpoint that GDB had already removed (it trapped as another thread stopped the program); resuming it");
                        syswrite($inject_write, "${own}1-thread-info\n");
                    } else {
                        $out .= $stop_seen->($held->{line});
                    }
                    $held = undef;
                }
                next;
            }
            if ($line =~ /\A(\d*)\^running/) {
                $read_resumed->();
                $running_command = delete $resumed{$1};
            }
            if ($line =~ /\A\*running,/) {
                $running = 1;
            }
            if ($line eq "&\"PC register is not available\\n\"\n" && $running && !$recovering && $recoveries < 20) {
                $recoveries++;
                $recovering = {command => $running_command // '-exec-continue', thread => $last_thread};
                $out .= $line . $note->('a thread ended as GDB resumed the program, and GDB left it stopped; resuming it');
                syswrite($inject_write, "${own}1-thread-info\n");
                next;
            }
            if ($line =~ /\A=thread-group-started,id="([^"]*)",pid="(\d+)"/) {
                next if defined $started{$1} && $started{$1} eq $2;
                $started{$1} = $2;
            } elsif ($line =~ /\A=thread-group-exited,id="([^"]*)"/) {
                delete $started{$1};
            }
            if ($line =~ /\A\d*\^done,/ && $line =~ /target-id="pid \d+ tid \d+"/) {
                $line =~ s/target-id="pid \d+ tid (\d+)"/target-id="Thread $1"/g;
            }
            if ($line =~ /\A\d*\*stopped,/) {
                my $was_running = $running;
                $running = 0;
                $read_asked->();
                if ($asked > 0) {
                    $asked--;
                    $line =~ s/\A(\d*\*stopped,reason="signal-received",)signal-name="0",signal-meaning="Signal 0"/$1signal-name="SIGINT",signal-meaning="Interrupt"/;
                } elsif ($was_running && !$recovering && !$held && $recoveries < 20
                    && $line =~ /\A\d*\*stopped,reason="signal-received",signal-name="SIGTRAP",/ && $line =~ /thread-id="(\d+)"/) {
                    $held = {line => $line, thread => $1, command => $running_command};
                    syswrite($inject_write, "${own}3-data-evaluate-expression --thread $held->{thread} --frame 0 \"\$_siginfo.si_code\"\n");
                    syswrite($inject_write, "${own}4-data-read-memory-bytes --thread $held->{thread} --frame 0 \$pc 4\n");
                    next;
                }
                $line = $stop_seen->($line);
            }
            $out .= $line;
        }
        # A line without its end yet waits for it if it may be a *stopped record.
        (my $rest = $buffer) =~ s/\A\d*//;
        if ($buffer ne '' && index('*stopped,', $rest) != 0 && index($rest, '*stopped,') != 0) {
            $out .= $buffer;
            $buffer = '';
        }
        $end_if_running->();
        if ($out ne '' && !defined syswrite($editor, $out)) {
            write_tail($tail);
            exit 0;
        }
    }
    syswrite($editor, $buffer) if $buffer ne '';
    write_tail($tail);
}

# Whether a line of GDB's MI output says that GDB has crashed: its message on a fatal signal, or an
# internal error after which it quits. Only GDB's own log records (&) count, in the exact form GDB
# writes them: the program's output reaches the editor as target records (@), and GDB's echo of a
# command an editor typed ends with an escaped newline and escapes a backslash in it.
sub fatal_line {
    my ($line, $internal_error) = @_;
    return 0 unless $line =~ /\A&"/;
    return 1 if $line eq qq{&"Fatal signal: "\n};
    return 1 if index($line, '&"A fatal error internal to GDB has been detected, further\ndebugging is not possible.  GDB will now terminate.') == 0;
    if ($line =~ /: internal-error: .*\\nA problem internal to GDB has been detected,\\nfurther debugging may prove unreliable\./) {
        $$internal_error = 1;
        return 0;
    }
    return $$internal_error && ($line eq qq{&"Recursive internal problem.\\n"\n} || $line =~ /Quit this debugging session\? \(y or n\) \[answered Y;/) ? 1 : 0;
}

# What qnx-mac shows of GDB's last output if GDB crashed, written whole (by a rename) to
# $QNX_MAC_DEBUG_TAIL: GDB's own lines about a crash (an internal error, a fatal signal, an exception)
# first, as GDB's further lines are the same advice every time, then its last 6 lines, each line cut to
# 300 characters. GDB writes its crash message in pieces, so this is read from the whole of its last
# 16 KB rather than line by line.
sub write_tail {
    my ($tail) = @_;
    my $file = $ENV{QNX_MAC_DEBUG_TAIL} or return;
    my @lines = grep { /\S/ } split /\r?\n/, $tail;
    my @crash = grep { /internal-error|Fatal signal|terminate called/ } @lines;
    splice(@crash, 4) if @crash > 4;
    my @last = @lines > 6 ? @lines[-6 .. -1] : @lines;
    my %shown;
    open(my $out, '>', "$file.new") or return;
    for my $line (@crash, @last) {
        next if $shown{$line}++;
        print $out substr($line, 0, 300), "\n";
    }
    close($out) and rename("$file.new", $file);
}

# The second step of the recovery, given GDB's -thread-info reply: resumes the program from a thread
# that is alive (one whose frame has an address), and returns what to tell the editor.
sub resume_live {
    my ($threads, $recovering, $note) = @_;
    my (@alive, %alive);
    for my $thread (split /(?=\{id="\d+",target-id=)/, $threads) {
        next unless $thread =~ /\A\{id="(\d+)",.*?\baddr="0x[0-9a-f]+"/;
        push @alive, $1;
        $alive{$1} = 1;
    }
    return $note->('no thread of the program is alive to resume it from; end the session') unless @alive;
    my $command = $recovering->{command};
    my $last = $recovering->{thread};
    my $step_thread = $command =~ /--thread (\d+)/ ? $1 : $last;
    if ($command =~ /\A$step_command/ && defined $step_thread && $alive{$step_thread}) {
        $command =~ s/\A(-exec-[\w-]+)/$1 --thread $step_thread/ unless $command =~ /--thread /;
    } else {
        # -exec-run would start the program again, and the stepping thread is gone: a continue.
        $command = '-exec-continue --thread ' . (defined $last && $alive{$last} ? $last : $alive[0]);
    }
    syswrite($inject_write, "${own}2$command\n");
    return '';
}

my $buffer = '';
# -exec-interrupt itself is taken out of the stream: GDB would run it only once the program has already
# stopped. A harmless command takes its place, with the same token, so that the editor gets the ^done it
# waits for, in GDB's own output. (Passing it through also got ^done in tests on QNX 8.0; this keeps
# GDB from being asked to stop a program that is already stopped.)
sub mi_rewrite {
    my ($line) = @_;
    if ($resumed_write && $line =~ /^(\d*)(-exec-(?:continue|next|step|next-instruction|step-instruction|finish|until|run|jump)\b[^\r\n]*)/) {
        syswrite($resumed_write, "$1\t$2\n");
    }
    if ($line =~ /^(\d*)-exec-interrupt\b/) {
        interrupt();
        return "$1-gdb-set confirm off\n";
    }
    end_session() if $line =~ /^\d*-gdb-exit\b/;
    return $line;
}
sub scan_mi {
    while ($buffer =~ s/^([^\n]*\n)//) {
        syswrite(STDOUT, mi_rewrite($1)) // exit 0;
    }
}

# DAP messages: "Content-Length: N" headers, a blank line, then N bytes of JSON. Only the command is needed.
my $need = 0;
my $headers = '';
sub scan_dap {
    while (1) {
        if ($need == 0) {
            return unless $buffer =~ s/\A(.*?\r\n\r\n)//s;
            $headers = $1;
            ($need) = $headers =~ /Content-Length:\s*(\d+)/i;
            $need //= 0;
        }
        return if length($buffer) < $need;
        my $body = substr($buffer, 0, $need, '');
        if (@program_args && $body =~ /"command"\s*:\s*"launch"/) {
            ($headers, $body) = launch_with_arguments($headers, $body);
        }
        syswrite(STDOUT, $headers . $body) // exit 0;
        $need = 0;
        # A pause request stays with GDB: its DAP interface runs the program synchronously, and a SIGINT
        # at that point only prints "Quit" (see README). Ending the session does work.
        interrupt() if $body =~ /"command"\s*:\s*"(?:disconnect|terminate)"/;
    }
}

# The launch request, with the program's arguments if it has none of its own.
sub launch_with_arguments {
    my ($headers, $body) = @_;
    require JSON::PP;
    my $json = JSON::PP->new->utf8;
    my $request = eval { $json->decode($body) };
    return ($headers, $body) unless ref $request eq 'HASH' && ($request->{command} // '') eq 'launch';
    my $arguments = $request->{arguments};
    $arguments = $request->{arguments} = {} unless ref $arguments eq 'HASH';
    return ($headers, $body) if ref $arguments->{args} eq 'ARRAY' && @{$arguments->{args}};
    $arguments->{args} = [@program_args];
    $body = $json->encode($request);
    my $length = length $body;
    $headers =~ s/(Content-Length:\s*)\d+/$1$length/i;
    return ($headers, $body);
}

# The editor's requests, and the reply side's commands, each written to GDB as whole lines.
my $injected = '';
while (1) {
    my $wanted = '';
    vec($wanted, fileno(STDIN), 1) = 1;
    vec($wanted, fileno($inject_read), 1) = 1 if $inject_read;
    my $ready = select(my $readable = $wanted, undef, undef, undef);
    if ($ready < 0) {
        next if $!{EINTR};
        last;
    }
    if ($inject_read && vec($readable, fileno($inject_read), 1)) {
        my $n = sysread($inject_read, my $chunk, 65536);
        if ($n) {
            $injected .= $chunk;
            while ($injected =~ s/\A([^\n]*\n)//) {
                syswrite(STDOUT, $1) // exit 0;
            }
        } elsif (defined $n || !$!{EINTR}) {
            # The reply side has gone with GDB's output.
            close($inject_read);
            undef $inject_read;
        }
    }
    next unless vec($readable, fileno(STDIN), 1);
    my $n = sysread(STDIN, my $chunk, 65536);
    if (!defined $n) {
        next if $!{EINTR};
        last;
    }
    last unless $n;
    $buffer .= $chunk;
    if ($mode eq 'dap') { scan_dap() } else { scan_mi() }
}
end_session();
