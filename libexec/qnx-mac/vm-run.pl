#!/usr/bin/perl
# Runs a program in the persistent QNX VM started by `qnx-mac vm start`, over SSH: copies the staged
# files to a directory of their own, runs the program, returns its output and status, and removes
# the directory afterwards, also after a failure. Used by `qnx-mac run` and `qnx-mac trace`.
#
# Usage: vm-run.pl run|trace|stop <json 0|1> <timeout seconds> <start> <qemu pid> <run dir> <remote dir>
#                  <token> <remote command> <port> <ssh option...>
# run copies <run dir>/files to <remote dir> and runs the program; stop only stops a program that an
# earlier vm-run.pl run, killed outright, left on QNX (and its tracelogger, with QNX_MAC_TRACE_KEV).
# trace runs it as run does, with the remote command also running tracelogger (qnx-mac trace), then
# copies the trace back, decodes it and converts it; see "Traces" below. The timeout counts from <start>, in seconds
# since the epoch. The remote command must print "<token> exit <status> <program's process id>" as its
# last line on standard error, write its own process id to <remote dir>/.qnx-mac-shell and the
# program's, which leads a process group of its own, to <remote dir>/.qnx-mac-pid. Just before it gives its result,
# vm-run.pl creates <run dir>/result, so that qnx-mac can tell when it was killed before that.
# With json 1, QNX_MAC_RUN_MAX_OUTPUT, if set, bounds each output field (qnx-mac run --max-output).
# When a signal for which dumper writes a core ends the program, its core is copied into the core
# store and removed from QNX, within the timeout (CoreStore.pm; QNX_MAC_RUN_CORE_STORE, empty for
# --no-core, and QNX_MAC_CORE_RUN, the run's description, come from qnx-mac run).
# With --memcheck (QNX_MAC_MEMCHECK, and the rest of Memcheck.pm's settings), librcheck's events file,
# QNX_MAC_MEMCHECK_QNX_FILE, is copied back after the program, without its per-call events and at most
# QNX_MAC_MEMCHECK_MAX bytes of it, and removed from QNX; librcheck's own lines are taken out of the
# program's standard error, and --memcheck-status's status replaces a 0 when there are findings.
# With --log (QNX_MAC_RUN_LOG=1), the remote command lists QNX's slog2 buffer sets before the program
# and, once it has ended, captures in QNX_MAC_RUN_LOG_FILE what it and its children wrote to the
# system log (Slog.pm's run_capture_script, QNX_MAC_RUN_LOG_AFTER); that file is copied back and
# removed, and becomes the result's log. After a timeout the capture is made then.
# With --coverage (QNX_MAC_COVERAGE_DIR, and the rest of Coverage.pm's settings), the profiles that
# the program wrote in QNX_MAC_COVERAGE_QNX_DIR are sent back after it, also after a timeout (which
# keeps continuous mode's counts), and removed from QNX; on the Mac they go into the coverage
# directory, which becomes the result's coverage. An interrupt removes them.
# The remote command says "<token> ended <status> <pid>" as soon as the program has ended: that is
# the program's status, and where the timeout and run_seconds stop. What follows (the capture, which
# has QNX_MAC_RUN_LOG_SECONDS on QNX, the group's kill, tracelogger's stop) must end with "<token>
# exit" within that and 30 seconds more; if it doesn't, the remote command is stopped, the status
# stays the program's, the log says why it is missing, and librcheck's events, complete since the
# program ended, are still read.
# UBSan's runtime reports on standard error become the result's ubsan. QNX_MAC_RUN_LIBS (paths, one
# per line) are runtime libraries that the program needs and QNX's image hasn't, installed once in
# the VM's QNX_MAC_RUN_LIBS_DIR, which the remote command puts on the library path; for --log,
# QNX_MAC_RUN_SLOG_READER is qnx-mac's reader of the system log, installed once in
# QNX_MAC_RUN_SLOG_DIR.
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
use Memcheck ();
use Slog ();
use Coverage ();
use VmKit ();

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

