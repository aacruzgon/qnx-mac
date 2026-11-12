#!/usr/bin/perl
# Runs a program in the persistent QNX VM started by `qnx-mac vm start`, over SSH: copies the staged
# files to a directory of their own, runs the program, returns its output and status, and removes
# the directory afterwards, also after a failure. Used by `qnx-mac run`.
#
# Usage: vm-run.pl run|stop <json 0|1> <timeout seconds> <start> <qemu pid> <run dir> <remote dir>
#                  <token> <remote command> <port> <ssh option...>
# run copies <run dir>/files to <remote dir> and runs the program; stop only stops a program that an
# earlier vm-run.pl run, killed outright, left on QNX. The timeout counts from <start>, in seconds
# since the epoch. The remote command must print "<token> exit <status> <program's process id>" as its
# last line on standard error, write its own process id to <remote dir>/.qnx-mac-shell and the
# program's, which leads a process group of its own, to <remote dir>/.qnx-mac-pid. Just before it gives its result,
# vm-run.pl creates <run dir>/result, so that qnx-mac can tell when it was killed before that.
# With json 1, QNX_MAC_RUN_MAX_OUTPUT, if set, bounds each output field (qnx-mac run --max-output).
# When a signal for which dumper writes a core ends the program, its core is copied into the core
# store and removed from QNX, within the timeout (CoreStore.pm; QNX_MAC_RUN_CORE_STORE, empty for
# --no-core, and QNX_MAC_CORE_RUN, the run's description, come from qnx-mac run).
# Exit status: the program's, or 124 (timeout: the program is killed, the VM stays up), 125 (QEMU
# stopped), 126 (qnx-mac couldn't run the program), or 130, 143 or 129 (interrupted by SIGINT,
# SIGTERM or SIGHUP: the program is killed), or 141 (standard output closed, its reader gone: the
# run stops at the first write that fails, or the result couldn't be printed). If the process that started it dies, it kills the
# program and exits without a result, since nobody is left to read one.
use strict;
use warnings;
use File::Basename ();
use lib File::Basename::dirname(__FILE__);
use IO::Select;
use POSIX ();
use Time::HiRes qw(time sleep);
use RunResult qw(json_string signal_name);
use CoreStore ();

my ($mode, $json, $timeout, $start, $qemu_pid, $run_dir, $remote_dir, $token, $remote_command, $port, @ssh_options) = @ARGV;
my $stage = "$run_dir/files";
my $state_file = File::Basename::dirname($run_dir) . '/state';
my $host = 'root@127.0.0.1';
$| = 1;

# A failure of this script is qnx-mac's (126), and still gives its one result.
$SIG{__DIE__} = sub {
    return if $^S;    # inside an eval
    if (open(my $mark, '>', "$run_dir/result")) { close $mark }
    return unless $json;
    print '{"ok":false,"exit_code":126,"vm":"persistent","error":', json_string($_[0]), "}\n";
    exit 126;
};

