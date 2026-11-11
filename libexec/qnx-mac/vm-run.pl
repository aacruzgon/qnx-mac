#!/usr/bin/perl
# Runs a program in the persistent QNX VM started by `qnx-mac vm start`, over SSH: copies the staged
# files to a directory of their own, runs the program, returns its output and status, and removes
# the directory afterwards, also after a failure. Used by `qnx-mac run`.
#
# Usage: vm-run.pl <json 0|1> <timeout seconds> <start> <qemu pid> <stage dir> <remote dir>
#                  <token> <remote command> <port> <ssh option...>
# The timeout counts from <start>, in seconds since the epoch. The remote command must print
# "<token> exit <status>" as its last line on standard error, and write its own process id to
# <remote dir>/.qnx-mac-pid.
# Exit status: the program's, or 124 (timeout: the program is killed, the VM stays up), 125 (QEMU
# stopped), 126 (qnx-mac couldn't run the program) or 130 (interrupted).
use strict;
use warnings;
use File::Basename ();
use lib File::Basename::dirname(__FILE__);
use IO::Select;
use POSIX ();
use Time::HiRes qw(time sleep);
use RunResult qw(json_string signal_name);

my ($json, $timeout, $start, $qemu_pid, $stage, $remote_dir, $token, $remote_command, $port, @ssh_options) = @ARGV;
my $host = 'root@127.0.0.1';
$| = 1;

$SIG{__DIE__} = sub {
    return unless $json;
    print '{"ok":false,"exit_code":126,"vm":"persistent","error":', json_string($_[0]), "}\n";
    exit 126;
};

my $interrupted = 0;
$SIG{INT} = $SIG{TERM} = sub { $interrupted = 1 };

my ($status, $failure, $signal, $program_started);
my ($stdout, $stderr, $merged, $stderr_line) = ('', '', '', '');
my $deadline = $start + $timeout;
my $deploy_started = time;

sub ssh_argv { return ('ssh', '-p', $port, '-T', @ssh_options, $host, @_); }

# Runs a command with a deadline and standard error collected. Returns its exit status, or undef
# if it had to be killed.
sub run_until {
    my ($limit, $err_ref, @command) = @_;
    pipe(my $r, my $w) or die "qnx-mac: pipe: $!\n";
    my $child = fork() // die "qnx-mac: fork: $!\n";
    if ($child == 0) {
        close $r;
        open(STDIN, '<', '/dev/null') or POSIX::_exit(126);
        open(STDOUT, '>', '/dev/null') or POSIX::_exit(126);
        open(STDERR, '>&', $w) or POSIX::_exit(126);
        exec(@command) or POSIX::_exit(127);
    }
    close $w;
    my $select = IO::Select->new($r);
    my $text = '';
    while ($select->count) {
        my $left = $limit - time;
        last if $left <= 0 || $interrupted;
        my @ready = $select->can_read($left < 0.1 ? $left : 0.1);
        for my $fh (@ready) {
            my $n = sysread($fh, my $chunk, 65536);
            if ($n) { $text .= $chunk } else { $select->remove($fh) }
        }
    }
    if ($select->count) {
        kill 'TERM', $child;
        sleep 0.2;
        kill 'KILL', $child;
    }
    waitpid($child, 0);
    $$err_ref = $text if $err_ref;
    return ($? == 0 || ($? & 127) == 0) && !$select->count ? ($? >> 8) : undef;
}

# A connection that ended before the VM's SSH server took it up. Under load this happens, so such
# steps are tried again; they are safe to repeat, since nothing has run yet.
sub is_transient {
    return $_[0] =~ /kex_exchange_identification|Connection reset|Connection closed|Connection timed out|lost connection|Broken pipe/i;
}

# Copies the staged directory to its unique remote path. Returns 1 if that worked.
sub deploy {
    my $err = '';
    my $code;
    for my $attempt (1 .. 4) {
        # A failed attempt may have left part of the directory, and scp copies into an existing one.
        run_until($deadline, undef, ssh_argv("rm -rf '$remote_dir'")) if $attempt > 1;
        $code = run_until($deadline, \$err, 'scp', '-O', '-q', '-r', '-P', $port, @ssh_options, $stage, "$host:$remote_dir");
        last if defined $code && $code == 0;
        last unless is_transient($err) && !$interrupted && time < $deadline;
        sleep 0.5 * $attempt;
    }
    return 1 if defined $code && $code == 0;
    if (!defined $code && !$interrupted) {
        $failure = "couldn't copy the program to the VM within ${timeout}s";
        $status = 124;
        return 0;
    }
    if ($interrupted) { $status = 130; $failure = "interrupted"; return 0 }
    $err =~ s/\s+\z//;
    if (!kill(0, $qemu_pid)) {
        $failure = "QEMU stopped before the program finished";
        $status = 125;
    } else {
        $failure = "couldn't copy the program to the VM" . ($err ne '' ? ": $err" : '');
        $status = 126;
    }
    return 0;
}

# Kills the program and everything it started (their process group), then removes the deploy
# directory. A program killed this way leaves its status to the caller.
sub stop_remote_program {
    my $quoted = $remote_dir;
    my $command = 'p=$(cat ' . "'$quoted/.qnx-mac-pid'" . ' 2>/dev/null);'
        . ' if [ -n "$p" ]; then kill -KILL -- "-$p" 2>/dev/null; kill -KILL "$p" 2>/dev/null; fi;'
        . " rm -rf '$quoted'";
    run_until(time + 10, undef, ssh_argv($command));
}