my ($status, $failure, $signal, $program_started, $program_ended, $program_pid, $core, $memcheck);
my $ubsan = Memcheck::Ubsan->new;
my $memcheck_file = Memcheck::enabled() ? $ENV{QNX_MAC_MEMCHECK_QNX_FILE} // '' : '';
# --coverage: the profiles' directory on QNX (when they are collected), the result, and the profile
# runtime's lines on the program's standard error.
my $coverage_on = Coverage::enabled();
my $coverage_dir = Coverage::collecting() ? Coverage::settings()->{qnx_dir} : '';
my ($coverage, $coverage_in, $coverage_why, @coverage_messages);
# run --log: the capture's file on QNX, and the result.
my $log_file = ($ENV{QNX_MAC_RUN_LOG} // '') eq '1' ? $ENV{QNX_MAC_RUN_LOG_FILE} // '' : '';
my $log_files = join(' ', Slog::run_capture_files($log_file));
# The most bytes of entries the capture holds; with its lists, 1 MB more is copied at most.
my $log_max = ($ENV{QNX_MAC_RUN_LOG_MAX} // '') =~ /\A[1-9][0-9]{0,11}\z/ ? $ENV{QNX_MAC_RUN_LOG_MAX} : 16777216;
my ($log, $log_install_error);
# How long the capture may take on QNX, and whether the remote command's end ("exit") came.
my $log_seconds = ($ENV{QNX_MAC_RUN_LOG_SECONDS} // '') =~ /\A[1-9][0-9]{0,3}\z/ ? $ENV{QNX_MAC_RUN_LOG_SECONDS} : 30;
my $after_seconds = ($log_file ne '' ? $log_seconds : 0) + 30;
# For tests only: QNX_MAC_TEST_AFTER_SECONDS replaces that time (0: at once), so that a test can
# reach it.
$after_seconds = $ENV{QNX_MAC_TEST_AFTER_SECONDS} if ($ENV{QNX_MAC_TEST_AFTER_SECONDS} // '') =~ /\A[0-9]{1,4}\z/;
# Whether the remote command said the program ended, and then that it was done ("exit"); whether the
# VM was going away when the program ended (vm stop's guest shutdown ends it with SIGTERM).
my ($ended, $exited, $after_cut, $ended_by_stop);
# The stop signal's number, when a stop signal stopped the program (its script says "<token> stopped
# <number>"): its status is then 128 + that, and qnx-mac ended it.
my $stopped;
# A run whose log can't be captured (qnx-mac's reader couldn't be built) says why.
$log = { entries => [], error => $ENV{QNX_MAC_RUN_LOG_ERROR} } if ($ENV{QNX_MAC_RUN_LOG} // '') eq '1' && ($ENV{QNX_MAC_RUN_LOG_ERROR} // '') ne '';

# Traces (qnx-mac trace). The remote command starts tracelogger, which writes QNX_MAC_TRACE_KEV in
# QNX's /dev/shmem (RAM), before the program, and writes its own process id to
# <remote dir>/.qnx-mac-tracelogger. If tracelogger can't start, the command prints
# "<token> trace-failed <status> <tracelogger's last line>" and ends before the program starts.
# Otherwise, once the program has ended, it stops tracelogger and prints "<token> trace <tracelogger's
# status> <its last line>" before the exit line. A status other than 0 is tracelogger's error: its
# last line says what it was. Whether tracelogger stopped by itself before the program ended
# (--max-mb, --seconds, a full /dev/shmem) is the trace's to say: the program's end isn't in it.
# Then the .kev file is copied to the Mac and removed from QNX, decoded with the argv in
# <run dir>/decode (traceprinter in the container, which writes <run dir>/trace.txt) and converted by
# trace-json.pl into QNX_MAC_TRACE_OUTPUT. The .kev file is removed from QNX however the run ends. A
# timeout tells tracelogger to stop before it kills the program, and still gives the trace: the state
# a hung program was in is what it shows. With QNX_MAC_TRACE_SYSTEM=1 there is no program: tracelogger itself is
# what runs, for --seconds.
my $trace_kev = $mode eq 'stop' || $mode eq 'trace' ? ($ENV{QNX_MAC_TRACE_KEV} // '') : '';
my $trace_system = ($ENV{QNX_MAC_TRACE_SYSTEM} // '') eq '1';
my ($trace_summary, $trace_error, $trace_kept, $trace_refused, $trace_logger_error, $timed_out);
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
our $while_growing; # with $stdout_to: the time limit moves to this many seconds after the file last grew,
our $growing_cap;   # but never past this time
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
    my $size = 0;
    while ($select->count) {
        if ($while_growing && defined $stdout_to) {
            my $now = -s $stdout_to // 0;
            if ($now > $size) {
                ($size, $limit) = ($now, time + $while_growing);
                $limit = $growing_cap if defined $growing_cap && $limit > $growing_cap;
            }
        }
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

# A connection that ended before the VM's SSH server took it up (VmKit.pm says how it shows). Under
# load this happens, so such steps are tried again; they are safe to repeat, since nothing has run yet.
sub is_transient { return VmKit::ssh_transient($_[0]) }

# Whether an ssh call that ended with <status> and said <err> (and, with <stdout file>, wrote nothing
# there) may be worth another connection: VmKit::ssh_retry. ssh says the same nothing for a
# connection lost after the command started, so what is tried again must be safe to repeat, or
# claimed (ssh_step).
sub retry_ssh {
    my ($code, $err, $stdout_file) = @_;
    return 0 if defined $stdout_file && (-s $stdout_file // 0) > 0;
    return VmKit::ssh_retry($code, $err);
}

# The shell text that starts attempt <n> of a claimed step: it makes the directory <claim>.<n> on
# QNX, and ends (126) if it can't. mkdir is atomic, so an attempt and the check of it (claim_attempt)
# can't both make it. A claim is beside the run's directory, where a program doesn't reach by
# accident. A step's stays there until the run's end: a step that removed it as it ended would let a
# check take it for one that never started, and run it again. The run's own command removes its
# claims as it ends, but only after the run's directory, without which no attempt can start the
# program again, and which the check looks for.
# When the directory isn't there either (a full or read-only /tmp), the attempt says why on standard
# error, as "<token> unclaimed <mkdir's message>" (claim_failure).
sub claim_prefix {
    my ($claim, $n) = @_;
    return qq{if ! qm=\$(mkdir '$claim.$n' 2>&1); then [ -d '$claim.$n' ] || echo "$token unclaimed \$qm" >&2; exit 126; fi; };
}

# What a failed claim's line (claim_prefix) in <text> says went wrong, or undef if there is none.
sub claim_failure {
    my ($text) = @_;
    return $text =~ /^\Q$token\E unclaimed ([^\n]*?)\r?$/m ? "qnx-mac couldn't mark its attempt as started ($1)" : undef;
}

# After attempt <n> of a claimed step failed with nothing to show: whether it never started, asked
# over a new connection that makes the attempt's directory itself, so that the attempt can't start
# later either. Returns "claimed" (it hadn't started: another attempt is safe), "started" (it had,
# or, with <dir>, <dir> is gone: the run's command ended, or no attempt can start the program now),
# "unclaimed <why>" (the directory can't be made: the attempt couldn't make it either), or "" (no
# connection could tell). The check is itself safe to repeat: a directory it made says so inside.
# The run's command can end between the check's tests: it removes <dir>, then its claims. So a claim
# the check could make is "claimed" only while <dir> is still there afterwards (the claim was gone
# because the command had removed it), and a claim that was there (mkdir: File exists) is never
# "unclaimed", even when it is gone when the check looks again.
sub claim_attempt {
    my ($claim, $n, $limit, $dir) = @_;
    my $check = join(' ', qq{c='$claim.$n';},
        (defined $dir ? (qq{if [ ! -d "\$c" ] && [ ! -d '$dir' ]; then echo started;},
                         qq{elif m=\$(mkdir "\$c" 2>&1); then if [ -d '$dir' ]; then : > "\$c/check"; echo claimed; else echo started; fi;},
                         q{elif [ -f "$c/check" ]; then echo claimed;},
                         qq{elif [ -d "\$c" ] || [ ! -d '$dir' ]; then echo started;})
            : (q{if m=$(mkdir "$c" 2>&1); then : > "$c/check"; echo claimed;},
               q{elif [ -f "$c/check" ]; then echo claimed; elif [ -d "$c" ]; then echo started;})),
        q{else case "$m" in *'File exists'*) echo started ;; *) echo "unclaimed $m" ;; esac; fi});
    my $said = "$run_dir/claim";
    for my $try (1 .. 3) {
        my $err = '';
        my $code = do {
            local $stdout_to = $said;
            local $while_growing;
            run_until($limit < time + 15 ? $limit : time + 15, \$err, 1, ssh_argv($check));
        };
        my $answer = '';
        if (open(my $f, '<', $said)) { $answer = <$f> // ''; close $f }
        unlink $said;
        return $1 if defined $code && $code == 0 && $answer =~ /\A(claimed|started|unclaimed [^\n]*)\n?\z/;
        last unless retry_ssh($code, $err) && !stopping() && time < $limit;
        sleep 0.5 * $try;
    }
    return '';
}

# Runs <command> over SSH as run_until does, and again when ssh failed with nothing to show
# (retry_ssh), up to 4 times within <limit>. Without <claim>, the command must be safe to run twice.
# With a <claim> (a path on QNX beside the run's directory, <remote dir>.claim.<step>), it runs once at
# most: each attempt starts with claim_prefix, and one that failed is tried again only if
# claim_attempt finds it never started. The claims stay until the run's end, when the last cleanup
# removes them all ($claims_made). <err> is a reference for standard error, which says why when ssh
# said nothing or the claim couldn't be made; <interruptible> as run_until's.
my $claims_made;
sub ssh_step {
    my (%a) = @_;
    my ($code, $err, $claimed);
    $claims_made = 1 if defined $a{claim};
    for my $attempt (1 .. 4) {
        $err = '';
        my $command = $a{command};
        $command = claim_prefix($a{claim}, $attempt) . $command if defined $a{claim};
        $code = run_until($a{limit}, \$err, $a{interruptible} // 1, ssh_argv($command));
        last unless retry_ssh($code, $err, $stdout_to) && $attempt < 4 && !stopping() && time < $a{limit};
        $claimed = defined $a{claim} ? claim_attempt($a{claim}, $attempt, $a{limit}) : '';
        last if defined $a{claim} && $claimed ne 'claimed';
        sleep 0.5 * $attempt;
    }
    if (defined $a{claim} && defined(my $why = claim_failure($err))) {
        $err = $why;
    } elsif (defined $code && $code == 255 && $err !~ /\S/) {
        $err = 'ssh failed without a message' . (($claimed // '') eq 'started' ? ', after the command had started'
            : ($claimed // '') =~ /\Aunclaimed (.*)/s ? ", and qnx-mac couldn't mark another attempt as started ($1)" : '');
    }
    ${ $a{err} } = $err if $a{err};
    return $code;
}

# Installs what the run needs on QNX and QNX's image hasn't, unless an earlier run did: the runtime
# libraries the program needs (QNX_MAC_RUN_LIBS) in QNX_MAC_RUN_LIBS_DIR, and for --log qnx-mac's
# reader of the system log (QNX_MAC_RUN_SLOG_READER) in QNX_MAC_RUN_SLOG_DIR. Each goes in a directory
# of this run's first, then moved into place, so that runs at once never see half of it; each use
# marks it, and versions that have gone unused for 30 days are removed (VmKit.pm). Returns 1 if they
# are there.
sub install_runtime {
    my @libs = grep { $_ ne '' } split /\n/, $ENV{QNX_MAC_RUN_LIBS} // '';
    return 0 unless install_kit($ENV{QNX_MAC_RUN_LIBS_DIR} // '', "UBSan's runtime", @libs);
    # The run goes on without the reader: its log says why it's missing.
    my $reader = $ENV{QNX_MAC_RUN_SLOG_READER} // '';
    return 1 if $reader eq '' || install_kit($ENV{QNX_MAC_RUN_SLOG_DIR} // '', "qnx-mac's reader of the system log",
        "$reader=qnx-mac-slog");
    return 0 if stopping() || $status == 124;
    $log_install_error = $failure;
    ($failure, $status) = (undef, undef);
    return 1;
}

# Installs <files> in <dir> on QNX, saying what they are, as install_runtime says. A file given as
# <path>=<name> is installed as <name>. Returns 1 if they are there.
sub install_kit {
    my ($dir, $what, @given) = @_;
    return 1 if $dir eq '';
    my $tmp = "$dir.$token";
    my (@files, $rename);
    for (@given) {
        my ($file, $name) = /\A(.*?)(?:=([^=\/]+))?\z/s;
        push @files, $file;
        $rename .= "mv -f '$tmp/" . File::Basename::basename($file) . "' '$tmp/$name' && " if defined $name;
    }
    $rename //= '';
    my $err = '';
    # Each step is safe to repeat (ssh_step): the last one finds the kit in place if an earlier try
    # of it put it there.
    my $code = ssh_step(limit => $deadline, err => \$err, command => VmKit::use_script(dir => $dir, token => $token) . ' exit $qnx_mac_kit');
    return 1 if defined $code && $code == 0;
    if (defined $code && $code == 1) {
        my $names = join(' and ', map { /=([^=\/]+)\z/ ? $1 : s{.*/}{}r } @given);
        print STDERR "qnx-mac: installing $what ($names) in the VM, once\n" unless $json;
        $code = ssh_step(limit => $deadline, err => \$err, command => "mkdir -p '$tmp'");
        for my $attempt (1 .. 4) {
            last unless defined $code && $code == 0 || $attempt > 1;
            $code = run_until($deadline, \$err, 1, 'scp', '-O', '-q', '-P', $port, @ssh_options, @files, "$host:$tmp/");
            last if defined $code && $code == 0 || !is_transient($err) || stopping() || time >= $deadline;
            sleep 0.5 * $attempt;
        }
        $code = ssh_step(limit => $deadline, err => \$err, command => join(' ',
            qq{[ -f '$dir/.complete' ] && [ ! -d '$tmp' ] || { ${rename}chmod 755 '$tmp'/* && touch '$tmp/.complete' || exit 1; };},
            VmKit::use_script(dir => $dir, token => $token, install => $tmp), 'exit $qnx_mac_kit'))
            if defined $code && $code == 0;
        return 1 if defined $code && $code == 0;
        run_until(time + 10, undef, 0, ssh_argv("rm -rf '$tmp'"));
    }
    if (stopping()) { interrupted_failure(); return 0 }
    $err =~ s/\s+\z//;
    $failure = !defined $code ? "couldn't install $what in the VM within ${timeout}s"
        : "couldn't install $what in the VM" . ($err ne '' ? ": $err" : '');
    $status = defined $code ? 126 : 124;
    return 0;
}

# Copies the staged directory to its unique remote path. Returns 1 if that worked.
sub deploy {
    return 0 unless install_runtime();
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
# Sets $program_pid if it wasn't known. A trace's tracelogger: when the trace is discarded (an
# interrupt, a lost connection), it is killed before anything else, so that nothing waits on it. When
# the trace is kept (a timeout, or what follows the program cut short: tracelogger's stop then had
# the 30 seconds after the program's end, ten times what a full 384 MB ring took to write on QNX),
# it is sent SIGINT, which makes it write what it holds, so that the trace ends with the program as
# it was; then the program is killed, and only then is tracelogger waited for, up to 10 seconds.
# The ssh command has longer than that, so that it can't be cut short with the program still
# running. librcheck's events (--memcheck) are kept for fetch_memcheck after a timeout, or once the
# program has ended (what came after it was cut short), and removed otherwise.
sub stop_remote_program {
    my ($keep_trace, $keep_events) = @_;
    my $logger = q{t=$(cat "$d/.qnx-mac-tracelogger" 2>/dev/null);};
    my ($before, $after) = ('', '');
    if ($trace_kev ne '' && $keep_trace) {
        $before = join(' ', $logger, q{[ -z "$t" ] || kill -INT "$t" 2>/dev/null;});
        $after = join(' ',
            q{if [ -n "$t" ]; then i=0;},
            q{while kill -0 "$t" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done;},
            q{kill -KILL "$t" 2>/dev/null; fi;});
    } elsif ($trace_kev ne '') {
        $before = join(' ', $logger, q{[ -z "$t" ] || kill -KILL "$t" 2>/dev/null;}, qq{rm -f '$trace_kev';});
    }
    my $command = join(' ',
        qq{d='$remote_dir';},
        $before,
        q{s=$(cat "$d/.qnx-mac-shell" 2>/dev/null);},
        q{if [ -n "$s" ]; then},
        q{kill -STOP "$s" 2>/dev/null;},
        # What the shell had started besides the program and tracelogger, each in a process group of
        # its own (set -m): run --log's reader, say, which would go on writing its file.
        q{for c in $(pidin -F '%a %e' 2>/dev/null | awk -v s="$s" '$2 == s { print $1 }'); do [ "$c" = "${t:-}" ] || kill -KILL "$c" 2>/dev/null; done;},
        q{p=$(cat "$d/.qnx-mac-pid" 2>/dev/null);},
        q{[ -n "$p" ] || p=$(pidin -F '%a %e' 2>/dev/null | awk -v s="$s" '$2 == s { print $1; exit }');},
        q{if [ -n "$p" ]; then echo "qnx-mac-pid $p" >&2; kill -KILL -- "-$p" 2>/dev/null; kill -KILL "$p" 2>/dev/null; fi;},
        q{kill -KILL "$s" 2>/dev/null;},
        q{fi;},
        $after,
        ($keep_events ? q{rm -rf "$d" "$d".claim.*} : q{rm -rf "$d" "$d".claim.* "$d.memcheck" "$d.memcheck.k" "$d.coverage"}));
    my $said = '';
    my $code = ssh_step(limit => time + 30, err => \$said, interruptible => 0, command => $command);
    # The program's process id, which only its exit line gives otherwise: after a timeout, the trace's
    # summary is about the program.
    $program_pid //= $1 if $said =~ /^qnx-mac-pid (\d+)$/m;
    # Whether the command ran: then the run's directory is gone, and no attempt can start the program.
    return defined $code && $code == 0;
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
# Why the run's attempt couldn't claim itself (claim_prefix's line), when it couldn't.
my $run_unclaimed;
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
    my $at_trace = $trace_kev ne '' ? index($line, "$token trace") : -1;
    if ($at_trace >= 0) {
        my $rest = substr($line, $at_trace + length("$token trace"));
        if ($rest =~ /^-failed (\d+) ?(.*?)\r?\n?\z/) {
            my ($code, $message) = ($1, $2);
            # QNX allows one trace logger at a time, and says so as "Resource busy".
            $failure = $message =~ /Resource busy/i
                ? 'tracelogger is already running in the VM (only one trace can be recorded at a time)'
                : "tracelogger couldn't start" . ($message ne '' ? ": $message" : " (status $code)");
            $status = 126;
            $trace_refused = 1;
        } elsif ($rest =~ /^ (\d+) ?(.*?)\r?\n?\z/ && $1 != 0) {
            $trace_logger_error = "tracelogger stopped with status $1" . ($2 ne '' ? ": $2" : '');
        }
        $line = substr($line, 0, $at_trace);
        return if $line eq '';
    }
    if (!defined $status && !$stdout_seen && defined(my $why = claim_failure($line))) {
        $run_unclaimed = $why;
        return;
    }
    my $at_stop = index($line, "$token stopped ");
    if ($at_stop >= 0 && !defined $status) {
        ($stopped) = substr($line, $at_stop + length("$token stopped ")) =~ /\A(\d+)/;
        $stopped = RunResult::stop_signal($stopped);
        $line = substr($line, 0, $at_stop);
        return if $line eq '';
    }
    for my $what ('ended', 'exit') {
        my $at = index($line, "$token $what ");
        next if $at < 0;
        my ($code, $pid) = substr($line, $at + length("$token $what ")) =~ /(\d+)(?: (\d+))?/;
        # The program's end: its status, and the end of its run time. The command's end: the rest
        # is done (its status is the same, for an older command that says only this).
        if (!defined $status) {
            $status = defined $code ? ($code > 255 ? 255 : $code + 0) : 255;
            $program_pid = $pid;
            $program_ended = time;
            $ended_by_stop = vm_stop_requested() || !kill(0, $qemu_pid) if $what eq 'ended';
        }
        $ended = 1;
        $exited = 1 if $what eq 'exit';
        $line = substr($line, 0, $at);
        return if $line eq '';
        last;
    }
    emit_stderr($line);
}

sub emit_stderr {
    my ($line) = @_;
    # librcheck's own lines (--memcheck) aren't the program's.
    return if $memcheck_file ne '' && Memcheck::librcheck_line($line);
    $ubsan->line($line);
    push @coverage_messages, $line if $coverage_dir ne '' && @coverage_messages < 20 && Coverage::runtime_line($line);
    $stderr_tail = substr($stderr_tail . $line, -4096);
    if ($spool) { $spool->add('stderr', $line) } else { print STDERR $line }
}

sub on_stderr {
    $stderr_line .= $_[0];
    while (!$exited && $stderr_line =~ s/^([^\n]*\n)//) {
        on_stderr_line($1);
    }
}

# The remote command's attempts are claimed (claim_prefix) beside the run's directory, not in it,
# where the program works: a connection that failed with nothing to show is tried again only when a
# new one finds that the attempt never started, so that the program never runs twice. The command
# removes them as it ends, after the run's directory (run_in_vm in bin/qnx-mac).
my $run_claim = "$remote_dir.claim.run";

sub start_ssh {
    my ($attempt) = @_;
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
        exec(ssh_argv(claim_prefix($run_claim, $attempt) . $remote_command)) or POSIX::_exit(127);
    }
    close $out_w;
    close $err_w;
    return ($out_r, $err_r, $ssh);
}

sub run_program {
    my ($out_r, $err_r, $ssh) = start_ssh(1);
    $program_started = time;
    return launch($out_r, $err_r, $ssh);
}

sub launch {
    my ($out_r, $err_r, $ssh, $attempt) = @_;
    $attempt //= 1;
    my $select = IO::Select->new($out_r, $err_r);
    my $drain_until;
    while ($select->count) {
        # The status comes on standard error, maybe before the end of standard output: once the
        # command has ended, read that, for a moment, up to the end.
        if ($exited) {
            $drain_until //= time + 1;
            last if time >= $drain_until || !grep { $_ == $out_r } $select->handles;
        }
        my $now = time;
        if (stopping() && !$exited) {
            stop_remote_program();
            interrupted_failure();
            last;
        }
        # The program has ended, but what comes after it (run --log's capture) hasn't within its
        # time: stopped, and the program's status stands. librcheck's events are complete once the
        # program has ended, so they are kept for fetch_memcheck.
        if ($ended && !$exited && $now >= $program_ended + $after_seconds) {
            stop_remote_program($mode eq 'trace', 1);
            $after_cut = 1;
            last;
        }
        if ($now >= $deadline && !defined $status) {
            stop_remote_program($mode eq 'trace', 1);
            $failure = "the program didn't finish within ${timeout}s";
            $status = 124;
            $timed_out = 1;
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
    # Once both pipes have closed, ssh is ending: its own status says whether it failed (255).
    my ($ssh_status, $reaped);
    my $until = time + 2;
    while (!$select->count && time < $until) {
        if (waitpid($ssh, POSIX::WNOHANG()) == $ssh) {
            ($reaped, $ssh_status) = (1, $? & 127 ? undef : $? >> 8);
            last;
        }
        sleep 0.02;
    }
    if (!$reaped) {
        kill 'TERM', $ssh;
        waitpid($ssh, 0);
    }
    my $silent;
    if (!defined $status) {
        # The connection ended without the program's status.
        if ($stderr_line ne '') { on_stderr_line($stderr_line); $stderr_line = '' }
        # ssh failed with nothing to show: refused or reset, or lost after the program started, which
        # it can't tell apart. Tried again, if there's time left, only when a new connection finds
        # that this attempt never started (claim_attempt).
        if (!$stdout_seen && retry_ssh($ssh_status, $stderr_tail) && !stopping()) {
            $silent = $stderr_tail !~ /\S/;
            my $claimed = $attempt < 4 && time < $deadline ? claim_attempt($run_claim, $attempt, $deadline, $remote_dir) : '';
            $run_unclaimed = "qnx-mac couldn't mark its attempt as started ($1)" if $claimed =~ /\Aunclaimed (.*)/s;
            if ($claimed eq 'claimed') {
                sleep 0.5 * $attempt;
                ($stderr_tail, $stderr_line, $held) = ('', '', '');
                $spool->clear if $spool;
                return launch(start_ssh($attempt + 1), $attempt + 1);
            }
            $silent &&= $claimed eq 'started' ? 'after the program had started'
                : $attempt >= 4 || time >= $deadline ? 'and there was no attempt or time left to try again'
                : "and a new connection couldn't tell whether the program had started";
        }
        if (stopping()) {
            stop_remote_program();
            interrupted_failure();
        } elsif (defined $run_unclaimed) {
            # The attempt ended before the program could start, and another would end the same way.
            $failure = "couldn't start the program in the VM: $run_unclaimed";
            $status = 126;
        } elsif (vm_going(3)) {
            # As when QEMU stops during a one-shot run.
            $failure = vm_stop_requested() ? "the persistent VM was stopped (qnx-mac vm stop) before the program finished"
                                           : "QEMU stopped before the program finished";
            $status = 125;
        } else {
            my $removed = stop_remote_program();
            my $last = $stderr_tail =~ /([^\n]+)\n*\z/ ? $1 : '';
            $failure = 'lost the connection to the VM' . ($last ne '' ? ": $last"
                : $silent ? " (ssh failed without a message, $silent)" : '');
            # Not known to have started, and its directory is still there: QNX's sshd can start the
            # attempt later, which then runs the program once. vm stop ends it, or keeps it from starting.
            $failure .= '; it may still start in the VM: run qnx-mac vm stop before running it again'
                if !$removed && $silent && $silent ne 'after the program had started';
            $status = 126;
        }
    } elsif ($ended && !$exited && !$after_cut) {
        # The connection ended after the program's end, before the command's. A program that ended
        # while the VM was already going away was ended by that (vm stop's guest shutdown sends
        # SIGTERM): 125, as when its status doesn't come at all. Otherwise its status stands, and
        # what the command still had to do is stopped.
        if ($stderr_line ne '') { on_stderr_line($stderr_line); $stderr_line = '' }
        if (stopping()) {
            stop_remote_program();
            interrupted_failure();
        } elsif ($ended_by_stop && vm_going(3)) {
            $failure = vm_stop_requested() ? "the persistent VM was stopped (qnx-mac vm stop) before the program finished"
                                           : "QEMU stopped before the program finished";
            $status = 125;
        } elsif (!vm_going(3)) {
            stop_remote_program($mode eq 'trace', 1);
        }
        $after_cut = 'lost';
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
        my $code = ssh_step(limit => $deadline, claim => "$remote_dir.claim.core", command => $wait . 'rm -f "$f"');
        $core = { pid => $program_pid, skipped => '--no-core' } if defined $code && $code == 0;
        return;
    }
    my $local = "$run_dir/core";
    my $err = '';
    my $left = "it is still at $qnx on QNX: qnx-mac core pull copies it";
    my $give_back = sub { run_until(time + 10, undef, 0, ssh_argv("mv -f '$qnx.run' '$qnx'")) };
    my $code = do {
        local $stdout_to = $local;
        ssh_step(limit => $deadline, err => \$err, claim => "$remote_dir.claim.core",
            command => $wait . 'mv -f "$f" "$f.run" 2>/dev/null || exit 3; exec cat "$f.run"');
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

# After the program, with --memcheck: copies librcheck's events from QNX, without its per-call
# events and at most QNX_MAC_MEMCHECK_MAX bytes of them, removes them there, and reads them. Sets
# $memcheck. A program killed at the timeout still has the events it wrote until then.
sub fetch_memcheck {
    my $local = "$run_dir/memcheck.events";
    my $err = '';
    my $code = do {
        local $stdout_to = $local;
        ssh_step(limit => time + 60, err => \$err, claim => "$remote_dir.claim.memcheck",
            command => Memcheck::filter_command($memcheck_file, Memcheck::settings()->{max}));
    };
    if (!defined $code || $code != 0) {
        unlink $local;
        run_until(time + 10, undef, 0, ssh_argv("rm -f '$memcheck_file' '$memcheck_file.k'"));
        if (stopping()) { interrupted_failure(); return }
        $err =~ s/\s+\z//;
        my $why = !defined $code ? "couldn't copy librcheck's events from the VM within 60s"
            : $code == 3 ? "librcheck wrote no events: the program ended before librcheck started"
            : "couldn't copy librcheck's events from the VM" . ($err ne '' ? ": $err" : '');
        $memcheck = Memcheck::result(text => undef, why => $why);
        return;
    }
    open(my $f, '<:raw', $local) or die "qnx-mac: can't read $local: $!\n";
    my $bytes = <$f>;
    my $text = do { local $/; <$f> } // '';
    close $f;
    unlink $local;
    chomp $bytes if defined $bytes;
    $memcheck = Memcheck::result(text => $text, bytes => defined $bytes && $bytes =~ /\A[0-9]+\z/ ? $bytes : length $text);
}

# After the program, with --coverage: sends the profiles back from QNX (Coverage.pm's collect_script,
# which removes them there) and reads them. A program killed at the timeout still has the counts of
# continuous mode. The copy goes on as long as its data keeps coming: it ends when nothing has come
# for QNX_MAC_COVERAGE_SSH_IDLE seconds (60 by default), or after an hour in all, so that a large
# profile has the time its size needs. Sets $coverage_in (with the files that came whole when the
# copy stopped), or leaves it undef when none came; returns why the copy stopped, or undef.
sub fetch_coverage {
    my $local = "$run_dir/coverage.text";
    my $err = '';
    my $max = Coverage::settings()->{max};
    my $idle = ($ENV{QNX_MAC_COVERAGE_SSH_IDLE} // '') =~ /\A([1-9][0-9]{0,3})\z/ ? $1 : 60;
    my $started = time;
    my $code = do {
        local $stdout_to = $local;
        local $while_growing = $idle;
        local $growing_cap = time + 3600;
        ssh_step(limit => time + $idle, err => \$err, claim => "$remote_dir.claim.coverage",
            command => Coverage::collect_script($token, $coverage_dir, $max));
    };
    my $receiver = Coverage::Receiver->new($token, $max);
    if (open(my $f, '<:raw', $local)) {
        while (my $line = <$f>) {
            chomp $line;
            $receiver->line($line);
        }
        close $f;
    }
    unlink $local;
    if (!defined $code || $code != 0 || !$receiver->done) {
        run_until(time + 10, undef, 0, ssh_argv("rm -rf '$coverage_dir'"));
        if (stopping()) { interrupted_failure(); return }
        $err =~ s/\s+\z//;
        $coverage_in = $receiver if @{ $receiver->{files} };
        my $took = int(time - $started + 0.5);
        return "couldn't copy the profiles from the VM" . (!defined $code ? ($took >= 3600 ? ' within an hour' : " (nothing came for ${idle}s, after ${took}s)")
            : $err ne '' ? ": $err" : '');
    }
    $coverage_in = $receiver;
    return undef;
}

# After the program, with --log: copies the capture of its system log entries from QNX, making it
# first if the run's script didn't (a timeout killed the program; a capture it had begun, in
# <file>.part, is thrown away), removes it there, and reads it. The capture has its own time on QNX,
# the copy 60 seconds more. Sets $log.
sub fetch_log {
    my $local = "$run_dir/log.capture";
    my $err = '';
    my $after = $ENV{QNX_MAC_RUN_LOG_AFTER} // '';
    my $limit = $log_seconds + 60;
    my $code = do {
        local $stdout_to = $local;
        ssh_step(limit => time + $limit, err => \$err, claim => "$remote_dir.claim.log", command => join(' ',
            "[ -f '$log_file' ] || { rm -f '$log_file.part'; $after };",
            "head -c " . ($log_max + 1048576) . " '$log_file'; s=\$?; rm -f $log_files; exit \$s"));
    };
    if (!defined $code || $code != 0) {
        unlink $local;
        run_until(time + 10, undef, 0, ssh_argv("rm -f $log_files"));
        if (stopping()) { interrupted_failure(); return }
        $err =~ s/\s+\z//;
        $log = { entries => [], error => !defined $code ? "couldn't copy the system log's entries from the VM within ${limit}s"
            : "couldn't copy the system log's entries from the VM" . ($err ne '' ? ": $err" : '') };
        return;
    }
    open(my $f, '<:raw', $local) or die "qnx-mac: can't read $local: $!\n";
    my $text = do { local $/; <$f> } // '';
    close $f;
    unlink $local;
    $log = Slog::run_log($text, $token, $program_pid, $ENV{QNX_MAC_RUN_LOG_NAME}, $log_max);
    $log = { entries => [], error => $log_install_error } if defined $log_install_error;
}

# The trace's local files, next to the output: the raw .kev that --kev keeps, or that a failed decode
# leaves for the person to look at.
sub keep_kev {
    my ($from, $to) = @_;
    require File::Copy;
    return File::Copy::copy($from, $to) ? $to : undef;
}

# The .kev file next to the trace, when decoding fails: <output without .json>.kev.
sub kev_beside_output {
    my $path = $ENV{QNX_MAC_TRACE_OUTPUT};
    $path =~ s/\.json\z//i;
    return "$path.kev";
}

sub human_bytes {
    my ($n) = @_;
    return $n >= 1048576 ? sprintf('%.1f MB', $n / 1048576) : $n >= 1024 ? sprintf('%d KB', $n / 1024) : "$n bytes";
}

# Why tracelogger stopped by itself, if the program's end isn't in the trace: in a ring, --seconds
# (nothing else stops one), or nothing if there was no --seconds; else a file that reached --max-mb
# (within its last buffers), or --seconds; else /dev/shmem filled up first, which tracelogger doesn't
# report (it exits 0, with nothing on its output).
sub cut_by {
    my ($bytes) = @_;
    my $seconds = ($ENV{QNX_MAC_TRACE_SECONDS} // '') ne '';
    return $seconds ? 'seconds' : undef if ($ENV{QNX_MAC_TRACE_RING} // '') eq '1';
    my $max = ($ENV{QNX_MAC_TRACE_MAX_MB} || 64) * 1048576;
    return 'max_mb' if $bytes >= 0.9 * $max;
    return $seconds ? 'seconds' : 'memory';
}

# After a timeout, which stops tracelogger before it kills the program, the program's end is never in
# the trace. What can still say that tracelogger stopped by itself first: a file that reached
# --max-mb, as cut_by tells by its size; or, with --seconds, a trace that lasted about as long as
# --seconds (no more than half a second less: tracelogger's -s stops it then, and a hang's trace of
# --seconds 2 lasts 2.01 s) and well short of the time the program had, the timeout less the deploy.
# An uncut trace lasts that time and a little more, since tracelogger is told to stop after the
# deadline: 0.03 to 0.13 s more for a hang with --timeout 6 idle, 0.11 to 0.31 s with every CPU of the
# Mac busy. "Well short" is a second short, more than three times that, and the second by which
# tests/trace-tests.sh asks the trace to last until the timeout. Anything else makes no claim.
# Returns the options for trace-json.pl.
sub timeout_cut {
    my ($bytes) = @_;
    my $ring = ($ENV{QNX_MAC_TRACE_RING} // '') eq '1';
    my $max = ($ENV{QNX_MAC_TRACE_MAX_MB} || 64) * 1048576;
    return ('--cut-by', 'max_mb') if !$ring && $bytes >= 0.9 * $max;
    my $seconds = $ENV{QNX_MAC_TRACE_SECONDS} // '';
    return () unless $seconds =~ /^\d+(?:\.\d+)?$/ && defined $program_started;
    my $had = $deadline - $program_started;
    my $min = $seconds - 0.5 > 0 ? $seconds - 0.5 : 0;
    return () unless $had - 1 > $min;
    return ('--seconds-span', sprintf('%.3f:%.3f', $min, $had - 1));
}

# After the program: copies the trace to the Mac, removes it from QNX, decodes and converts it. Sets
# $trace_summary (the summary's JSON text) or $trace_error.
# Kills traceprinter's container (QNX_MAC_TRACE_CONTAINER), which outlives a docker client that is
# killed: after an interrupt or a timeout while it decodes, or when an earlier vm-run.pl was killed.
sub kill_container {
    my $name = $ENV{QNX_MAC_TRACE_CONTAINER} // '';
    run_until(time + 15, undef, 0, 'docker', 'kill', $name) if $name ne '';
}

sub make_trace {
    my $local = "$run_dir/trace.kev";
    my $err = '';
    my $code = do {
        local $stdout_to = $local;
        ssh_step(limit => time + 300, err => \$err, command => "cat '$trace_kev'");
    };
    run_until(time + 10, undef, 0, ssh_argv("rm -f '$trace_kev'"));
    if (stopping()) { interrupted_failure(); return }
    if (!defined $code || $code != 0) {
        $err =~ s/\s+\z//;
        $trace_error = "couldn't copy the trace from the VM" . ($err ne '' ? ": $err" : !defined $code ? ' within 300s' : '');
        return;
    }
    my $bytes = -s $local;
    my $keep = $ENV{QNX_MAC_TRACE_KEEP_KEV} // '';
    if ($keep ne '') {
        $trace_kept = keep_kev($local, $keep);
        if (!defined $trace_kept) { $trace_error = "couldn't write $keep: $!"; return }
    }
    print STDERR "qnx-mac: decoding the trace (" . human_bytes($bytes) . ")\n" unless $json;
    open(my $f, '<', "$run_dir/decode") or die "qnx-mac: can't read $run_dir/decode: $!\n";
    my @decode = do { local $/; split /\0/, <$f> };
    close $f;
    unlink "$run_dir/trace.txt";
    $code = run_until(time + 600, \$err, 1, @decode);
    kill_container() unless defined $code;
    if (stopping()) { interrupted_failure(); return }
    my $failed_step;
    if (!defined $code || $code != 0 || !-s "$run_dir/trace.txt") {
        $err =~ s/\s+\z//;
        my $last = $err =~ /([^\n]+)\z/ ? ": $1" : '';
        $failed_step = !defined $code ? "traceprinter didn't decode the trace within 600s" : "traceprinter couldn't decode the trace$last";
    } else {
        # tracelogger failed; or it stopped by itself if the program's end isn't in the trace, which is
        # what can say so: a tracelogger that is ending still has threads in pidin, for seconds under
        # load. After a timeout, which stops tracelogger before it kills the program, timeout_cut.
        my $cut = !$trace_system && !defined $failure && defined $program_pid ? cut_by($bytes) : undef;
        my @timeout_cut = !$trace_system && $timed_out && defined $program_pid ? timeout_cut($bytes) : ();
        my @convert = ($^X, File::Basename::dirname(__FILE__) . '/trace-json.pl',
            '--output', $ENV{QNX_MAC_TRACE_OUTPUT}, '--path', $ENV{QNX_MAC_TRACE_OUTPUT}, '--summary', "$run_dir/trace-summary.json",
            '--bytes-kev', $bytes, (defined $trace_kept ? ('--kev-path', $trace_kept) : ()),
            (!$trace_system && defined $program_pid ? ('--pid', $program_pid) : ()),
            (defined $trace_logger_error ? ('--cut-by', 'tracelogger', '--tracelogger-error', $trace_logger_error)
                : defined $cut ? ('--cut-if-unended', $cut) : @timeout_cut),
            (($ENV{QNX_MAC_TRACE_RING} // '') eq '1' ? '--ring' : ()),
            "$run_dir/trace.txt");
        print STDERR "qnx-mac: converting the trace\n" unless $json;
        $code = run_until(time + 600, \$err, 1, @convert);
        if (stopping()) { interrupted_failure(); return }
        if (defined $code && $code == 0 && open(my $s, '<', "$run_dir/trace-summary.json")) {
            local $/;
            $trace_summary = <$s>;
            $trace_summary =~ s/\s+\z//;
            close $s;
            return;
        }
        $err =~ s/\s+\z//;
        my $last = $err =~ /([^\n]+)\z/ ? ": $1" : '';
        $failed_step = !defined $code ? "the trace couldn't be converted within 600s" : "the trace couldn't be converted$last";
    }
    # tracelogger's own error, when it had one, says better why there's no trace.
    $failed_step = $trace_logger_error if defined $trace_logger_error;
    # The raw trace is kept for the person, next to the output unless --kev already kept it.
    $trace_kept //= keep_kev($local, kev_beside_output());
    $trace_error = $failed_step . (defined $trace_kept ? "; the raw trace is in $trace_kept" : '');
}

if ($mode eq 'stop') {
    kill_container() if $trace_kev ne '';
    stop_remote_program();
    run_until(time + 10, undef, 0, ssh_argv("rm -f $log_files")) if $log_file ne '';
    run_until(time + 10, undef, 0, ssh_argv("rm -rf '$coverage_dir'")) if $coverage_dir ne '';
    exit 0;
}
$spool = RunResult::Spool->new($run_dir, RunResult::max_output()) if $json;
if (deploy()) {
    run_program();
    $program_ended //= time;
    fetch_core() if !defined $failure && CoreStore::dumper_status($status);
    fetch_memcheck() if $memcheck_file ne '' && !stopping() && (!defined $failure || $status == 124);
    $coverage_why = fetch_coverage() if $coverage_dir ne '' && !stopping() && (!defined $failure || $status == 124);
    if ($log_file ne '' && $after_cut && !defined $failure) {
        # The capture didn't finish: stopped on QNX, its files removed; the program's status stands.
        $log //= { entries => [], error => $after_cut eq 'lost'
            ? "the connection to the VM was lost before the system log's capture finished"
            : "the system log's capture didn't finish within ${after_seconds}s of the program's end" };
        run_until(time + 10, undef, 0, ssh_argv("rm -f $log_files"));
    } elsif ($log_file ne '' && !stopping() && (!defined $failure || $status == 124)) {
        fetch_log();
    }
    # A trace is made after the program's end, and after a timeout, which stopped tracelogger first.
    if ($mode eq 'trace' && !stopping() && (!defined $failure || $status == 124)) {
        make_trace();
        # The program ran, but its trace is missing: qnx-mac's failure, not the program's, unless the
        # timeout already says what went wrong.
        if (defined $trace_error && !defined $failure) {
            $failure = ($trace_system ? '' : "the program exited with status $status, but ") . $trace_error;
            $status = 126;
        }
    }
} elsif (!defined $status) {
    $status = 126;
    $failure = "couldn't copy the program to the VM";
}
# The claims of the steps after the program (ssh_step) go now that nothing will check them: a run
# without such steps that ended well needs no connection more. The remote command removed the run's
# directory and claims itself when the program finished; on a failure before the program's status
# came back, whatever is left goes too, if the VM is still there.
ssh_step(limit => time + 10, interruptible => 0, command => "rm -rf '$remote_dir'.claim.*" . (!defined $failure ? ''
    : "; rm -rf '$remote_dir'" . ($trace_kev ne '' ? "; rm -f '$trace_kev'" : '')
    . ($memcheck_file ne '' ? "; rm -f '$memcheck_file' '$memcheck_file.k'" : '')
    . ($log_file ne '' ? "; rm -f $log_files" : '')
    . ($coverage_dir ne '' ? "; rm -rf '$coverage_dir'" : '')))
    if defined $failure ? $status != 125 : $claims_made;
# --coverage: the profiles that came back, written into the coverage directory and summarised.
if ($coverage_on && !orphaned()) {
    $coverage = Coverage::finish(
        receiver => $coverage_in,
        signal => !defined $failure && $status > 128 ? signal_name($status) : undef,
        stopped => !defined $failure && program_stopped(),
        failure => !defined $failure ? undef : $status == 124 ? 'timeout' : defined $interrupted ? 'interrupted' : 'lost',
        why => $coverage_why // (defined $interrupted ? 'the run was interrupted before the profiles came back'
            : defined $failure && $status != 124 ? "the run ended before the profiles came back: $failure" : undef),
        messages => \@coverage_messages);
}
# Whoever started this is gone, and so is the place a result would go.
if (orphaned()) {
    system('rm', '-rf', $run_dir);
    exit $status;
}
if (open(my $mark, ">", "$run_dir/result")) { close $mark }

# The result's "trace": the converter's summary, or what went wrong once the program had run, or null
# when no trace was made (refused, interrupted).
sub trace_json {
    return $trace_summary if defined $trace_summary;
    return 'null' unless defined $trace_error;
    return '{"path":null,"kev_path":' . (defined $trace_kept ? json_string($trace_kept) : 'null')
        . ',"error":' . json_string($trace_error) . '}';
}

# The lines that end a trace's text output.
sub trace_text {
    require JSON::PP;
    my $t = eval { JSON::PP->new->decode($trace_summary) } or return '';
    my $shown = $ENV{QNX_MAC_TRACE_SHOWN} // $t->{path};
    my $text = sprintf("qnx-mac: trace of %d events (%.1fs, %d CPU%s) in %s: open it in https://ui.perfetto.dev\n",
        $t->{events}, $t->{seconds}, $t->{cpus}, $t->{cpus} == 1 ? '' : 's', $shown);
    my $by = $t->{truncated_by} // '';
    my $first_part = 'before the program ended: the trace is its first part';
    $text .= $by eq 'ring' ? "qnx-mac: the ring kept only the last --max-mb of the recording: the program's start isn't in the trace\n"
        : $by eq 'max_mb' ? "qnx-mac: the recording reached --max-mb $ENV{QNX_MAC_TRACE_MAX_MB} $first_part\n"
        : $by eq 'seconds' ? "qnx-mac: the recording stopped after --seconds $ENV{QNX_MAC_TRACE_SECONDS} $first_part\n"
        : $by eq 'memory' ? "qnx-mac: QNX's /dev/shmem (RAM) filled up before --max-mb and $first_part\n"
        : $by eq 'tracelogger' ? "qnx-mac: $t->{tracelogger_error} $first_part\n"
        : '';
    $text .= "qnx-mac: the raw trace is in $t->{kev_path}\n" if defined $t->{kev_path};
    $text .= "qnx-mac: warning: $t->{warning}\n" if defined $t->{warning};
    $text .= "qnx-mac: $t->{unparsed_lines} lines of traceprinter's output weren't understood, and were left out\n"
        if $t->{unparsed_lines};
    $text .= "qnx-mac: QEMU emulates the CPU: the trace shows order and priorities, not real-time durations\n";
    return $text;
}

# Whether a stop signal stopped the program, which qnx-mac then ended: its status says that signal.
sub program_stopped { return defined $stopped && defined $status && $status == 128 + $stopped ? 1 : 0 }

# --log: a run that ended before the log was read says so.
$log //= { entries => [], error => 'the run ended before the system log was read' } if $log_file ne '';
# --memcheck: a run that found nothing to report, because it ended first, still says why.
$memcheck //= Memcheck::result(text => undef, why => "the run ended before librcheck's events were read")
    if $memcheck_file ne '';
# A signal librcheck caught ended the program with SIGABRT: the status is the program's own signal's.
my $qnx_signal;
($status, $qnx_signal) = Memcheck::signal_status($memcheck, $status) unless defined $failure;
$signal = !defined $failure ? signal_name($status) : undef;
my $was_stopped = !defined $failure && program_stopped();
my $signal_source = !defined $signal ? undef : $was_stopped ? 'stop' : defined $qnx_signal ? 'memcheck' : $core ? 'core' : 'status';
my $program_status = $status;
$status = Memcheck::apply_status($memcheck, $status) unless defined $failure;
my $end = time;
# A trace refused before the program started has no run time.
my $run_seconds = defined $program_started && !$trace_refused ? ($program_ended // $end) - $program_started : undef;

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
    print ',"memcheck":' . Memcheck::to_json($memcheck);
    print ',"ubsan":' . $ubsan->to_json;
    print ',"log":' . Slog::run_log_json($log, RunResult::max_output());
    print ',"coverage":' . Coverage::to_json($coverage);
    print ',"trace":' . trace_json() if $mode eq 'trace';
    print ',"error":' . json_string($failure) if defined $failure;
    print "}\n";
} elsif (defined $failure) {
    print STDERR "qnx-mac: $failure\n";
    print STDERR CoreStore::run_report_text($core);
    print STDERR Memcheck::report_text($memcheck, $core), $ubsan->report_text;
    print STDERR Slog::run_log_text($log);
    print STDERR Coverage::report_text($coverage);
    print STDERR trace_text() if defined $trace_summary;
} else {
    if (!$trace_system) {
        printf STDERR "qnx-mac: exit status %d%s after %.1fs\n", $program_status,
            $was_stopped ? " ($signal)" : Memcheck::signal_text($signal, $core, $qnx_signal), ($program_ended // $end) - $program_started;
        print STDERR RunResult::stopped_text($signal) if $was_stopped;
    }
    print STDERR CoreStore::run_report_text($core);
    print STDERR Memcheck::report_text($memcheck, $core), $ubsan->report_text;
    print STDERR "qnx-mac: exiting with $status (--memcheck-status), for memcheck's findings\n" if $memcheck && $memcheck->{status_applied};
    print STDERR Slog::run_log_text($log);
    print STDERR Coverage::report_text($coverage);
    print STDERR trace_text() if defined $trace_summary;
}
# A result its reader didn't take (gone before it was printed) is 141, as SIGPIPE gives, unless
# the run was interrupted first.
close(STDOUT) or !$!{EPIPE} or $interrupted //= 'PIPE';
exit(($interrupted // '') eq 'PIPE' ? $signal_status{PIPE} : $status);
