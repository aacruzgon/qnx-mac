# What the two `qnx-mac run` back ends share: watch-console.pl (a one-shot boot, read from the
# console) and vm-run.pl (a running VM, over SSH).
package RunResult;
use strict;
use warnings;
use Encode ();
use Exporter 'import';
our @EXPORT_OK = qw(json_string signal_name);

# Bytes to a JSON string. Program output is bytes and JSON must be UTF-8, so bytes that aren't valid
# UTF-8 become U+FFFD, and control characters are escaped.
sub json_string {
    my $s = Encode::decode('UTF-8', $_[0], Encode::FB_DEFAULT);
    $s =~ s/(["\\])/\\$1/g;
    $s =~ s/\n/\\n/g;
    $s =~ s/\t/\\t/g;
    $s =~ s/([\x00-\x1f])/sprintf('\\u%04x', ord $1)/ge;
    return Encode::encode('UTF-8', qq("$s"));
}

# QNX's shell reports a program killed by signal N as status 128 + N. A program can also exit with
# such a status itself, so the name is only probable. The numbers are QNX's, from <signal.h>.
my @signal_names = (undef, qw(SIGHUP SIGINT SIGQUIT SIGILL SIGTRAP SIGABRT SIGEMT SIGFPE SIGKILL
    SIGBUS SIGSEGV SIGSYS SIGPIPE SIGALRM SIGTERM SIGUSR1 SIGUSR2 SIGCHLD SIGPWR SIGWINCH SIGURG
    SIGPOLL SIGSTOP SIGTSTP SIGCONT SIGTTIN SIGTTOU SIGVTALRM SIGPROF SIGXCPU SIGXFSZ SIGDOOM));
@signal_names[41, 56] = qw(SIGRTMIN SIGRTMAX);
$signal_names[$_] = 'SIGRTMIN+' . ($_ - 41) for 42 .. 55;

sub signal_name {
    my ($status) = @_;
    return $status > 128 ? $signal_names[$status - 128] : undef;
}

1;
