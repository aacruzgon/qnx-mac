#!/usr/bin/perl
# qnx-mac log: QNX's system log (slog2) from the persistent VM, over its SSH connection. QNX's own
# slog2info prints the log on QNX (-f: the time in seconds since the epoch, -t: thread ids, -s:
# severities as numbers; -b: only these buffer sets), pidin gives the running processes' names, and
# Slog.pm parses, filters and prints the entries. bin/qnx-mac runs it with the VM's state and ssh
# options in the environment. Only modules that come with macOS's Perl. See docs/design/log.md.
#
# Usage: log.pl [--program <name>]... [--buffer-set <name>]... [--pid <pid>]... [--severity <level>]
#               [--lines <n>|all] [--follow | --wait <seconds>] [--json] [--max-output <bytes>]
#
# --follow and --wait first print the last --lines entries, then the new ones: the remote command
# prints the log once (slog2info), then runs slog2info -w, which prints it all again before the new
# entries; those it had already printed are skipped. slog2info -w runs until killed, and nothing
# would kill it when the connection ends without it writing, so the remote command keeps the
# connection's standard input open on descriptor 4 and kills it when that ends: when this script
# closes it, or ssh dies. Exit status: 0, 1 when the log couldn't be read (no VM, SSH or slog2info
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

my $vm_state = $ENV{QNX_MAC_LOG_VM} // 'stopped';
my $ssh_port = $ENV{QNX_MAC_LOG_SSH_PORT} // '';
my $ssh_user = $ENV{QNX_MAC_LOG_SSH_USER} || 'root';
my @ssh_options = grep { length } split /\n/, $ENV{QNX_MAC_LOG_SSH_OPTIONS} // '';
$| = 1;

# How long reading the log may take, how long a follow waits for the remote side to stop once asked,
# and how long without a line before the last entry is printed (a message may go on, on the next line).
my $dump_timeout = 60;
my $stop_timeout = 10;
my $quiet_flush = 0.3;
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
my $remote = join(' ',
    # The shell's own messages (a job killed) stay off standard error, which is slog2info's.
    ($live ? 'exec 4<&0 </dev/null 3>&2 2>/dev/null;' : 'exec </dev/null 3>&2 2>/dev/null;'),
    qq{command -v slog2info >/dev/null 2>&1 || { echo '$token missing'; exit 0; };},
    qq{echo '$token pidin'; pidin -F '%a %n' 2>/dev/null;},
    qq{echo '$token slog2info'; slog2info -f -t -s$sets 2>&3; e=\$?;},
    ($live
        ? (qq{echo "$token live \$e";},
           qq{slog2info -w -f -t -s$sets 2>&3 & w=\$!;},
           q{{ read x <&4; kill $w 2>/dev/null; } & r=$!;},
           qq{wait \$w; e=\$?; kill \$r 2>/dev/null; echo "$token end \$e"})
        : qq{echo "$token end \$e"}));

sub ssh_argv { return ('ssh', '-p', $ssh_port, '-T', @ssh_options, "$ssh_user\@127.0.0.1", @_) }

# Starts ssh with the remote command; returns (stdout, stderr, stdin writer, pid). ssh is in a
# process group of its own, so that Ctrl-C reaches this script, which stops the remote side first.
sub start_ssh {
    my ($command) = @_;
    pipe(my $in_r, my $in_w) or die "qnx-mac: pipe: $!\n";
    pipe(my $out_r, my $out_w) or die "qnx-mac: pipe: $!\n";
    pipe(my $err_r, my $err_w) or die "qnx-mac: pipe: $!\n";
    my $pid = fork() // die "qnx-mac: fork: $!\n";
    if ($pid == 0) {
        POSIX::setpgid(0, 0);
        $SIG{$_} = 'DEFAULT' for keys %signal_status;
        close $_ for $in_w, $out_r, $err_r;
        open(STDIN, '<&', $in_r) or POSIX::_exit(126);
        open(STDOUT, '>&', $out_w) or POSIX::_exit(126);
        open(STDERR, '>&', $err_w) or POSIX::_exit(126);
        exec(ssh_argv($command)) or POSIX::_exit(127);
    }
    close $_ for $in_r, $out_w, $err_w;
    return ($out_r, $err_r, $in_w, $pid);
}

