#!/usr/bin/perl
# Carries an editor's requests to GDB, and GDB's replies back, for `qnx-mac debug --interpreter`.
#
# Requests: GDB can't read its input while a program runs under pdebug (the qnx target is synchronous),
# so a request to pause or end the session would wait forever. This watches for those requests and
# tells GDB with a SIGINT, which makes it stop the program and read on, and passes the rest through.
# It does the same on SIGUSR1, which qnx-mac sends when it gets a SIGINT.
#
# Ending the session (-gdb-exit, or end-of-file) with MI: the SIGINT goes only to a GDB whose program is
# running, as GDB's replies show (^running or *running, until *stopped or another result record), and
# never after GDB's ^exit.
# A SIGINT that GDB gets while it ends the session, as it detaches from or kills the program, ends GDB
# with "terminate called after throwing an instance of 'gdb_exception_quit'" (a bug in the SDP's GDB),
# and docker delivers it when it can, so it is never sent to a GDB that will read the request anyway:
# nor while an interrupt asked for just before (-exec-interrupt, or Ctrl-C to qnx-mac) is still on its
# way, which stops the program by itself. GDB's replies are followed by whole lines, also when a line
# reaches the editor in pieces. A command that resumed the program just before the request is caught
# by its ^running. With DAP, whose replies aren't followed here, and without the reply side, every
# request to end is signalled.
#
# A lost interrupt (MI only): in a program that starts and ends threads all the time, GDB sometimes
# loses a SIGINT altogether (on QNX, a pause in spin churn now and then, and the session's end in 3 of 8
# sessions): the program runs on, and the editor waits for ever for a stop that doesn't come. While an
# interrupt (the editor's, Ctrl-C to qnx-mac, or the one to end the session) hasn't been answered and
# the program still runs, GDB gets the SIGINT again every RESEND seconds. Never once GDB has stopped
# the program, read a command, or answered the exit or qnx-mac's kill: that is the crash above. Nor
# twice within RESEND seconds: VS Code's debugger asks for its own pause again 3 seconds after the
# first, and when that request and qnx-mac's re-send reached GDB together (1 ms apart, on QNX), GDB
# gave up the program, as if it had exited ("Quit"). So one process, the reply side, sends every SIGINT
# of an MI session, and an interrupt asked for while one is on its way gets none of its own. An
# interrupt asked for here is answered by the program's stop, or else by GDB's reply to a command of
# qnx-mac's own that follows it (an interrupt asked for with the program stopped is never answered by
# a stop; GDB reads that command once the program has stopped, and the commands after it). Nor does
# one asked for while GDB's replies say the program is stopped get a SIGINT, which would reach GDB at
# its prompt: VS Code's debugger may ask again just as the re-send's stop comes. If GDB
# resumes the program before it reads qnx-mac's command, GDB is signalled once it says so (^running).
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
#
# The threads of a running program (MI only): GDB reads nothing while the program runs, so an editor's
# -thread-info waits for the next stop. VS Code's debugger learns the program's threads only from that
# reply: it listed none while the program ran, and so never sent the pause that its Pause button asks
# for. While the editor has been told that the program runs (^running or *running, and since then no
# *stopped record and no other result record, which GDB writes only once it reads commands again), the
# request is answered here, with the threads that GDB reported (=thread-created, then
# "[New pid P tid T]"; =thread-exited; GDB's own -thread-info replies), each "Thread T" (see below) with
# state="running" and no frame, as GDB answers for a running thread where it can. A request that GDB
# answers itself, with the program stopped, passes as before; one that GDB hasn't answered when the
# program resumes, as when the editor sends it just after a command that resumes the program, is
# answered at the resume's ^running. Each request goes to GDB under a token of qnx-mac's own, which
# holds the editor's, so that GDB's reply is matched to its request exactly: dropped if the request
# was answered here (GDB's comes after the next stop), else passed on with the editor's token. The
# editor gets one reply to each request, whatever tokens it uses or reuses, and the replies to its
# other commands are left alone. The threads of GDB's replies, without those that ended (see below),
# are the ones answered with while the program runs.
#
# A thread id used again (MI only): QNX gives a new thread the id of one that has ended, and GDB, which
# saw no thread end, takes the new thread for the old one: it warns "Thread pid P tid T already
# exists!" and reports no thread created. A thread list that the editor got without the old thread,
# because it had ended (see without_ended_threads), told VS Code's debugger that the thread was gone,
# and a later stop in the new thread, under the same GDB id, ended the session: "Error while trying to
# enter break state. Debugging will now stop. Failed to find thread 2 for break event". (On QNX, a
# breakpoint in a thread that a program starts and ends every 50 ms, after a pause.) The editor is told
# of such a thread again with the =thread-created record GDB writes for a new one, in its process's
# thread group: after GDB's warning, which names the process and the thread (a QNX thread id is the
# process's own), or else just before a *stopped record that names it. A thread that a later list of GDB's names is
# alive for the editor again, from that list.
#
# Ending a program that GDB started (MI): at -gdb-exit, or the end of its input, the SDP's GDB detaches
# from a program it started on the qnx target rather than kill it, and the program ran on by itself
# until qnx-mac's teardown killed it. A kill of qnx-mac's own goes to GDB first, which reads it once the
# program has stopped, as it reads the request to end; no SIGINT goes to GDB once GDB has answered it,
# the same guard as for GDB's ^exit. Only a program that the editor's last command to start or attach
# started: -exec-run, or run, start or starti (also through -interpreter-exec console). A process that
# GDB attached to (-target-attach, attach, or qnx-mac debug --attach), or that it detached from
# (-target-detach, detach), is left running, as GDB leaves it.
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
# Seconds between SIGINTs to GDB while an interrupt hasn't stopped the program. On QNX a SIGINT that
# works stops the program within 0.1 seconds (40 to 100 ms in 18 pauses of spin churn), and one that
# GDB lost never stopped it later, so three seconds is long enough never to send a second SIGINT for a
# stop still on its way (GDB then stops the program again, unasked, after the next resume), and short
# enough that a lost pause comes back while the editor still waits for it. And seconds a GDB that
# reported a fatal error has to go before its input is closed.
use constant RESEND => 3;
use constant FATAL_GRACE => 3;
# Seconds an answer to -thread-info, while the program runs, waits for GDB to name a thread it has
# just reported created ("[New pid P tid T]" comes just after =thread-created); a thread still unnamed
# then is left out of the answer, rather than given a QNX thread id that may not be its own.
use constant NAME_GRACE => 1;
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
# Each -thread-info request (MI), with its token and the thread it names, written before GDB gets the
# request, so that the reply side knows of it by the time GDB answers, and can answer it if GDB can't.
pipe(my $info_read, my $info_write) or die "qnx-mac: pipe: $!\n";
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
        close($info_write);
        # Only MI's replies say whether the program runs, and only MI has -thread-info. With DAP, the
        # request side signals GDB itself: one process only, or two SIGINTs reach GDB at once.
        undef $asked_read if $mode ne 'mi2';
        undef $exit_read if $mode ne 'mi2';
        undef $info_read if $mode ne 'mi2';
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
close($info_read);
# Without the reply side, or with DAP, nobody reads the pipes.
unless (defined $gdb_output && $mode eq 'mi2') {
    undef $asked_write;
    close($inject_read);
    close($resumed_write);
    close($exit_write);
    close($info_write);
    undef $inject_read;
    undef $resumed_write;
    undef $exit_write;
    undef $info_write;
}
# Never wait on the reply side: it reads these pipes when it needs to. A lost line only makes the
# recovery above continue rather than repeat a step, or leaves a -thread-info for GDB to answer.
for my $pipe (grep { $_ } $resumed_write, $info_write) {
    my $flags = fcntl($pipe, F_GETFL, 0);
    fcntl($pipe, F_SETFL, $flags | O_NONBLOCK);
}
# Whether GDB started the program it debugs, as the editor's commands say: the end of the session kills
# it then (MI only, with the reply side's guard).
my ($launched, $kill_sent) = (0, 0);
# GDB may be gone by the time an interrupt or a request is written: that is no error here.
$SIG{PIPE} = 'IGNORE';
$SIG{USR1} = sub {
    my $marker = interrupt();
    syswrite(STDOUT, $marker) if $marker ne '';
};
# From the reply side, when GDB crashed and stayed: GDB's input ends, which makes it go.
$SIG{USR2} = sub { exit 0 };

