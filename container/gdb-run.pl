#!/usr/bin/perl
# Runs GDB for gdb-session.sh as a child process, and says how it ended, so that qnx-mac debug can tell
# a crash of GDB from GDB's own exit status.
#
# GDB must not be the container's first process (PID 1). When GDB crashes, its handler for the fatal
# signal raises the signal again, but Linux doesn't deliver a signal left at its default action to
# PID 1 from inside its container: abort() then ends GDB with status 127, and a SIGSEGV it raises itself
# leaves it running for ever. So qnx-mac starts the container with an init (docker run --init, tini),
# with TINI_KILL_PROCESS_GROUP=1: the init sends each signal for the container (Ctrl-C, an editor's
# pause, docker kill -s INT) to this process group, which is this process and GDB. GDB acts on it; this
# process only waits. The ssh that GDB runs for `target qnx | ...` has a session of its own, so it
# never gets them. Run without an init, as the container's first process, this passes the signals on
# to GDB itself.
#
# Usage: gdb-run.pl <GDB> <argument...>
# Environment: QNX_MAC_DEBUG_STATUS_FILE  if set, a file to write "signal <number>" to when GDB is ended
#                                          by a signal: qnx-mac reports a crash. Nothing is written for
#                                          an exit, whatever its status.
# Exits with GDB's status, or 128 + the signal's number when a signal ended it, as a shell reports it.
use strict;
use warnings;
use POSIX ();

my @command = @ARGV;
die "usage: gdb-run.pl <GDB> <argument...>\n" unless @command;
my $first = $$ == 1;
my $pid;
# Handlers, not 'IGNORE': an ignored signal would stay ignored in GDB after exec, and a handler goes back
# to the default there. Set before the fork, so that no signal ends this process before it waits.
for my $name (qw(INT TERM HUP QUIT)) {
    $SIG{$name} = sub { kill $name, $pid if $first && $pid };
}
$pid = fork() // die "qnx-mac: fork: $!\n";
if ($pid == 0) {
    exec { $command[0] } @command or print STDERR "qnx-mac: couldn't run $command[0]: $!\n";
    POSIX::_exit(126);
}
while (1) {
    my $got = waitpid($pid, 0);
    last if $got == $pid;
    next if $got == -1 && $!{EINTR};
    die "qnx-mac: waitpid: $!\n";
}
my $status = $?;
if (my $signal = $status & 127) {
    if (my $file = $ENV{QNX_MAC_DEBUG_STATUS_FILE}) {
        if (open(my $out, '>', $file)) {
            print $out "signal $signal\n";
            close($out);
        }
    }
    exit 128 + $signal;
}
exit $status >> 8;