# The names of processes that appear during a follow, looked up once each, with a short time limit.
my %names;
my %looked_up;
sub name_of {
    my ($pid) = @_;
    return $names{$pid} if exists $names{$pid} || !$live || $looked_up{$pid}++;
    my ($out, $err, $in, $child) = start_ssh("exec </dev/null; pidin -p $pid -F '%a %n' 2>/dev/null");
    close $in;
    my $text = '';
    my $select = IO::Select->new($out, $err);
    my $until = time + 5;
    while ($select->count && time < $until && !$interrupted) {
        for my $fh ($select->can_read(0.1)) {
            my $n = sysread($fh, my $chunk, 65536);
            if (!$n) { $select->remove($fh) } elsif ($fh == $out) { $text .= $chunk }
        }
    }
    kill 'TERM', $child if $select->count;
    waitpid($child, 0);
    my $found = Slog::process_names($text);
    $names{$pid} = $found->{$pid} if exists $found->{$pid};
    return $names{$pid};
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
    $e->{process} = $names{ $e->{pid} };
    push @matched, $e if Slog::matches($filter, $e, \%names);
}

# A new entry, during --follow or --wait.
sub new_entry {
    my ($e) = @_;
    $e->{process} = name_of($e->{pid});
    return unless Slog::matches($filter, $e, \%names);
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

my ($out, $err, $in, $ssh) = start_ssh($remote);
# Only a follow's remote side reads its input, to know when to stop.
close $in unless $live;
my $select = IO::Select->new($out, $err);
my ($section, $end_status, $missing, $live_status) = ('', undef, 0, undef);
my ($partial, $err_text) = ('', '');
my $parser = Slog::Parser->new;
my $live_parser = Slog::Parser->new;
my %seen;    # the entries printed before the follow, which slog2info -w prints again
my $pidin_text = '';
my $last_data = time;
my $started = time;
my $closing;    # when standard input was closed, asking the remote side to stop

sub take_line {
    my ($line) = @_;
    if (index($line, "$token ") == 0) {
        my $rest = substr($line, length("$token "));
        if ($rest eq 'missing') { $missing = 1; return }
        if ($rest eq 'pidin') { $section = 'pidin'; return }
        if ($rest eq 'slog2info') { %names = %{ Slog::process_names($pidin_text) }; $section = 'dump'; return }
        if ($rest =~ /\Alive (\d+)\z/) {
            $live_status = $1;
            my @rest = $parser->finish;
            old_entry($_) for @rest;
            $seen{ $_->{raw} }++ for @{ $parser->{all} // [] }, @rest;
            delete $parser->{all};
            print_old();
            $section = 'live';
            return;
        }
        if ($rest =~ /\Aend (\d+)\z/) {
            $end_status = $1;
            if ($section eq 'dump') { old_entry($_) for $parser->finish }
            if ($section eq 'live') { live_entries($live_parser->finish) }
            $section = 'done';
            return;
        }
    }
    if ($section eq 'pidin') {
        $pidin_text .= "$line\n";
    } elsif ($section eq 'dump') {
        for my $e ($parser->line($line)) {
            push @{ $parser->{all} }, $e if $live;
            old_entry($e);
        }
    } elsif ($section eq 'live') {
        live_entries($live_parser->line($line));
    }
}

sub live_entries {
    for my $e (@_) {
        if ($seen{ $e->{raw} }) { $seen{ $e->{raw} }--; next }
        new_entry($e);
    }
}

while ($select->count) {
    my $now = time;
    if ($interrupted && !$live) {
        kill 'TERM', $ssh;
        waitpid($ssh, 0);
        exit $signal_status{$interrupted};
    }
    if ($interrupted || (defined $wait && !$closing
            && ($now - $started >= $wait || (defined $first_new_at && $now - $first_new_at >= $wait_settle)))) {
        # Closing ssh's standard input makes the remote side kill slog2info -w.
        $closing //= $now;
        close $in if defined fileno($in);
    }
    if (!$live && $now - $started > $dump_timeout) {
        kill 'TERM', $ssh;
        fail("reading the system log took longer than ${dump_timeout}s; the VM may be overloaded");
    }
    last if defined $closing && $now - $closing > $stop_timeout;
    # The last entry of a burst is printed once nothing has come for a moment.
    if ($section eq 'live' && $live_parser->pending && $now - $last_data >= $quiet_flush) {
        live_entries($live_parser->finish);
    }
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
        $last_data = time;
        $partial .= $chunk;
        while ($partial =~ s/\A([^\n]*)\n//) {
            take_line($1);
        }
    }
}
$partial ne '' and take_line($partial);
close $in if defined fileno($in);
if ($select->count) {
    kill 'TERM', $ssh;
    sleep 0.2;
    kill 'KILL', $ssh;
}
waitpid($ssh, 0);
my $ssh_status = $? >> 8;

if ($interrupted && !defined $wait) {
    print_old() if $section eq 'live' || $section eq 'done';
    exit $signal_status{$interrupted};
}
$err_text =~ s/\s+\z//;
my $err_last = $err_text =~ /([^\n]+)\z/ ? $1 : '';
fail("slog2info isn't in QNX's image, so the system log can't be read") if $missing;
if (!$printed_old && !defined $end_status && !defined $live_status) {
    fail('lost the connection to the VM' . ($err_last ne '' ? ": $err_last" : " (ssh exited with status $ssh_status)"))
        if $section ne '' || $ssh_status != 255;
    fail("couldn't reach the VM over SSH" . ($err_last ne '' ? ": $err_last" : '') . '; qnx-mac vm status says whether it is answering');
}
# slog2info exits 0 even when it fails: what it says on standard error is the failure, when there
# are no entries.
my $said = $err_text ne '' ? "slog2info: $err_last" =~ s/\Aslog2info: slog2info: /slog2info: /r : '';
if ($said ne '') {
    fail("slog2info failed: $said") unless @matched || $printed_old;
    push @warnings, $said;
}
push @warnings, "$parser->{unparsed} lines of slog2info's output weren't understood, and were left out"
    if $parser->{unparsed} + $live_parser->{unparsed};

if ($live && !defined $wait) {
    # A --follow that ended by itself: slog2info -w stopped (slogger2 restarted, say).
    print_old();
    print STDERR "qnx-mac: $_\n" for @warnings;
    fail("slog2info -w stopped (status " . ($end_status // '?') . "), so new entries can't be followed") unless $interrupted;
    exit $signal_status{$interrupted};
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
if ($json) {
    out(Slog::entries_json(head => ['ok' => 'true'], shown => $shown, matched => scalar @matched, omitted => $omitted,
        extra => [(defined $wait ? ('new_entries' => $new_count) : ()),
            'unparsed_lines' => $parser->{unparsed} + $live_parser->{unparsed},
            'warnings' => '[' . join(',', map { json_string($_) } @warnings) . ']']) . "\n");
} else {
    out(Slog::entry_text($_)) for @$shown;
    print STDERR "qnx-mac: $_\n" for @warnings;
    if (!@matched) {
        print STDERR "qnx-mac: no entries in the system log match", (defined $wait ? ", and none came in ${wait}s" : ''), "\n";
    } elsif ($omitted) {
        printf STDERR "qnx-mac: the last %d of %d matching entries; --lines all shows every one\n", scalar @$shown, scalar @matched;
    }
}
exit(($interrupted // '') eq 'PIPE' ? 141 : 0);