# An interrupt asked for: GDB is signalled, and the command of qnx-mac's own that follows it (MI, with
# the reply side; see "A lost interrupt") is returned, for GDB's input. With MI and the reply side, the
# reply side signals GDB, as it does for the end of the session and the re-sends: one process sends
# every SIGINT, so that no two go to GDB at once (see "A lost interrupt").
sub interrupt {
    syswrite($asked_write, 'i') if $asked_write;
    signal_gdb() unless $exit_write;
    return $exit_write ? "${own}8-gdb-set confirm off\n" : '';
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
    for my $pipe (grep { $_ } $asked_read, $resumed_read, $info_read) {
        my $flags = fcntl($pipe, F_GETFL, 0);
        fcntl($pipe, F_SETFL, $flags | O_NONBLOCK);
    }
    my ($asked, $buffer) = (0, '');
    # The request side, which this process was forked from; GDB's fatal error, if it reported one, when,
    # and whether its input has been closed for it; and an internal error GDB reported, if any.
    my $request_side = getppid();
    my ($fatal_at, $fatal_closed, $internal_error);
    # Whether GDB's program is running, as GDB reports it; a request to end the session; whether GDB has
    # been signalled for it since the program last stopped; GDB's ^exit, or its reply to qnx-mac's kill,
    # after either of which GDB gets no SIGINT. And GDB's last output, for qnx-mac to show if GDB crashes.
    my ($gdb_running, $exiting, $exit_signalled, $exited) = (0, 0, 0, 0);
    my $tail = '';
    # GDB's output, whole lines only, for the state above: a line that the editor gets in pieces is
    # read here once it is whole.
    my $track = '';
    # The interrupts asked for whose command of qnx-mac's own GDB hasn't answered; whether one of them
    # waits for the program's stop; and when GDB was last signalled for it (see "A lost interrupt").
    my ($unanswered_interrupts, $want_stop, $signalled_at) = (0, 0);
    my $read_asked = sub {
        return unless $asked_read;
        while (1) {
            my $n = sysread($asked_read, my $bytes, 64);
            if ($n) {
                $asked += $n;
                $unanswered_interrupts += $n;
                # An interrupt while GDB was signalled less than RESEND seconds ago for one that no
                # stop has answered yet is the same pause, asked again (VS Code's debugger asks again
                # after 3 seconds, as qnx-mac does): the SIGINT on its way, or the next re-send, serves
                # it. A second SIGINT just after the first makes GDB give up the program.
                my $on_its_way = ($want_stop || $exit_signalled) && defined $signalled_at && time - $signalled_at < RESEND;
                $want_stop = 1;
                next if $on_its_way || $exited;
                if (!$gdb_running) {
                    # GDB has the program stopped, as its replies say, and reads the request anyway: a
                    # SIGINT would reach it at its prompt, or at the next command (the end of the
                    # session, which it crashes). If GDB resumes the program before it reads the command
                    # after the interrupt, it is signalled at once then (see $resend_at).
                    undef $signalled_at;
                    next;
                }
                $signalled_at = time;
                signal_gdb();
                next;
            }
            if (defined $n) {
                close($asked_read);
                undef $asked_read;
            }
            last;
        }
    };
    # Whether GDB is to be signalled again, and when.
    my $resend_at = sub {
        return undef unless ($want_stop || $exit_signalled) && $gdb_running && !$exited && !defined $fatal_at;
        # An interrupt held while the program was stopped: now.
        return defined $signalled_at ? $signalled_at + RESEND : time;
    };
    my $resend = sub {
        my $at = $resend_at->();
        return unless defined $at && time >= $at;
        $signalled_at = time;
        signal_gdb();
    };
    my $end_if_running = sub {
        return unless $exiting && $gdb_running && !$exit_signalled && !$exited && !defined $fatal_at;
        # An interrupt that the request side asked for (-exec-interrupt, or Ctrl-C to qnx-mac) and that no
        # stop has answered yet is on its way, and signalled again until the program stops: GDB then
        # reads the request. A second SIGINT would reach GDB as it ends the session, and crash it.
        $read_asked->();
        return if $want_stop;
        ($exit_signalled, $signalled_at) = (1, time);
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
    # The program's threads, as GDB reported them: GDB's id => the QNX thread id, '' until GDB names
    # it; the thread group of each; and the ids still waiting for their "[New pid P tid T]", in order.
    my (%tid, %group, @unnamed);
    # The threads left out of a thread list that the editor got, because they had ended (see "A thread
    # that ended"): GDB's id => {pid => its process, tid => the QNX thread id, group => its thread
    # group}. The thread group of each such thread, as GDB reported it, until the editor has been told
    # of it.
    my (%hidden, %ended_group);
    # The record that tells the editor of a thread it was told had ended, which GDB has given to a new
    # QNX thread (see "A thread id used again"), if it is one; the thread is listed again.
    my $reborn = sub {
        my ($id) = @_;
        my $thread = delete $hidden{$id} or return '';
        ($tid{$id}, $group{$id}) = ($thread->{tid}, $thread->{group});
        return qq(=thread-created,id="$id",group-id="$thread->{group}"\n);
    };
    # Whether the editor has been told that the program runs: a ^running or *running record reached
    # it, and no *stopped record since. And whether the last write to the editor ended a line.
    my ($editor_running, $midline) = (0, 0);
    # The -thread-info requests GDB hasn't answered, in order: {own => the token GDB got, token => the
    # editor's, thread => the thread asked for ('' for all, undef for a request GDB answers itself),
    # select => the thread --thread selects ('' for none), since => when it came, answered => whether
    # it was answered here}.
    my @thread_requests;
    my $info_buffer = '';
    my $read_info = sub {
        return unless $info_read;
        while (1) {
            my $n = sysread($info_read, my $bytes, 65536);
            if ($n) {
                $info_buffer .= $bytes;
                next;
            }
            if (defined $n) {
                close($info_read);
                undef $info_read;
            }
            last;
        }
        while ($info_buffer =~ s/\A(\d+)\t(\d*|-)\t(\d*)\n//) {
            push @thread_requests, {own => $1, token => editor_token($1), thread => $2 eq '-' ? undef : $2,
                select => $3, since => time, answered => 0};
        }
    };
    # The requests that this side may answer and hasn't yet.
    my $unanswered = sub { grep { !$_->{answered} && defined $_->{thread} } @thread_requests };
    # Answers the requests that GDB can't while the program runs, and returns the replies, if the
    # editor knows that the program runs. A request whose threads aren't all named yet waits for that,
    # up to NAME_GRACE seconds.
    my $answer_running = sub {
        return '' unless $editor_running;
        my $out = '';
        for my $request ($unanswered->()) {
            my ($token, $thread, $select) = @$request{qw(token thread select)};
            my @ids = sort { $a <=> $b } grep { $thread eq '' || $_ == $thread } keys %tid;
            next if grep({ $tid{$_} eq '' } @ids) && time - $request->{since} < NAME_GRACE;
            @ids = grep { $tid{$_} ne '' } @ids;
            my $line;
            if ($select ne '' && !exists $tid{$select}) {
                # As GDB answers a --thread that names no thread.
                $line = qq($token^error,msg="Invalid thread id: $select");
            } else {
                $line = "$token^done,threads=[" . join(',', map { qq({id="$_",target-id="Thread $tid{$_}",state="running"}) } @ids) . ']';
                if ($thread eq '' && @ids) {
                    my $current = defined $last_thread && grep({ $_ == $last_thread } @ids) ? $last_thread : $ids[0];
                    $line .= qq(,current-thread-id="$current");
                }
            }
            $out .= "$line\n";
            $request->{answered} = 1;
        }
        return $out;
    };
    # A line of GDB's output, whole, for the threads above.
    my $track_threads = sub {
        my ($line) = @_;
        if ($line =~ /\A=thread-created,id="(\d+)",group-id="([^"]*)"/) {
            ($tid{$1}, $group{$1}) = ('', $2);
            push @unnamed, $1;
        } elsif ($line =~ /\A~"\[New pid \d+ tid (\d+)\]\\n"\n\z/) {
            my $id = shift @unnamed;
            $tid{$id} = $1 if defined $id;
        } elsif ($line =~ /\A=thread-exited,id="(\d+)"/) {
            my $id = $1;
            delete $tid{$id};
            delete $group{$id};
            @unnamed = grep { $_ != $id } @unnamed;
        } elsif ($line =~ /\A=thread-group-exited,id="([^"]*)"/) {
            my $gone = $1;
            for my $id (grep { $group{$_} eq $gone } keys %group) {
                delete $tid{$id};
                delete $group{$id};
            }
            @unnamed = grep { exists $tid{$_} } @unnamed;
        } elsif ($line =~ /\A\d*\^done,threads=\[/) {
            # GDB's own reply, as the editor gets it: without the threads that have ended, which are
            # gone (GDB never reports them exited), and with every thread it lists named, the names
            # being GDB's word.
            my ($kept, @ended) = without_ended_threads($line);
            for my $id (@ended) {
                $ended_group{$id} = $group{$id} if defined $group{$id} && $group{$id} ne '';
                delete $tid{$id};
                delete $group{$id};
            }
            while ($kept =~ /\{id="(\d+)",target-id="pid \d+ tid (\d+)"/g) {
                $tid{$1} = $2;
                $group{$1} //= '';
            }
            @unnamed = grep { exists $tid{$_} && $tid{$_} eq '' } @unnamed;
        }
    };
    # A stop that reaches the editor: the program is no longer being resumed.
    my $stop_seen = sub {
        $recoveries = 0;
        $editor_running = 0;
        $last_thread = $1 if $_[0] =~ /thread-id="(\d+)"/;
        # A stop in a thread that the editor was told had ended: it is told of the thread first.
        return ($_[0] =~ /\A\d*\*stopped,.*?\bthread-id="(\d+)"/ ? $reborn->($1) : '') . $_[0];
    };
    # Writes to the editor; GDB's output has no reader any more if that fails.
    my $to_editor = sub {
        my ($out) = @_;
        return if $out eq '';
        if (!defined syswrite($editor, $out)) {
            write_tail($tail);
            exit 0;
        }
        $midline = substr($out, -1) ne "\n";
    };
    while (1) {
        # What is waited for: GDB's output, requests to end the session, and the time limits above.
        my @deadlines;
        my $resend_deadline = $resend_at->();
        push @deadlines, $resend_deadline if defined $resend_deadline;
        push @deadlines, $fatal_at + FATAL_GRACE if defined $fatal_at && !$fatal_closed;
        # A -thread-info that waits for GDB to name a thread; none is written in the middle of a line.
        my ($waiting) = $unanswered->();
        push @deadlines, $waiting->{since} + NAME_GRACE if $editor_running && $waiting && !$midline;
        my $timeout;
        if (@deadlines) {
            my ($first) = sort { $a <=> $b } @deadlines;
            $timeout = $first - time;
            $timeout = 0 if $timeout < 0;
        }
        my $wanted = '';
        vec($wanted, fileno($from_gdb), 1) = 1;
        vec($wanted, fileno($exit_read), 1) = 1 if $exit_read;
        vec($wanted, fileno($info_read), 1) = 1 if $info_read;
        vec($wanted, fileno($asked_read), 1) = 1 if $asked_read;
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
            $resend->();
            $to_editor->($answer_running->()) unless $midline;
            next;
        }
        if (!vec($readable, fileno($from_gdb), 1)) {
            # An interrupt asked for: when GDB was signalled for it.
            $read_asked->() if $asked_read && vec($readable, fileno($asked_read), 1);
            if ($info_read && vec($readable, fileno($info_read), 1)) {
                # A -thread-info request, with GDB's output read first whenever there is some.
                $read_info->();
                $to_editor->($answer_running->()) unless $midline;
            }
            next unless $exit_read && vec($readable, fileno($exit_read), 1);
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
        # An interrupt asked for before this output: a stop in it answers it.
        $read_asked->();
        $track .= $chunk;
        while ($track =~ s/\A([^\n]*\n)//) {
            my $line = $1;
            if ($line =~ /\A\d*(?:\^running|\*running,)/) {
                $gdb_running = 1;
            } elsif ($line =~ /\A\d*(?:\*stopped,|\^)/) {
                # A stop, or any other result record: GDB reads no command while the program runs, so
                # one it answered says the program is stopped, also when no *stopped record said so
                # (a stop GDB reported in the reply to a command, after "Remote exhausted 2 retries").
                ($gdb_running, $exit_signalled) = (0, 0);
                # Every interrupt on its way has its stop.
                $want_stop = 0 if $line =~ /\A\d*\*stopped,/;
                # GDB's ^exit, or its reply to the kill before it (see kill_program).
                $exited = 1 if $line =~ /\A\d*\^exit\b/ || $line =~ /\A${own}6\^/;
            }
            $track_threads->($line);
            if (!defined $fatal_at && fatal_line($line, \$internal_error)) {
                # GDB has crashed, but may stay until it reads its next line (README, "When GDB
                # crashes"): a harmless command of qnx-mac's own now, and the end of its input later.
                $fatal_at = time;
                syswrite($inject_write, "${own}5-list-features\n");
            }
        }
        # The -thread-info requests that this output may answer: each was written before GDB got it.
        $read_info->();
        $buffer .= $chunk;
        my $out = '';
        while ($buffer =~ s/\A([^\n]*\n)//) {
            my $line = $1;
            # A result record other than ^running: GDB has read a command, so it answers the next ones
            # itself (see $gdb_running above).
            $editor_running = 0 if $line =~ /\A\d*\^(?!running)/;
            if ($line =~ /\A(\d*)\^done,(reason="[^"]*".*)\z/s) {
                # A stop that GDB reported in its reply to the next command it read, with no *stopped
                # record (on QNX, after "Remote exhausted 2 retries" as a pause stopped the program):
                # the editor, which waits for the *stopped record, gets it, then the reply without it.
                $buffer = "*stopped,$2$1^done\n$buffer";
                next;
            }
            if ($line =~ /\A(${own}7\d+)\^(.*)\z/s) {
                # GDB's reply to an editor's -thread-info, under qnx-mac's token for it: the first
                # request with that token, as GDB answers in order. Dropped if it was answered here,
                # else passed on with the editor's token.
                my ($token, $rest) = ($1, $2);
                my ($i) = grep { $thread_requests[$_]{own} eq $token } 0 .. $#thread_requests;
                my $request = defined $i ? splice(@thread_requests, $i, 1) : undef;
                next if $request && $request->{answered};
                $line = editor_token($token) . "^$rest";
            } elsif ($line =~ /\A$own(\d+)\^(\w+)(.*)/) {
                # A reply to qnx-mac's own command, for the recovery.
                my ($step, $class, $rest) = ($1, $2, $3);
                if ($step eq '1' && $recovering) {
                    $out .= resume_live($rest, $recovering, $note);
                    $recovering = undef;
                } elsif ($step eq '8') {
                    # GDB read past an interrupt asked for: its stop has come, or never will (it was
                    # asked for with the program stopped), and the stops after it are no pause's.
                    $unanswered_interrupts-- if $unanswered_interrupts > 0;
                    $asked = $unanswered_interrupts if $asked > $unanswered_interrupts;
                    $want_stop = 0 unless $unanswered_interrupts;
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
            # The threads a list names, before they become "Thread T": GDB's id => [process, QNX thread id].
            my %named;
            if ($line =~ /\A\d*\^done,/ && $line =~ /target-id="pid \d+ tid \d+"/) {
                $named{$1} = [$2, $3] while $line =~ /\{id="(\d+)",target-id="pid (\d+) tid (\d+)"/g;
                $line =~ s/target-id="pid \d+ tid (\d+)"/target-id="Thread $1"/g;
            }
            if ($line =~ /\A\d*\^done,threads=\[/) {
                # The editor learns the threads from this list: those left out have ended, for it, and
                # those in it are alive.
                my ($kept, @ended) = without_ended_threads($line);
                my %listed = map { $_ => 1 } $kept =~ /\{id="(\d+)",/g;
                delete @hidden{keys %listed};
                for my $id (@ended) {
                    my ($pid, $thread) = @{$named{$id} // ['', '']};
                    # Its thread group: the one GDB named as it reported the thread created, or else the
                    # one GDB reported started with its process. Only a thread of a process whose group GDB
                    # never reported started (nor exited since) has neither; it is then the first group.
                    my ($process_group) = grep { $pid ne '' && $started{$_} eq $pid } sort keys %started;
                    $hidden{$id} = {pid => $pid, tid => $thread,
                        group => $ended_group{$id} // $process_group // (sort keys %started)[0] // 'i1'};
                }
                $line = $kept;
            } elsif ($line =~ /\A&"warning: Thread pid (\d+) tid (\d+) already exists!\\n"\n\z/) {
                # QNX has given a thread's id to a new thread, which GDB takes for the old one: the
                # editor, if it was told that one had ended, is told of it again. A thread id is QNX's
                # within a process only, so both are matched.
                my ($pid, $thread) = ($1, $2);
                my ($id) = grep { $hidden{$_}{pid} eq $pid && $hidden{$_}{tid} eq $thread } sort { $a <=> $b } keys %hidden;
                $line .= $reborn->($id) if defined $id;
            } elsif ($line =~ /\A=thread-exited,id="(\d+)"/) {
                delete $hidden{$1};
                delete $ended_group{$1};
            } elsif ($line =~ /\A=thread-group-exited,id="([^"]*)"/) {
                my $gone = $1;
                delete @hidden{grep { $hidden{$_}{group} eq $gone } keys %hidden};
                %ended_group = ();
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
            if ($line =~ /\A\d*\^running/ || $line =~ /\A\*running,/) {
                # The program runs: GDB answers nothing more until it stops.
                $editor_running = 1;
                $out .= $answer_running->();
            }
        }
        $out .= $answer_running->() if $out ne '' || !$midline;
        # A line without its end yet waits for it if it may be a *stopped record, or a result record,
        # which may be a reply to drop.
        (my $rest = $buffer) =~ s/\A\d*//;
        if ($buffer ne '' && index('*stopped,', $rest) != 0 && index($rest, '*stopped,') != 0 && $rest !~ /\A\^/) {
            $out .= $buffer;
            $buffer = '';
        }
        $end_if_running->();
        $resend->();
        $to_editor->($out);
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

# A -thread-info reply without the threads that have ended (MI only): GDB still lists a QNX thread that
# ended, as GDB on QNX reports no thread exited while the program runs (only when it ends), and can't
# read its registers, so its frame has addr="<unavailable>". VS Code's debugger can't read that
# address, and ended the session at the stop: "Error while trying to enter break state. Debugging
# will now stop." The thread is gone on QNX, so the editor isn't told of it, nor given it as the
# current thread (current-thread-id is left out then, as GDB leaves it out when it has none). In list
# context, also the GDB ids of the threads left out.
sub without_ended_threads {
    my ($line) = @_;
    return $line if index($line, 'addr="<unavailable>"') < 0;
    my ($head, $list) = $line =~ /\A(\d*\^done,threads=\[)(.*)\z/s or return $line;
    # The list's entries, each {...} with its nested frame and arguments, up to the list's ].
    my (@kept, @ended, $entry, $depth, $quoted, $escaped);
    ($entry, $depth, $quoted, $escaped) = ('', 0, 0, 0);
    my $end;
    for my $i (0 .. length($list) - 1) {
        my $c = substr($list, $i, 1);
        if ($quoted) {
            $entry .= $c;
            if ($escaped) { $escaped = 0 } elsif ($c eq '\\') { $escaped = 1 } elsif ($c eq '"') { $quoted = 0 }
            next;
        }
        if ($depth == 0) {
            if ($c eq ']') { $end = $i; last }
            next if $c eq ',';
        }
        $entry .= $c;
        if ($c eq '"') { $quoted = 1 }
        elsif ($c eq '{') { $depth++ }
        elsif ($c eq '}' && --$depth == 0) {
            if ($entry =~ /\A\{id="(\d+)",[^{]*?frame=\{level="\d+",addr="<unavailable>"/) {
                push @ended, $1;
            } else {
                push @kept, $entry;
            }
            $entry = '';
        }
    }
    return $line unless defined $end && $depth == 0 && $entry eq '';
    my $rest = substr($list, $end);
    my %ended = map { $_ => 1 } @ended;
    $rest =~ s/,current-thread-id="(\d+)"// if $rest =~ /\A\],current-thread-id="(\d+)"/ && $ended{$1};
    my $out = $head . join(',', @kept) . $rest;
    return wantarray ? ($out, @ended) : $out;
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
        return interrupt() . "$1-gdb-set confirm off\n";
    }
    if ($info_write && $line =~ /^(\d*)-thread-info\b(.*)$/) {
        # Under a token of qnx-mac's own, which holds the editor's (see editor_token).
        my ($token, $arguments) = ("${own}7" . ($1 eq '' ? '0' : "1$1"), $2);
        my ($thread, $select) = thread_named($arguments);
        syswrite($info_write, "$token\t" . ($thread // '-') . "\t" . ($select // '') . "\n");
        return "$token-thread-info$arguments\n";
    }
    if ($exit_write) {
        my $start = starts_or_attaches($line);
        $launched = $start eq 'run' ? 1 : 0 if defined $start;
    }
    if ($line =~ /^\d*-gdb-exit\b/) {
        end_session();
        return kill_program() . $line;
    }
    return $line;
}

# Whether an editor's MI line starts a program ('run'), attaches to a process or detaches from one
# ('attach'), or neither (undef): GDB's MI commands, and the CLI commands as MI takes them, with or
# without -interpreter-exec console. GDB takes a prefix of a CLI command's name too; these are the
# names and the short forms its help gives (r, at, det).
sub starts_or_attaches {
    my ($line) = @_;
    $line =~ s/\A\d*//;
    return 'run' if $line =~ /\A-exec-run\b/;
    return 'attach' if $line =~ /\A-target-(?:attach|detach)\b/;
    my $cli = $line;
    $cli = $1 if $line =~ /\A-interpreter-exec\s+(?:--\S+(?:\s+\d+)?\s+)*console\s+"((?:[^"\\]|\\.)*)"/;
    return undef if $cli =~ /\A-/;
    return 'run' if $cli =~ /\A\s*(?:r|run|start|starti)(?:\s|\z)/;
    return 'attach' if $cli =~ /\A\s*(?:at|attach|det|detach)(?:\s|\z)/;
    return undef;
}

# The thread a -thread-info request names, '' for all of them, or undef for arguments not understood
# here (GDB answers those itself); and the thread its --thread option selects, '' for none. MI's
# --thread and --frame options select, they don't filter; GDB refuses --frame without --thread.
sub thread_named {
    my @words = split ' ', $_[0];
    my (@rest, %option);
    while (@words) {
        my $word = shift @words;
        if ($word =~ /\A--(thread|frame)\z/) {
            my $name = $1;
            return undef unless @words && $words[0] =~ /\A\d+\z/;
            $option{$name} = shift @words;
        } else {
            push @rest, $word;
        }
    }
    return undef if defined $option{frame} && !defined $option{thread};
    my $select = $option{thread} // '';
    return ('', $select) unless @rest;
    return @rest == 1 && $rest[0] =~ /\A[1-9]\d*\z/ ? ($rest[0], $select) : undef;
}

# The editor's token in qnx-mac's token for its -thread-info: 0 for none, or 1 and the editor's.
sub editor_token {
    my ($token) = @_;
    return $token =~ /\A${own}71(\d*)\z/ ? $1 : '';
}

# The command that kills a program GDB started, once, before the session ends; nothing otherwise.
sub kill_program {
    return '' unless $launched && !$kill_sent;
    $kill_sent = 1;
    return "${own}6kill\n";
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
# GDB ends at the end of its input, after it has read this.
syswrite(STDOUT, kill_program());
