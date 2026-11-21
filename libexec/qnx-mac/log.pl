#!/usr/bin/perl
# qnx-mac log: QNX's system log (slog2) from the persistent VM, over its SSH connection. qnx-mac's
# reader on QNX, qnx-mac-slog (share/qnx-mac/qnx/qnx-mac-slog.c, -b: only these buffer sets, -w:
# live), prints each packet of the log on a line of its own, with the running processes' names, and
# Slog.pm parses, filters and prints the entries. bin/qnx-mac builds the reader and runs this with
# the VM's state and ssh options in the environment; the first time a VM needs the reader, this
# installs it there (QNX_MAC_LOG_READER, into QNX_MAC_LOG_READER_DIR). Only modules that come with
# macOS's Perl. See docs/design/log.md.
#
# Usage: log.pl [--program <name>]... [--buffer-set <name>]... [--pid <pid>]... [--severity <level>]
#               [--lines <n>|all] [--follow | --wait <seconds>] [--json] [--max-output <bytes>]
#
# --follow and --wait first print the last --lines entries, then the new ones: the remote command
# prints the log once, then runs the reader live (-w), which prints it all again before the new
# entries; those it had already printed are skipped. The live reader runs until killed, and nothing
# would kill it when the connection ends without it writing, so the remote command keeps the
# connection's standard input open on descriptor 4 and kills it when that ends: when this script
# closes it, or ssh dies. A live reader doesn't notice slogger2 restarting, and would show nothing
# more: the remote command notes slogger2's pid and, once a second, whether it still runs; if not, it
# stops the reader and says so, and the follow ends with an error. Exit status: 0, 1 when the log couldn't be read (no VM, SSH or the reader
# failed), 2 for a usage error, or 130, 143 or 129 when SIGINT, SIGTERM or SIGHUP ended it (the way a
# --follow ends), and 141 when standard output's reader went away.
use strict;
use warnings;
use FindBin;
use lib $FindBin::RealBin;
use IO::Select;
use POSIX ();
use Time::HiRes qw(time sleep);
use RunResult qw(json_string);
use Slog ();
use VmKit ();

my $vm_state = $ENV{QNX_MAC_LOG_VM} // 'stopped';
my $ssh_port = $ENV{QNX_MAC_LOG_SSH_PORT} // '';
my $ssh_user = $ENV{QNX_MAC_LOG_SSH_USER} || 'root';
my @ssh_options = grep { length } split /\n/, $ENV{QNX_MAC_LOG_SSH_OPTIONS} // '';
$| = 1;

# How long reading the log may take, how long a follow waits for the remote side to stop once asked,
# and how long installing the reader in the VM may take.
my $dump_timeout = 60;
my $stop_timeout = 10;
my $install_timeout = 60;
# --wait: once new entries arrive, how long more come before it ends; its longest wait.
my $wait_settle = 0.5;
my $wait_max = 3600;

my (@programs, @buffer_sets, @pids, $level, $lines, $follow, $wait, $json, $max_output);
my @warnings;