sub on_stdout {
    my ($chunk) = @_;
    $stdout .= $chunk;
    $merged .= $chunk;
    print $chunk unless $json;
}

# Standard error, one line at a time, so that the final status line can be found.
sub on_stderr_line {
    my ($line) = @_;
    my $at = index($line, "$token exit ");
    if ($at >= 0) {
        my ($code) = substr($line, $at + length("$token exit ")) =~ /(\d+)/;
        $status = defined $code ? ($code > 255 ? 255 : $code + 0) : 255;
        my $before = substr($line, 0, $at);
        $line = $before;
        return if $line eq '';
    }
    $stderr .= $line;
    $merged .= $line;
    print STDERR $line unless $json;
}

sub on_stderr {
    $stderr_line .= $_[0];
    while (!defined $status && $stderr_line =~ s/^([^\n]*\n)//) {
        on_stderr_line($1);
    }
}

sub start_ssh {
    pipe(my $out_r, my $out_w) or die "qnx-mac: pipe: $!\n";
    pipe(my $err_r, my $err_w) or die "qnx-mac: pipe: $!\n";
    my $ssh = fork() // die "qnx-mac: fork: $!\n";
    if ($ssh == 0) {
        close $out_r;
        close $err_r;
        open(STDIN, '<', '/dev/null') or POSIX::_exit(126);
        open(STDOUT, '>&', $out_w) or POSIX::_exit(126);
        open(STDERR, '>&', $err_w) or POSIX::_exit(126);
        exec(ssh_argv($remote_command)) or POSIX::_exit(127);
    }
    close $out_w;
    close $err_w;
    return ($out_r, $err_r, $ssh);
}

sub run_program {
    my ($out_r, $err_r, $ssh) = start_ssh();
    $program_started = time;
    return launch($out_r, $err_r, $ssh);
}

sub launch {
    my ($out_r, $err_r, $ssh, $attempt) = @_;
    $attempt //= 1;
    my $select = IO::Select->new($out_r, $err_r);
    while (!defined $status && $select->count) {
        my $now = time;
        if ($interrupted) {
            stop_remote_program();
            $status = 130;
            $failure = "interrupted";
            last;
        }
        if ($now >= $deadline) {
            stop_remote_program();
            $failure = "the program didn't finish within ${timeout}s";
            $status = 124;
            last;
        }
        for my $fh ($select->can_read(0.1)) {
            my $n = sysread($fh, my $chunk, 65536);
            if (!$n) {
                $select->remove($fh);
            } elsif ($fh == $out_r) {
                on_stdout($chunk);
            } else {
                on_stderr($chunk);
            }
        }
    }
    kill 'TERM', $ssh;
    waitpid($ssh, 0);
    if (!defined $status) {
        # The connection ended without the program's status.
        if ($stderr_line ne '') { on_stderr_line($stderr_line); $stderr_line = '' }
        # Refused before the program started: try again, if there's time left.
        if ($stdout eq '' && is_transient($stderr) && $attempt < 4 && !$interrupted && time < $deadline) {
            sleep 0.5 * $attempt;
            ($stderr, $merged, $stderr_line) = ('', '', '');
            return launch(start_ssh(), $attempt + 1);
        }
        if ($interrupted) {
            stop_remote_program();
            $status = 130;
            $failure = "interrupted";
        } elsif (!kill(0, $qemu_pid)) {
            $failure = "QEMU stopped before the program finished";
            $status = 125;
        } else {
            stop_remote_program();
            my $last = $stderr =~ /([^\n]+)\n*\z/ ? $1 : '';
            $failure = 'lost the connection to the VM' . ($last ne '' ? ": $last" : '');
            $status = 126;
        }
    }
}

if (deploy()) {
    run_program();
} elsif (!defined $status) {
    $status = 126;
    $failure = "couldn't copy the program to the VM";
}
# The remote command removed the directory itself when the program finished. On a failure before the
# program's status came back, remove whatever is left, if the VM is still there.
run_until(time + 10, undef, ssh_argv("rm -rf '$remote_dir'")) if defined $failure && $status != 125;

$signal = !defined $failure ? signal_name($status) : undef;
my $end = time;
my $run_seconds = defined $program_started ? $end - $program_started : undef;

if ($json) {
    for my $text (\$merged, \$stdout, \$stderr) { $$text =~ s/\n\z// }
    my @fields = (
        '"ok":' . ($status == 0 ? 'true' : 'false'),
        "\"exit_code\":$status",
        '"signal":' . (defined $signal ? json_string($signal) : 'null'),
        '"vm":"persistent"',
        sprintf('"boot_seconds":0.0'),
        sprintf('"run_seconds":%s', defined $run_seconds ? sprintf('%.1f', $run_seconds) : 'null'),
        sprintf('"deploy_seconds":%.2f', (defined $program_started ? $program_started : $end) - $deploy_started),
        '"output":' . json_string($merged),
        '"stdout":' . json_string($stdout),
        '"stderr":' . json_string($stderr),
    );
    push @fields, '"error":' . json_string($failure) if defined $failure;
    print '{' . join(',', @fields) . "}\n";
} elsif (defined $failure) {
    print STDERR "qnx-mac: $failure\n";
} else {
    printf STDERR "qnx-mac: exit status %d%s after %.1fs\n", $status,
        defined $signal ? " (probably $signal)" : '', $end - $program_started;
}
exit $status;