# A signal is only noted here; the loops below then stop the program on QNX and report it.
# SIGPIPE, from a write to a standard output whose reader is gone, is taken as an interrupt too:
# the run stops at the first write that fails, with 141.
my %signal_status = (INT => 130, TERM => 143, HUP => 129, PIPE => 141);
my $interrupted;
for my $name (keys %signal_status) {
    $SIG{$name} = sub { $interrupted //= $name };
}
my $parent = getppid();
sub orphaned { return getppid() != $parent }
sub stopping { return defined $interrupted || orphaned() }

my ($status, $failure, $signal, $program_started, $program_ended, $program_pid, $core);
# With --json the output is kept in files in <run dir> (RunResult::Spool), not in memory. What the
# messages and the retries need is kept here: whether there was standard output, and the end of
# standard error.
my ($spool, $stdout_seen, $stderr_tail, $stderr_line) = (undef, 0, '', '');
my $deadline = $start + $timeout;
my $deploy_started = time;

# Sets the result for a run cut short by a signal (or by the parent's death, which reports nothing).
sub interrupted_failure {
    $status = $signal_status{$interrupted // 'TERM'};
    $failure = !defined $interrupted || $interrupted eq 'INT' ? 'interrupted'
             : $interrupted eq 'PIPE' ? 'standard output was closed, so the run was stopped'
             : "interrupted by SIG$interrupted";
}

sub ssh_argv { return ('ssh', '-p', $port, '-T', @ssh_options, $host, @_); }

# In a child about to run ssh or scp: a process group of its own, so that Ctrl-C at the terminal
# reaches only this script, which then stops the program on QNX, and can't kill that cleanup.
sub own_group {
    POSIX::setpgid(0, 0);
    $SIG{$_} = 'DEFAULT' for keys %signal_status;
}

# Runs a command with a deadline and standard error collected. Returns its exit status, or undef
# if it had to be killed. Unless <interruptible> is 0, a signal or the parent's death cuts it short.
our $stdout_to;    # a file for run_until's command's standard output, instead of /dev/null
sub run_until {
    my ($limit, $err_ref, $interruptible, @command) = @_;
    pipe(my $r, my $w) or die "qnx-mac: pipe: $!\n";
    my $child = fork() // die "qnx-mac: fork: $!\n";
    if ($child == 0) {
        own_group();
        close $r;
        open(STDIN, '<', '/dev/null') or POSIX::_exit(126);
        open(STDOUT, '>', $stdout_to // '/dev/null') or POSIX::_exit(126);
        open(STDERR, '>&', $w) or POSIX::_exit(126);
        exec(@command) or POSIX::_exit(127);
    }
    close $w;
    my $select = IO::Select->new($r);
    my $text = '';
    while ($select->count) {
        my $left = $limit - time;
        last if $left <= 0 || ($interruptible && stopping());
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
        run_until($deadline, undef, 1, ssh_argv("rm -rf '$remote_dir'")) if $attempt > 1;
        $code = run_until($deadline, \$err, 1, 'scp', '-O', '-q', '-r', '-P', $port, @ssh_options, $stage, "$host:$remote_dir");
        last if defined $code && $code == 0;
        last unless is_transient($err) && !stopping() && time < $deadline;
        sleep 0.5 * $attempt;
    }
    return 1 if defined $code && $code == 0;
    if (stopping()) { interrupted_failure(); return 0 }
    if (!defined $code) {
        $failure = "couldn't copy the program to the VM within ${timeout}s";
        $status = 124;
        return 0;
    }
    $err =~ s/\s+\z//;
    if (vm_going(3)) {
        $failure = vm_stop_requested() ? "the persistent VM was stopped (qnx-mac vm stop) before the program started"
                                       : "QEMU stopped before the program started";
        $status = 125;
    } else {
        $failure = "couldn't copy the program to the VM" . ($err ne '' ? ": $err" : '');
        $status = 126;
    }
    return 0;
}

# Kills the program and everything it started (their process group), and the shell that runs it,
# then removes the deploy directory. A program killed this way leaves its status to the caller. The
# shell is stopped first, so that it can't start the program meanwhile; if it started it but hadn't
# yet written its process id, the program is found as the shell's child.
sub stop_remote_program {
    my $command = join(' ',
        qq{d='$remote_dir'; s=\$(cat "\$d/.qnx-mac-shell" 2>/dev/null);},
        q{if [ -n "$s" ]; then},
        q{kill -STOP "$s" 2>/dev/null;},
        q{p=$(cat "$d/.qnx-mac-pid" 2>/dev/null);},
        q{[ -n "$p" ] || p=$(pidin -F '%a %e' 2>/dev/null | awk -v s="$s" '$2 == s { print $1; exit }');},
        q{if [ -n "$p" ]; then kill -KILL -- "-$p" 2>/dev/null; kill -KILL "$p" 2>/dev/null; fi;},
        q{kill -KILL "$s" 2>/dev/null;},
        q{fi;},
        q{rm -rf "$d"});
    run_until(time + 10, undef, 0, ssh_argv($command));
}

# Whether qnx-mac vm stop is shutting the VM down: it marks the state "stopping", then removes it.
sub vm_stop_requested {
    open(my $f, '<', $state_file) or return 1;
    my $state = '';
    while (<$f>) { $state = $1 if /^state=(.*)/ }
    return $state eq 'stopping';
}

# Whether the VM is going away, after a lost connection: QEMU has stopped, or vm stop is shutting the
# guest down. QEMU is given a moment to finish exiting: up to <seconds> during a vm stop, else one.
sub vm_going {
    my ($seconds) = @_;
    my $requested = vm_stop_requested();
    my $until = time + ($requested ? $seconds : 1);
    sleep 0.1 while kill(0, $qemu_pid) && time < $until;
    return $requested || !kill(0, $qemu_pid);
}

sub on_stdout {
    my ($chunk) = @_;
    $stdout_seen = 1;
    if ($spool) { $spool->add('stdout', $chunk) } else { print $chunk }
}

# ssh's own notice when the VM goes away comes on the program's standard error. It is held back
# until more comes, which shows it was the program's; at a lost connection it is dropped. (ssh -q
# would also silence the messages that tell a connection refused under load, which is retried.)
my $held = '';
sub ssh_closed_notice { return $_[0] =~ /\AConnection to \S+ closed by remote host\.\r?\n?\z/ }

# Standard error, one line at a time, so that the final status line can be found.
sub on_stderr_line {
    my ($line) = @_;
    if ($held ne '') {
        my $h = $held;
        $held = '';
        emit_stderr($h);
    }
    if (ssh_closed_notice($line)) {
        $held = $line;
        return;
    }
    my $at = index($line, "$token exit ");
    if ($at >= 0) {
        my ($code, $pid) = substr($line, $at + length("$token exit ")) =~ /(\d+)(?: (\d+))?/;
        $status = defined $code ? ($code > 255 ? 255 : $code + 0) : 255;
        $program_pid = $pid;
        my $before = substr($line, 0, $at);
        $line = $before;
        return if $line eq '';
    }
    emit_stderr($line);
}

sub emit_stderr {
    my ($line) = @_;
    $stderr_tail = substr($stderr_tail . $line, -4096);
    if ($spool) { $spool->add('stderr', $line) } else { print STDERR $line }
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
        own_group();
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
    my $drain_until;
    while ($select->count) {
        # The status comes on standard error, maybe before the end of standard output: read that,
        # for a moment, up to the end.
        if (defined $status) {
            $drain_until //= time + 1;
            last if time >= $drain_until || !grep { $_ == $out_r } $select->handles;
        }
        my $now = time;
        if (stopping() && !defined $status) {
            stop_remote_program();
            interrupted_failure();
            last;
        }
        if ($now >= $deadline && !defined $status) {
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
        if (!$stdout_seen && is_transient($stderr_tail) && $attempt < 4 && !stopping() && time < $deadline) {
            sleep 0.5 * $attempt;
            ($stderr_tail, $stderr_line, $held) = ('', '', '');
            $spool->clear if $spool;
            return launch(start_ssh(), $attempt + 1);
        }
        if (stopping()) {
            stop_remote_program();
            interrupted_failure();
        } elsif (vm_going(3)) {
            # As when QEMU stops during a one-shot run.
            $failure = vm_stop_requested() ? "the persistent VM was stopped (qnx-mac vm stop) before the program finished"
                                           : "QEMU stopped before the program finished";
            $status = 125;
        } else {
            stop_remote_program();
            my $last = $stderr_tail =~ /([^\n]+)\n*\z/ ? $1 : '';
            $failure = 'lost the connection to the VM' . ($last ne '' ? ": $last" : '');
            $status = 126;
        }
    }
}

# After a crash: copies the program's core file from QNX into the core store, waiting up to 2 seconds
# for dumper to write it, and removes it from QNX once it is kept; with --no-core, only removes it.
# Sets $core, or leaves it undef if there is no core. The core is first renamed to <core>.run, which
# claims it: core pull, which claims the cores it takes the same way, then leaves it alone. If it
# can't be kept (an interrupt, the timeout, a store that can't take it), it gets its name back, and
# the result says where it is.
sub fetch_core {
    my ($store_dir, $run) = CoreStore::run_settings();
    my $name = CoreStore::run_name($run);
    return unless defined $name && defined $program_pid;
    my $qnx = "$CoreStore::qnx_dir/$name-$program_pid.core";
    my $wait = qq{f='$qnx'; i=0; while [ ! -f "\$f" ] && [ \$i -lt 20 ]; do sleep 0.1; i=\$((i + 1)); done; [ -f "\$f" ] || exit 3; };
    if ($store_dir eq '') {
        my $code = run_until($deadline, undef, 1, ssh_argv($wait . 'rm -f "$f"'));
        $core = { pid => $program_pid, skipped => '--no-core' } if defined $code && $code == 0;
        return;
    }
    my $local = "$run_dir/core";
    my $err = '';
    my $left = "it is still at $qnx on QNX: qnx-mac core pull copies it";
    my $give_back = sub { run_until(time + 10, undef, 0, ssh_argv("mv -f '$qnx.run' '$qnx'")) };
    my $code = do {
        local $stdout_to = $local;
        run_until($deadline, \$err, 1, ssh_argv($wait . 'mv -f "$f" "$f.run" 2>/dev/null || exit 3; exec cat "$f.run"'));
    };
    if (!defined $code) {
        unlink $local;
        $give_back->();
        if (stopping()) {
            interrupted_failure();
            $core = { pid => $program_pid, skipped => "the run was interrupted while the core file was copied from QNX; $left" };
            return;
        }
        $core = { pid => $program_pid, skipped => "the run's timeout (${timeout}s) ran out while the core file was copied from QNX; $left" };
        return;
    }
    if ($code == 3) { unlink $local; return }
    if ($code != 0) {
        unlink $local;
        $give_back->();
        $err =~ s/\s+\z//;
        $core = { pid => $program_pid, skipped => "couldn't copy it from QNX" . ($err ne '' ? ": $err" : '') . "; $left" };
        return;
    }
    $core = CoreStore::keep_run_core(core => $local, name => $name, pid => $program_pid, exit_code => $status,
        signal => signal_name($status), vm => 'persistent', qnx_path => $qnx, copies => $stage);
    if (defined $core->{id}) {
        run_until(time + 10, undef, 0, ssh_argv("rm -f '$qnx.run'"));
    } else {
        $give_back->();
        $core->{skipped} .= "; $left";
    }
}

if ($mode eq 'stop') {
    stop_remote_program();
    exit 0;
}
$spool = RunResult::Spool->new($run_dir, RunResult::max_output()) if $json;
if (deploy()) {
    run_program();
    $program_ended = time;
    fetch_core() if !defined $failure && CoreStore::dumper_status($status);
} elsif (!defined $status) {
    $status = 126;
    $failure = "couldn't copy the program to the VM";
}
# The remote command removed the directory itself when the program finished. On a failure before the
# program's status came back, remove whatever is left, if the VM is still there.
run_until(time + 10, undef, 0, ssh_argv("rm -rf '$remote_dir'")) if defined $failure && $status != 125;
# Whoever started this is gone, and so is the place a result would go.
if (orphaned()) {
    system('rm', '-rf', $run_dir);
    exit $status;
}
if (open(my $mark, ">", "$run_dir/result")) { close $mark }

$signal = !defined $failure ? signal_name($status) : undef;
my $signal_source = !defined $signal ? undef : $core ? 'core' : 'status';
my $end = time;
my $run_seconds = defined $program_started ? ($program_ended // $end) - $program_started : undef;

if ($json) {
    # Each output field is written straight from its file, without the last newline.
    $| = 0;
    print '{' . join(',',
        '"ok":' . ($status == 0 ? 'true' : 'false'),
        "\"exit_code\":$status",
        '"signal":' . (defined $signal ? json_string($signal) : 'null'),
        '"signal_source":' . (defined $signal_source ? json_string($signal_source) : 'null'),
        '"vm":"persistent"',
        sprintf('"boot_seconds":0.0'),
        sprintf('"run_seconds":%s', defined $run_seconds ? sprintf('%.1f', $run_seconds) : 'null'),
        sprintf('"deploy_seconds":%.2f', (defined $program_started ? $program_started : $end) - $deploy_started),
    );
    for my $name (qw(output stdout stderr)) {
        print ',';
        $spool->print_field(\*STDOUT, $name);
    }
    print ',"core":' . CoreStore::run_core_json($core);
    print ',"error":' . json_string($failure) if defined $failure;
    print "}\n";
} elsif (defined $failure) {
    print STDERR "qnx-mac: $failure\n";
    print STDERR CoreStore::run_report_text($core);
} else {
    printf STDERR "qnx-mac: exit status %d%s after %.1fs\n", $status,
        defined $signal ? ($core ? " ($signal)" : " (probably $signal)") : '', ($program_ended // $end) - $program_started;
    print STDERR CoreStore::run_report_text($core);
}
# A result its reader didn't take (gone before it was printed) is 141, as SIGPIPE gives, unless
# the run was interrupted first.
close(STDOUT) or !$!{EPIPE} or $interrupted //= 'PIPE';
exit(($interrupted // '') eq 'PIPE' ? $signal_status{PIPE} : $status);