sub fail {
    my ($message, $status) = @_;
    if ($json) {
        print '{"ok":false,"entries":[],"matched":0,"omitted":0,"warnings":[', join(',', map { json_string($_) } @warnings),
            '],"error":', json_string($message), "}\n";
    } else {
        print STDERR "qnx-mac: $message\n";
    }
    exit($status // 1);
}
sub usage_error { fail($_[0], 2) }

my $names_re = qr/\A[A-Za-z0-9_.+-]{1,64}\z/;
my @args = @ARGV;
$json = grep { $_ eq '--json' } @args;
while (@args) {
    my $a = shift @args;
    my $value = sub {
        usage_error("$a needs $_[0]") unless @args;
        return shift @args;
    };
    if ($a eq '--program') {
        my $v = $value->('a program name');
        usage_error("--program $v: a name uses letters, digits and . _ + - (at most 64)") unless $v =~ $names_re;
        push @programs, $v;
    } elsif ($a eq '--buffer-set') {
        my $v = $value->('a buffer set name');
        usage_error("--buffer-set $v: a name uses letters, digits and . _ + - (at most 64)") unless $v =~ $names_re;
        push @buffer_sets, $v;
    } elsif ($a eq '--pid') {
        my $v = $value->('a process id');
        usage_error("--pid needs a process id, a number such as 143372") unless $v =~ /\A[1-9][0-9]{0,9}\z/;
        push @pids, $v + 0;
    } elsif ($a eq '--severity') {
        my $v = $value->('a severity');
        $level = Slog::severity_level($v);
        usage_error("--severity $v: give one of " . join(', ', @Slog::severity_names[1 .. 7]) . " (or 0 to 7, shutdown being 0)")
            unless defined $level;
    } elsif ($a eq '--lines' || $a eq '-n') {
        my $v = $value->('a number of entries, or all');
        usage_error("--lines needs a number of entries from 1 to 100000, or all")
            unless $v eq 'all' || ($v =~ /\A[1-9][0-9]{0,5}\z/ && $v <= 100000);
        $lines = $v;
    } elsif ($a eq '--follow' || $a eq '-f') {
        $follow = 1;
    } elsif ($a eq '--wait') {
        my $v = $value->('a number of seconds');
        usage_error("--wait needs a number of seconds from 1 to $wait_max") unless $v =~ /\A[1-9][0-9]{0,3}\z/ && $v <= $wait_max;
        $wait = $v;
    } elsif ($a eq '--json') {
    } elsif ($a eq '--max-output') {
        my $v = $value->('a number of bytes');
        usage_error("--max-output needs a whole number of bytes, at least 256")
            unless $v =~ /\A[1-9][0-9]{0,14}\z/ && $v >= 256;
        $max_output = $v;
    } else {
        usage_error("unknown log option: $a (qnx-mac log --help lists them)");
    }
}
usage_error('--follow and --wait are two ways of waiting for new entries: give one') if $follow && defined $wait;
usage_error('--max-output needs --json') if defined $max_output && !$json;
$lines //= $follow ? 10 : 100;
my $last = $lines eq 'all' ? undef : $lines;
my $filter = { level => $level, pids => \@pids, programs => \@programs, buffer_sets => \@buffer_sets };

if ($vm_state ne 'running') {
    my $why = $vm_state eq 'starting' ? 'is still starting; wait for qnx-mac vm start to finish'
        : $vm_state eq 'stopping' ? 'is being stopped'
        : $vm_state eq 'unhealthy' ? "isn't answering over SSH; run qnx-mac vm stop, then qnx-mac vm start"
        : "isn't running; start it with: qnx-mac vm start";
    fail("the persistent VM $why (qnx-mac log reads the system log of the persistent VM)");
}

# ------------------------------------------------------------------------------------------ signals

my %signal_status = (INT => 130, TERM => 143, HUP => 129, PIPE => 141);
my $interrupted;
$SIG{$_} = do { my $n = $_; sub { $interrupted //= $n } } for keys %signal_status;

# ----------------------------------------------------------------------------------------- the remote

my $token = 'qnx-mac-log-' . join('', map { sprintf '%02x', int rand 256 } 1 .. 8);
my $live = $follow || defined $wait;
my $sets = @buffer_sets ? ' -b ' . join(',', @buffer_sets) : '';
my $reader_dir = $ENV{QNX_MAC_LOG_READER_DIR} // '';
my $reader = "$reader_dir/qnx-mac-slog";
fail($ENV{QNX_MAC_LOG_READER_ERROR}) if ($ENV{QNX_MAC_LOG_READER_ERROR} // '') ne '';
fail("qnx-mac's reader of the system log isn't set up (QNX_MAC_LOG_READER_DIR)") if $reader_dir !~ m{\A/[A-Za-z0-9_./-]+\z};
my $remote = join(' ',
    # The shell's own messages (a job killed) stay off standard error, which is the reader's.
    ($live ? 'exec 4<&0 </dev/null 3>&2 2>/dev/null;' : 'exec </dev/null 3>&2 2>/dev/null;'),
    # Marks the reader as used, and removes the versions that have gone unused for 30 days (VmKit.pm).
    VmKit::use_script(dir => $reader_dir, token => $token),
    qq{r='$reader'; [ \$qnx_mac_kit = 0 ] && [ -x "\$r" ] || { echo '$token missing'; exit 0; };},
    qq{echo '$token dump'; "\$r"$sets 2>&3; e=\$?;},
    ($live
        ? (qq{echo "$token live \$e"; [ \$e = 0 ] || exit 0;},
           q{sl=; for x in $(pidin -p slogger2 -F '%a' 2>/dev/null); do case "$x" in (*[!0-9]*) ;; (*) sl=$x ;; esac; done;},
           qq{"\$r" -w$sets 2>&3 & w=\$!;},
           q{{ read x <&4; kill $w 2>/dev/null; } & k=$!;},
           q{g=; if [ -n "$sl" ]; then { while kill -0 $sl 2>/dev/null; do sleep 1; done; kill $w 2>/dev/null; } & g=$!; fi;},
           qq{wait \$w; e=\$?; kill \$k \$g 2>/dev/null;},
           qq{[ -z "\$sl" ] || kill -0 \$sl 2>/dev/null || echo '$token slogger2-gone';},
           qq{echo "$token end \$e"})
        : qq{echo "$token end \$e"}));

sub ssh_argv { return ('ssh', '-p', $ssh_port, '-T', @ssh_options, "$ssh_user\@127.0.0.1", @_) }

# Whether the persistent VM has stopped (qnx-mac vm stop, or QEMU ended): its state file
# (QNX_MAC_LOG_STATE_FILE) is gone or no longer says running, or its QEMU (QNX_MAC_LOG_QEMU_PID) is.
sub vm_gone {
    my $file = $ENV{QNX_MAC_LOG_STATE_FILE} // '';
    return 0 if $file eq '';
    open(my $f, '<', $file) or return 1;
    my ($state) = map { /\Astate=(.*)/ ? $1 : () } <$f>;
    close $f;
    return 1 unless defined $state && $state eq 'running';
    my $pid = $ENV{QNX_MAC_LOG_QEMU_PID} // '';
    return $pid =~ /\A[1-9][0-9]*\z/ && !kill(0, $pid) ? 1 : 0;
}

# Starts ssh with the remote command; returns (stdout, stderr, stdin writer, pid). ssh is in a
# process group of its own, so that Ctrl-C reaches this script, which stops the remote side first.
# With <input file>, ssh reads that file instead of the pipe.
sub start_ssh {
    my ($command, $input) = @_;
    pipe(my $in_r, my $in_w) or die "qnx-mac: pipe: $!\n";
    pipe(my $out_r, my $out_w) or die "qnx-mac: pipe: $!\n";
    pipe(my $err_r, my $err_w) or die "qnx-mac: pipe: $!\n";
    my $pid = fork() // die "qnx-mac: fork: $!\n";
    if ($pid == 0) {
        POSIX::setpgid(0, 0);
        $SIG{$_} = 'DEFAULT' for keys %signal_status;
        close $_ for $in_w, $out_r, $err_r;
        if (defined $input) {
            open(STDIN, '<', $input) or POSIX::_exit(126);
        } else {
            open(STDIN, '<&', $in_r) or POSIX::_exit(126);
        }
        open(STDOUT, '>&', $out_w) or POSIX::_exit(126);
        open(STDERR, '>&', $err_w) or POSIX::_exit(126);
        exec(ssh_argv($command)) or POSIX::_exit(127);
    }
    close $_ for $in_r, $out_w, $err_w;
    return ($out_r, $err_r, $in_w, $pid);
}

# Installs qnx-mac's reader (QNX_MAC_LOG_READER, built by bin/qnx-mac) in the VM's <reader dir>, the
# first time the VM needs it: as vm-run.pl installs UBSan's runtime, in a directory of this call's
# first, then moved into place, and marked as used, with the versions that have gone unused for 30
# days removed (VmKit.pm). Exits with an error if it couldn't.
sub install_reader {
    my $local = $ENV{QNX_MAC_LOG_READER} // '';
    fail("qnx-mac's reader of the system log isn't in the VM, and wasn't built on the Mac") unless $local ne '' && -f $local;
    print STDERR "qnx-mac: installing qnx-mac's reader of the system log in the VM, once\n" unless $json;
    my $until = time + $install_timeout;
    # Each step is safe to repeat, so a connection that failed before anything came back (VmKit::ssh_retry)
    # is tried again, up to 4 times.
    for my $attempt (1 .. 4) {
        my ($status, $text, $timed_out) = install_reader_once($local, $until);
        return if defined $status && $status == 0 && !$timed_out;
        exit $signal_status{$interrupted} if $interrupted;
        if ($timed_out || $attempt == 4 || !VmKit::ssh_retry($status, $text) || time >= $until) {
            $text =~ s/\s+\z//;
            fail("couldn't install qnx-mac's reader of the system log in the VM"
                . ($timed_out ? " within ${install_timeout}s" : $text =~ /([^\n]+)\z/ ? ": $1" : ''));
        }
        sleep 0.5 * $attempt;
    }
}

# One try of install_reader's: returns ssh's exit status (undef if it was killed), its standard error,
# and whether it was cut short at <until>.
sub install_reader_once {
    my ($local, $until) = @_;
    my $tmp = "$reader_dir.$token";
    my ($out, $err, $in, $child) = start_ssh(join(' ',
        qq{t='$tmp'; mkdir -p "\$t" && cat > "\$t/qnx-mac-slog" && chmod 755 "\$t/qnx-mac-slog" && touch "\$t/.complete" || { rm -rf "\$t"; exit 1; };},
        VmKit::use_script(dir => $reader_dir, token => $token, install => $tmp), 'exit $qnx_mac_kit'), $local);
    close $in;
    my $text = '';
    my $select = IO::Select->new($out, $err);
    while ($select->count && time < $until && !$interrupted) {
        for my $fh ($select->can_read(0.1)) {
            my $n = sysread($fh, my $chunk, 65536);
            if (!$n) { $select->remove($fh) } elsif ($fh == $err) { $text = substr($text . $chunk, -4096) }
        }
    }
    my $cut = $select->count;
    kill 'TERM', $child if $cut;
    waitpid($child, 0);
    return ($? & 127 ? undef : $? >> 8, $text, $cut && !$interrupted);
}

# ------------------------------------------------------------------------------------------- output

my (@matched, $printed_old, $new_count, $first_new_at);
$new_count = 0;

sub out {
    my ($text) = @_;
    local $SIG{PIPE} = 'IGNORE';
    print STDOUT $text or do { $interrupted //= 'PIPE' };
}

# An entry from the log as it was (before the follow): kept, to print the last --lines of.
sub old_entry {
    my ($e) = @_;
    push @matched, $e if Slog::matches($filter, $e);
}

# A new entry, during --follow or --wait.
sub new_entry {
    my ($e) = @_;
    return unless Slog::matches($filter, $e);
    $new_count++;
    $first_new_at //= time;
    if (defined $wait) {
        push @matched, $e;
    } elsif ($json) {
        out(Slog::entry_json($e) . "\n");
    } else {
        out(Slog::entry_text($e));
    }
}

sub print_old {
    return if $printed_old++;
    return if defined $wait;
    my ($shown) = Slog::select_last(\@matched, $last, undef);
    if ($json) {
        out(Slog::entry_json($_) . "\n") for @$shown;
    } else {
        out(Slog::entry_text($_)) for @$shown;
    }
}

# ------------------------------------------------------------------------------------------ reading

my ($out, $err, $in, $ssh, $select);
my ($section, $end_status, $missing, $live_status, $partial, $err_text, $slogger2_gone, $out_seen);
my $parser = Slog::Parser->new;
my %seen;    # the packets printed before the follow, which the live reader prints again
my $started = time;
my $closing;    # when standard input was closed, asking the remote side to stop

sub take_line {
    my ($line) = @_;
    my $at = index($line, "$token ");
    if ($at > 0) {
        # A marker after part of a line: the reader stopped (was killed) in the middle of writing one,
        # which may happen between two writes of a line longer than its buffer. The token can't be in
        # the reader's own output, which is digits, hexadecimal and "-": the part before it is a
        # packet cut short, not an entry.
        $parser->{unparsed}++;
        $line = substr($line, $at);
        $at = 0;
    }
    if ($at == 0) {
        my $rest = substr($line, length("$token "));
        if ($rest eq 'missing') { $missing = 1; return }
        if ($rest eq 'dump') { $section = 'dump'; return }
        if ($rest eq 'slogger2-gone') { $slogger2_gone = 1; return }
        if ($rest =~ /\Alive (\d+)\z/) {
            # A dump that failed isn't followed: the remote side ends there.
            $live_status = $1;
            if ($live_status != 0) { $section = 'done'; return }
            print_old();
            $section = 'live';
            return;
        }
        if ($rest =~ /\Aend (\d+)\z/) {
            $end_status = $1;
            $section = 'done';
            return;
        }
    }
    if ($section eq 'dump') {
        for my $e ($parser->line($line)) {
            $seen{ $e->{key} } = 1 if $live;
            old_entry($e);
        }
    } elsif ($section eq 'live') {
        for my $e ($parser->line($line)) {
            next if delete $seen{ $e->{key} };
            new_entry($e);
        }
    }
}

# Runs the remote command and reads its output until it ends. Returns once it has; when the reader
# wasn't in the VM, $missing is set and nothing else.
sub read_log {
    ($out, $err, $in, $ssh) = start_ssh($remote);
    # Only a follow's remote side reads its input, to know when to stop.
    close $in unless $live;
    $select = IO::Select->new($out, $err);
    ($section, $end_status, $missing, $live_status, $partial, $err_text, $slogger2_gone, $out_seen) = ('', undef, 0, undef, '', '', undef, 0);
    while ($select->count) {
        my $now = time;
        if ($interrupted && !$live) {
            kill 'TERM', $ssh;
            waitpid($ssh, 0);
            exit $signal_status{$interrupted};
        }
        if ($interrupted || (defined $wait && !$closing
                && ($now - $started >= $wait || (defined $first_new_at && $now - $first_new_at >= $wait_settle)))) {
            # Closing ssh's standard input makes the remote side kill the live reader.
            $closing //= $now;
            close $in if defined fileno($in);
        }
        if (!$live && $now - $started > $dump_timeout) {
            kill 'TERM', $ssh;
            fail("reading the system log took longer than ${dump_timeout}s; the VM may be overloaded");
        }
        last if defined $closing && $now - $closing > $stop_timeout;
        for my $fh ($select->can_read(0.1)) {
            my $n = sysread($fh, my $chunk, 65536);
            if (!$n) {
                $select->remove($fh);
                next;
            }
            if ($fh == $err) {
                $err_text = substr($err_text . $chunk, -8192);
                next;
            }
            $out_seen = 1;
            $partial .= $chunk;
            while ($partial =~ s/\A([^\n]*)\n//) {
                take_line($1);
            }
        }
    }
    # A last line the connection's end cut short is a packet cut short, not an entry.
    $parser->{unparsed}++ if $partial ne '';
    close $in if defined fileno($in);
    if ($select->count) {
        kill 'TERM', $ssh;
        sleep 0.2;
        kill 'KILL', $ssh;
    }
    waitpid($ssh, 0);
}

# Runs read_log, and again when ssh failed before anything came back (VmKit::ssh_retry: a reset of
# QEMU's backlog of one prints nothing), up to 4 times: the remote side only reads the log, and
# nothing of it has been printed yet. Leaves $? as the last ssh's.
sub read_log_retrying {
    for my $attempt (1 .. 4) {
        read_log();
        my $code = $?;
        return if $out_seen || $interrupted || $attempt == 4
            || !VmKit::ssh_retry($code & 127 ? undef : $code >> 8, $err_text) || time - $started > $dump_timeout;
        sleep 0.5 * $attempt;
        $? = $code;
    }
}

read_log_retrying();
if ($missing && !$interrupted) {
    install_reader();
    read_log_retrying();
}
my $ssh_status = $? >> 8;
my $ssh_ended = $? & 127 ? 'ssh was killed by signal ' . ($? & 127) : "ssh exited with status $ssh_status";

if ($interrupted && !defined $wait) {
    print_old() if $section eq 'live' || $section eq 'done';
    exit $signal_status{$interrupted};
}
$err_text =~ s/\s+\z//;
my $err_last = $err_text =~ /([^\n]+)\z/ ? $1 : '';
fail("qnx-mac's reader of the system log isn't in the VM ($reader), even after installing it") if $missing;
if (!$printed_old && !defined $end_status && !defined $live_status) {
    fail('lost the connection to the VM' . ($err_last ne '' ? ": $err_last" : " ($ssh_ended)"))
        if $section ne '' || $ssh_status != 255;
    fail("couldn't reach the VM over SSH" . ($err_last ne '' ? ": $err_last" : '') . '; qnx-mac vm status says whether it is answering');
}
# The reader says why it failed on standard error, and exits 1.
my $dump_status = $live_status // $end_status // 0;
if ($dump_status != 0) {
    (my $said = $err_last) =~ s/\Aqnx-mac-slog: //;
    fail("qnx-mac's reader of the system log failed" . ($said ne '' ? ": $said" : " (status $dump_status)"));
}
push @warnings, "$parser->{unparsed} lines of qnx-mac-slog's output weren't understood, and were left out" if $parser->{unparsed};

# slogger2 ended during a follow or wait (restarted, say): the log it held is gone, and a live reader
# would show nothing more.
if ($slogger2_gone && !$interrupted) {
    my $what = defined $wait ? 'wait' : 'follow';
    if (!defined $wait) {
        print_old();
        print STDERR "qnx-mac: $_\n" for @warnings;
    }
    fail("slogger2 restarted, so the $what ended: the system log it held is gone; qnx-mac log reads the new one");
}

# A follow or wait whose live part ended though nothing asked it to: the VM stopped (its shutdown
# may stop the reader before the connection closes), the connection was lost (ssh killed, the network
# between them gone), or the reader stopped.
if (($section eq 'live' || $section eq 'done') && ($live_status // 1) == 0 && !$interrupted && !defined $closing) {
    my $what = defined $wait ? 'wait' : 'follow';
    if (!defined $wait) {
        print_old();
        print STDERR "qnx-mac: $_\n" for @warnings;
    }
    fail("the persistent VM stopped (qnx-mac vm stop, or its QEMU ended), so the $what ended") if vm_gone();
    fail("lost the connection to the VM, so the $what ended" . ($err_last ne '' ? ": $err_last" : " ($ssh_ended)"))
        unless defined $end_status;
    (my $said = $err_last) =~ s/\Aqnx-mac-slog: //;
    fail("qnx-mac's reader of the system log stopped" . ($said ne '' ? ": $said" : " (status $end_status)") . ", so the $what ended");
}

if ($live && !defined $wait) {
    # A --follow that Ctrl-C (or SIGTERM, SIGHUP) ended.
    print_old();
    print STDERR "qnx-mac: $_\n" for @warnings;
    exit $signal_status{$interrupted // 'INT'};
}

my ($shown, $omitted);
if (defined $wait) {
    # The last --lines of the old entries, then every new one.
    my @old = @matched[0 .. $#matched - $new_count];
    my ($old_shown, $old_omitted) = Slog::select_last(\@old, $last, undef);
    ($shown, $omitted) = Slog::select_last([@$old_shown, @matched[@matched - $new_count .. $#matched]], undef, $max_output);
    $omitted += $old_omitted;
} else {
    ($shown, $omitted) = Slog::select_last(\@matched, $last, $max_output);
}
# A --wait that SIGINT, SIGTERM or SIGHUP ended gives what came so far, and exits as an interrupt
# does, so that a script can tell it from a wait that ran its course.
my $stopped_by = defined $wait && $interrupted && $interrupted ne 'PIPE' ? $interrupted : undef;
my $error = !defined $stopped_by ? undef : $stopped_by eq 'INT' ? 'interrupted' : "interrupted by SIG$stopped_by";
if ($json) {
    out(Slog::entries_json(head => ['ok' => defined $error ? 'false' : 'true'], shown => $shown, matched => scalar @matched,
        omitted => $omitted, extra => [(defined $wait ? ('new_entries' => $new_count) : ()),
            'unparsed_lines' => $parser->{unparsed},
            'warnings' => '[' . join(',', map { json_string($_) } @warnings) . ']'], error => $error) . "\n");
} else {
    out(Slog::entry_text($_)) for @$shown;
    print STDERR "qnx-mac: $_\n" for @warnings;
    if (defined $error) {
        print STDERR "qnx-mac: $error\n";
    } elsif (!@matched) {
        print STDERR "qnx-mac: no entries in the system log match", (defined $wait ? ", and none came in ${wait}s" : ''), "\n";
    } elsif ($omitted) {
        printf STDERR "qnx-mac: the last %d of %d matching entries; --lines all shows every one\n", scalar @$shown, scalar @matched;
    }
}
exit(defined $stopped_by ? $signal_status{$stopped_by} : ($interrupted // '') eq 'PIPE' ? 141 : 0);
