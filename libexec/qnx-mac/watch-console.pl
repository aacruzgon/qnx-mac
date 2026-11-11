#!/usr/bin/perl
# Follows a QNX serial console log written by QEMU, started by `qnx-mac run`. Prints the program's
# output (the lines between the run's start and exit markers) as it arrives and exits with the
# program's exit status.
#
# Usage: watch-console.pl <log> <token> <qemu pid> <timeout seconds> <console 0|1> <json 0|1> [<start>]
#   console 1 also prints the boot messages; json 1 prints one JSON object at the end instead.
#   The timeout counts from <start> (seconds since the epoch), or from when the watcher starts.
# Exit status: the program's, or 124 on timeout, or 125 if QEMU stopped before the program finished.
use strict;
use warnings;
use Time::HiRes qw(time sleep);
use Encode ();

my ($log, $token, $qemu_pid, $timeout, $console, $json, $start) = @ARGV;
$| = 1;

# With --json, the one result this watcher owes must come out even if it fails.
$SIG{__DIE__} = sub {
    return unless $json;
    my $message = $_[0];
    $message =~ s/\s+\z//;
    $message =~ s/(["\\])/\\$1/g;
    $message =~ s/([\x00-\x1f])/sprintf('\\u%04x', ord $1)/ge;
    print qq({"ok":false,"exit_code":126,"error":"$message"}\n);
    exit 126;
};

my $begin = time;
$start //= $begin;
my ($booted_at, $status, $failure);
my (@recent, @output);
my $buffer = '';
my $fh;

# The console gives bytes and JSON must be UTF-8, so bytes that aren't valid UTF-8 become U+FFFD.
sub json_string {
    my $s = Encode::decode('UTF-8', $_[0], Encode::FB_DEFAULT);
    $s =~ s/(["\\])/\\$1/g;
    $s =~ s/\n/\\n/g;
    $s =~ s/\t/\\t/g;
    $s =~ s/([\x00-\x1f])/sprintf('\\u%04x', ord $1)/ge;
    return Encode::encode('UTF-8', qq("$s"));
}

sub handle_line {
    my ($line) = @_;
    $line =~ s/\r+$//;    # the console ends lines with \r\n
    if (!defined $booted_at) {
        if (index($line, "$token start") >= 0) {
            $booted_at = time;
            printf STDERR "qnx-mac: QNX booted in %.0fs, running the program\n", $booted_at - $begin
                unless $json;
            return;
        }
        print "$line\n" if $console && !$json;
        push @recent, $line;
        shift @recent if @recent > 30;
        return;
    }
    my $at = index($line, "$token exit ");
    if ($at >= 0) {
        my $before = substr($line, 0, $at);
        if ($before ne '') {
            push @output, $before;
            print "$before\n" unless $json;
        }
        ($status) = substr($line, $at + length("$token exit ")) =~ /(\d+)/;
        $status = 255 if !defined $status || $status > 255;
        return;
    }
    push @output, $line;
    print "$line\n" unless $json;
}

while (!defined $status) {
    if (!$fh && -e $log) {
        open($fh, '<', $log) or die "qnx-mac: cannot read $log: $!\n";
    }
    my $got = 0;
    if ($fh) {
        my $chunk;
        while (read($fh, $chunk, 65536)) {
            $got = 1;
            $buffer .= $chunk;
            while ($buffer =~ s/^([^\n]*)\n//) {
                handle_line($1);
                last if defined $status;
            }
            last if defined $status;
        }
        seek($fh, 0, 1);    # clear EOF so later writes are read
    }
    last if defined $status;
    if (time - $start > $timeout) {
        # Show output the program wrote without a final newline before it stopped responding.
        handle_line($buffer) if defined $booted_at && $buffer ne '';
        $failure = defined $booted_at ? "the program didn't finish within ${timeout}s"
                                      : "QNX didn't finish booting within ${timeout}s";
        $status = 124;
        last;
    }
    if (!$got && !kill(0, $qemu_pid)) {
        handle_line($buffer) if $buffer ne '';
        last if defined $status;
        $failure = defined $booted_at ? "QEMU stopped before the program finished"
                                      : "QEMU stopped before QNX finished booting";
        $status = 125;
        last;
    }
    sleep 0.1 unless $got;
}

# QNX's shell reports a program killed by signal N as status 128 + N. A program can also exit with
# such a status itself, so the name is only probable. The numbers are QNX's, from <signal.h>.
my @signal_names = (undef, qw(SIGHUP SIGINT SIGQUIT SIGILL SIGTRAP SIGABRT SIGEMT SIGFPE SIGKILL
    SIGBUS SIGSEGV SIGSYS SIGPIPE SIGALRM SIGTERM SIGUSR1 SIGUSR2 SIGCHLD SIGPWR SIGWINCH SIGURG
    SIGPOLL SIGSTOP SIGTSTP SIGCONT SIGTTIN SIGTTOU SIGVTALRM SIGPROF SIGXCPU SIGXFSZ SIGDOOM));
@signal_names[41, 56] = qw(SIGRTMIN SIGRTMAX);
$signal_names[$_] = 'SIGRTMIN+' . ($_ - 41) for 42 .. 55;
my $signal = !defined $failure && $status > 128 ? $signal_names[$status - 128] : undef;

my $end = time;
if ($json) {
    my @fields = (
        '"ok":' . ($status == 0 ? 'true' : 'false'),
        "\"exit_code\":$status",
        '"signal":' . (defined $signal ? json_string($signal) : 'null'),
        sprintf('"boot_seconds":%s', defined $booted_at ? sprintf('%.1f', $booted_at - $begin) : 'null'),
        sprintf('"run_seconds":%s', defined $booted_at ? sprintf('%.1f', $end - $booted_at) : 'null'),
        '"output":' . json_string(join("\n", @output)),
    );
    if (defined $failure) {
        push @fields, '"error":' . json_string($failure);
        push @fields, '"console_tail":' . json_string(join("\n", @recent)) unless defined $booted_at;
    }
    print '{' . join(',', @fields) . "}\n";
} elsif (defined $failure) {
    print STDERR "qnx-mac: $failure\n";
    if (!defined $booted_at && !$console && @recent) {
        print STDERR "qnx-mac: last console lines:\n";
        print STDERR "  $_\n" for @recent;
    }
} else {
    printf STDERR "qnx-mac: exit status %d%s after %.1fs\n", $status,
        defined $signal ? " (probably $signal)" : '', $end - $booted_at;
}
exit $status;
