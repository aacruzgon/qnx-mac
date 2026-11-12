#!/usr/bin/perl
# Carries an editor's requests to GDB, and GDB's replies back, for `qnx-mac debug --interpreter`.
#
# Requests: GDB can't read its input while a program runs under pdebug (the qnx target is synchronous),
# so a request to pause or end the session would wait forever. This watches for those requests and
# tells GDB with a SIGINT, which makes it stop the program and read on, and passes the rest through.
# On end-of-file it does the same, and so on SIGUSR1, which qnx-mac sends when it gets a SIGINT.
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

my ($mode, $container, $gdb_output, $separator, @program_args) = @ARGV;
# Text, for the JSON they go into; a word that isn't UTF-8 stays as it is.
utf8::decode($_) for @program_args;
$| = 1;

# Each interrupt asked for here writes a byte to this pipe before GDB is signalled, so that the reply
# side knows of it by the time GDB reports the stop.
pipe(my $asked_read, my $asked_write) or die "qnx-mac: pipe: $!\n";
if (defined $gdb_output) {
    my $pid = fork() // die "qnx-mac: fork: $!\n";
    if ($pid == 0) {
        # GDB's input must see end-of-file when the editor's does: hold no copy of it.
        close(STDIN);
        close(STDOUT);
        close($asked_write);
        replies();
        exit 0;
    }
    # Standard output is the editor's: it must close when GDB's output does, so only the reply side
    # holds it.
    POSIX::close(3);
}
close($asked_read);
# Without the reply side, nobody reads the pipe.
undef $asked_write unless defined $gdb_output;
# GDB may be gone by the time an interrupt or a request is written: that is no error here.
$SIG{PIPE} = 'IGNORE';
$SIG{USR1} = sub { interrupt() };

sub interrupt {
    syswrite($asked_write, 'i') if $asked_write;
    # The request is handled by GDB once it has stopped the program. docker's messages, such as one
    # for a container that has already gone, are of no use to the editor.
    open(my $saved, '>&', \*STDOUT) or return;
    open(my $saved_err, '>&', \*STDERR) or return;
    open(STDOUT, '>', '/dev/null') or return;
    open(STDERR, '>', '/dev/null');
    system('docker', 'kill', '-s', 'INT', $container);
    open(STDOUT, '>&', $saved);
    open(STDERR, '>&', $saved_err);
}

sub replies {
    open(my $from_gdb, '<', $gdb_output) or exit 126;
    open(my $editor, '>&=', 3) or exit 126;
    my $flags = fcntl($asked_read, F_GETFL, 0);
    fcntl($asked_read, F_SETFL, $flags | O_NONBLOCK);
    my ($asked, $buffer) = (0, '');
    while (1) {
        my $n = sysread($from_gdb, my $chunk, 65536);
        if (!defined $n) {
            next if $!{EINTR};
            last;
        }
        last if $n == 0;
        if ($mode ne 'mi2') {
            syswrite($editor, $chunk) // exit 0;
            next;
        }
        $buffer .= $chunk;
        my $out = '';
        while ($buffer =~ s/\A([^\n]*\n)//) {
            my $line = $1;
            if ($line =~ /\A\d*\^done,/ && $line =~ /target-id="pid \d+ tid \d+"/) {
                $line =~ s/target-id="pid \d+ tid (\d+)"/target-id="Thread $1"/g;
            }
            if ($line =~ /\A\d*\*stopped,/) {
                while (sysread($asked_read, my $bytes, 64)) {
                    $asked += length $bytes;
                }
                if ($asked > 0) {
                    $asked--;
                    $line =~ s/\A(\d*\*stopped,reason="signal-received",)signal-name="0",signal-meaning="Signal 0"/$1signal-name="SIGINT",signal-meaning="Interrupt"/;
                }
            }
            $out .= $line;
        }
        # A line without its end yet waits for it if it may be a *stopped record.
        (my $rest = $buffer) =~ s/\A\d*//;
        if ($buffer ne '' && index('*stopped,', $rest) != 0 && index($rest, '*stopped,') != 0) {
            $out .= $buffer;
            $buffer = '';
        }
        syswrite($editor, $out) // exit 0 if $out ne '';
    }
    syswrite($editor, $buffer) if $buffer ne '';
}

my $buffer = '';
# -exec-interrupt itself is taken out of the stream: GDB would run it only once the program has already
# stopped. A harmless command takes its place, with the same token, so that the editor gets the ^done it
# waits for, in GDB's own output. (Passing it through also got ^done in tests on QNX 8.0; this keeps
# GDB from being asked to stop a program that is already stopped.)
sub mi_rewrite {
    my ($line) = @_;
    if ($line =~ /^(\d*)-exec-interrupt\b/) {
        interrupt();
        return "$1-gdb-set confirm off\n";
    }
    interrupt() if $line =~ /^\d*-gdb-exit\b/;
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

while (1) {
    my $n = sysread(STDIN, my $chunk, 65536);
    if (!defined $n) {
        next if $!{EINTR};
        last;
    }
    last unless $n;
    $buffer .= $chunk;
    if ($mode eq 'dap') { scan_dap() } else { scan_mi() }
}
interrupt();
