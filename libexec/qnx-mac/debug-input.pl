#!/usr/bin/perl
# Carries an editor's requests to GDB for `qnx-mac debug --interpreter`. GDB can't read its input while
# a program runs under pdebug (the qnx target is synchronous), so a request to pause or end the session
# would wait forever. This watches for those requests and tells GDB with a SIGINT, which makes it stop
# the program and read on, and passes the rest through. On end-of-file it does the same.
#
# Usage: debug-input.pl <mi2|dap> <container>   (standard input to standard output)
use strict;
use warnings;

my ($mode, $container) = @ARGV;
$| = 1;

sub interrupt {
    # The request is handled by GDB once it has stopped the program.
    open(my $saved, '>&', \*STDOUT) or return;
    open(STDOUT, '>', '/dev/null') or return;
    system('docker', 'kill', '-s', 'INT', $container);
    open(STDOUT, '>&', $saved);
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
        syswrite(STDOUT, $headers . $body) // exit 0;
        $need = 0;
        # A pause request stays with GDB: its DAP interface runs the program synchronously, and a SIGINT
        # at that point only prints "Quit" (see README). Ending the session does work.
        interrupt() if $body =~ /"command"\s*:\s*"(?:disconnect|terminate)"/;
    }
}

while (1) {
    my $n = sysread(STDIN, my $chunk, 65536);
    last unless $n;
    $buffer .= $chunk;
    if ($mode eq 'dap') { scan_dap() } else { scan_mi() }
}
interrupt();
