#!/usr/bin/perl
# Follows a QNX serial console log written by QEMU, started by `qnx-mac run`. Prints the program's
# output (the lines between the run's start and exit markers) as it arrives and exits with the
# program's exit status.
#
# Usage: watch-console.pl <log> <token> <qemu pid> <timeout seconds> <console 0|1> <json 0|1> [<start>
#                         [<result mark> [<spool directory>]]]
#   console 1 also prints the boot messages; json 1 prints one JSON object at the end instead.
#   The timeout counts from <start> (seconds since the epoch), or from when the watcher starts.
#   Just before it gives its result, it creates the file <result mark>, so that qnx-mac can tell
#   when it was killed before that. With json 1, the program's output is kept in files in <spool
#   directory> (a temporary one if none is given) until the result is printed, not in memory.
#   QNX_MAC_RUN_MAX_OUTPUT, if set, bounds each output field (qnx-mac run --max-output).
#   After the program, the run's script says "<token> ended <status>", and when a crash left a core
#   file, sends it between "<token> core <pid> <gzipped bytes>" and "<token> core-end", gzipped and in
#   base64, each line of it starting with ":", or says why not ("<token> core-skipped <pid> <bytes>
#   <reason>"); the core goes into the core store (CoreStore.pm; QNX_MAC_RUN_CORE_STORE,
#   QNX_MAC_CORE_RUN and QNX_MAC_CORE_COPIES come from qnx-mac run). Any other line meanwhile is
#   still program output. The script says "ended" as soon as the program has, before --log's
#   capture: from then on its timeout no longer counts, nor does its run time: the transfer has 120
#   seconds of its own (and the capture's time with --log), so that a program that crashes just
#   before its timeout still gets its core.
#   A core is kept only if it is an ELF core file of at most the size announced; the program can
#   print the markers too (it can read the run's script), so they are checked, not trusted. The core's
#   lines are then taken out of the log, which only its owner can read.
#   With --memcheck (QNX_MAC_MEMCHECK, and the rest of Memcheck.pm's settings), librcheck's events
#   come before the core, the same way, between "<token> memcheck <filtered bytes> <gzipped bytes>"
#   and "<token> memcheck-end", or "<token> memcheck-none" when there were none (Memcheck.pm's
#   oneshot_script); librcheck's own lines are taken out of the program's output, and
#   --memcheck-status's status replaces a 0 when there are findings. UBSan's runtime reports become
#   the result's ubsan.
#   With --log (QNX_MAC_RUN_LOG=1), what the program and its children wrote to QNX's system log comes
#   after librcheck's events, the same way, between "<token> log <program's pid> <bytes> <gzipped
#   bytes>" and "<token> log-end" (or "<token> log-failed"), and becomes the result's log (Slog.pm).
#   With --coverage (QNX_MAC_COVERAGE_DIR, and the rest of Coverage.pm's settings), the program's
#   profiles come after the log, the same way, a file at a time (Coverage.pm's collect_script), and
#   go into the coverage directory, which becomes the result's coverage.
# Exit status: the program's, or 124 on timeout, or 125 if QEMU stopped before the program finished,
# or 130, 143 or 129 if interrupted by SIGINT, SIGTERM or SIGHUP (qnx-mac then stops QEMU), or 141
# if standard output was closed (its reader gone: the run stops at the first write that fails, or
# the result couldn't be printed). If the
# process that started it dies, it stops QEMU and exits without a result, since nobody is left to
# read one.
use strict;
use warnings;
use Time::HiRes qw(time sleep);
use File::Basename ();
use lib File::Basename::dirname(__FILE__);
use RunResult qw(json_string signal_name);
use CoreStore ();
use Memcheck ();
use Slog ();
use Coverage ();
use File::Temp ();
use MIME::Base64 ();
use IO::Uncompress::Gunzip ();
use Fcntl ();

my ($log, $token, $qemu_pid, $timeout, $console, $json, $start, $result_mark, $spool_dir) = @ARGV;
$| = 1;

# SIGPIPE, from a write to a standard output whose reader is gone, is taken as an interrupt too.
my %signal_status = (INT => 130, TERM => 143, HUP => 129, PIPE => 141);
my $interrupted;
for my $name (keys %signal_status) {
    $SIG{$name} = sub { $interrupted //= $name };
}
my $parent = getppid();

# With --json, the one result this watcher owes must come out even if it fails.
$SIG{__DIE__} = sub {
    return if $^S;    # inside an eval
    strip_core_from_log();
    if (defined $result_mark && open(my $mark, '>', $result_mark)) { close $mark }
    return unless $json;
    print '{"ok":false,"exit_code":126,"vm":"one-shot","error":', json_string($_[0]), "}\n";
    exit 126;
};

my $begin = time;
$start //= $begin;
my ($booted_at, $status, $failure);
# The program's status once the script says it ended, the core being received, and the result.
my ($ended_status, $ended_at, $receiving, $core);
# The stop signal's number, when a stop signal stopped the program ("<token> stopped <number>", just
# before "ended"): its status is then 128 + that, and the script ended it.
my $stopped;
# --memcheck: librcheck's events being received ({ bytes, gzipped, base64 }), and the result.
my $memcheck_on = Memcheck::enabled();
my ($events, $memcheck, $memcheck_why);
my $ubsan = Memcheck::Ubsan->new;
# --log: the capture being received ({ pid, bytes, gzipped, base64 }), and the result.
my $log_on = ($ENV{QNX_MAC_RUN_LOG} // '') eq '1';
# The most bytes of entries the capture holds; the run's script sends 256 KB more at most, for its
# lists of files and processes.
my $log_max = ($ENV{QNX_MAC_RUN_LOG_MAX} // '') =~ /\A[1-9][0-9]{0,11}\z/ ? $ENV{QNX_MAC_RUN_LOG_MAX} : 1048576;
my $log_text_max = $log_max + 262144;
my ($log_capture, $run_log);
# A run whose log can't be captured (qnx-mac's reader couldn't be built) says why.
$run_log = { entries => [], error => $ENV{QNX_MAC_RUN_LOG_ERROR} } if $log_on && ($ENV{QNX_MAC_RUN_LOG_ERROR} // '') ne '';
# After the program's end: 120 seconds for what the script sends then, and with --log the time its
# capture may take on QNX (QNX_MAC_RUN_LOG_SECONDS), none of which counts against the timeout.
my $log_seconds = ($ENV{QNX_MAC_RUN_LOG_SECONDS} // '') =~ /\A[1-9][0-9]{0,3}\z/ ? $ENV{QNX_MAC_RUN_LOG_SECONDS} : 30;
# --coverage: the profiles being received, and the profile runtime's lines on standard error.
my $coverage_on = Coverage::enabled();
my $coverage_in = Coverage::collecting() ? Coverage::Receiver->new($token) : undef;
my @coverage_messages;
my $transfer_seconds = 120 + ($log_on ? $log_seconds : 0) + ($coverage_in ? 120 : 0);
my @recent;
# The program's lines, each followed by \n in its files; the last \n is left out of the result.
my $spool;
if ($json) {
    $spool_dir = File::Temp::tempdir(CLEANUP => 1) unless defined $spool_dir && $spool_dir ne '';
    $spool = RunResult::Spool->new($spool_dir, RunResult::max_output());
}
sub program_line {
    my ($stream, $line) = @_;
    # Without --json, standard error shares the console with standard output, so librcheck's own
    # lines are looked for in both.
    return if $memcheck_on && ($stream eq 'stderr' || !$json) && Memcheck::librcheck_line($line);
    $ubsan->line($line) if $stream eq 'stderr' || !$json;
    push @coverage_messages, $line if $coverage_in && ($stream eq 'stderr' || !$json) && @coverage_messages < 20 && Coverage::runtime_line($line);
    if ($spool) {
        $spool->add($stream, "$line\n");
    } elsif ($stream eq 'stdout') {
        print "$line\n";
    }
}
my $buffer = '';
my $fh;

sub handle_line {
    my ($line) = @_;
    # The console turns each \n into \r\n: one \r goes, so that a program's own \r at the end of a
    # line stays, as in a persistent VM.
    $line =~ s/\r$//;
    if (!defined $booted_at) {
        $line =~ s/\r+$//;
        if (index($line, "$token start") >= 0) {
            $booted_at = time;
            printf STDERR "qnx-mac: QNX booted in %.0fs, running the program\n", $booted_at - $begin
                unless $json;
            return;
        }
        print "$line\n" if $console && !$json;
        push @recent, $line;
        shift @recent if @recent > 30;
        # Before the program, only QNX's boot writes to the console: another token's start marker
        # means the image holds another run's script, and this run's start would never come: the run
        # stops at once rather than at its timeout.
        if ($line =~ /\b(qnx-mac-[0-9a-f]{16}) start\z/ && $1 ne $token) {
            $failure = "QNX booted an image that holds another run's script ($1, not this run's $token): "
                . "the image build didn't see this run's files, so the program may not have run. Run the command again";
            $status = 126;
        }
        return;
    }
    if ($events) {
        # The events' own lines, as for a core below.
        if ($line =~ m{\A:([A-Za-z0-9+/=]*)\r*\z}) {
            $events->{base64} .= $1 unless $events->{discard};
            if (length($events->{base64}) > 2 * $events->{gzipped} + 1024) {
                $events->{discard} = 1;
                $events->{base64} = '';
                $memcheck_why = "librcheck's events arrived damaged over the console";
            }
            return;
        }
        if (index($line, "$token memcheck-end") >= 0) {
            events_received();
            return;
        }
    }
    if ($log_capture) {
        if ($line =~ m{\A:([A-Za-z0-9+/=]*)\r*\z}) {
            $log_capture->{base64} .= $1 unless $log_capture->{discard};
            if (length($log_capture->{base64}) > 2 * $log_capture->{gzipped} + 1024) {
                $log_capture->{discard} = 1;
                $log_capture->{base64} = '';
                $run_log = { entries => [], error => "the system log's entries arrived damaged over the console" };
            }
            return;
        }
        if (index($line, "$token log-end") >= 0) {
            log_received();
            return;
        }
    }
    if ($log_on && !$log_capture && !$events && !$receiving && defined $ended_at && !defined $run_log) {
        if ((my $c = index($line, "$token log ")) >= 0) {
            my ($pid, $bytes, $gzipped) = substr($line, $c + length("$token log ")) =~ /\A(\d{1,10})\s+(\d{1,12})\s+(\d{1,12})\s*\z/;
            if (defined $gzipped && $gzipped <= 2 * $log_text_max + 65536) {
                $log_capture = { pid => $pid, bytes => $bytes, gzipped => $gzipped, base64 => '' };
            } else {
                $log_capture = { discard => 1, gzipped => 0, base64 => '' };
                $run_log = { entries => [], error => "the system log's entries were larger than the console may bring" };
            }
            return;
        }
        if (index($line, "$token log-failed") >= 0) {
            $run_log = { entries => [], error => "QNX couldn't compress the system log's entries for the console" };
            return;
        }
    }
    if ($memcheck_on && !$events && !$receiving && defined $ended_at && !defined $memcheck && !defined $memcheck_why) {
        if ((my $c = index($line, "$token memcheck ")) >= 0) {
            my ($bytes, $gzipped) = substr($line, $c + length("$token memcheck ")) =~ /\A(\d{1,12})\s+(\d{1,12})\s*\z/;
            if (defined $gzipped && $gzipped <= 2 * Memcheck::settings()->{max} + 65536) {
                $events = { bytes => $bytes, gzipped => $gzipped, base64 => '' };
            } else {
                $events = { discard => 1, gzipped => 0, base64 => '' };
                $memcheck_why = "librcheck's events were larger than the console may bring";
            }
            return;
        }
        if (index($line, "$token memcheck-none") >= 0) {
            $memcheck_why = 'librcheck wrote no events: the program ended before librcheck started';
            return;
        }
        if (index($line, "$token memcheck-failed") >= 0) {
            $memcheck_why = "QNX couldn't compress librcheck's events for the console";
            return;
        }
    }
    # The profiles, after librcheck's events and the log, before the core.
    if ($coverage_in && defined $ended_at && !$events && !$log_capture && !$receiving) {
        return if $coverage_in->line($line);
    }
    if ($receiving) {
        # The core's own lines; anything else is handled as it would be without a core under way.
        if ($line =~ m{\A:([A-Za-z0-9+/=]*)\r*\z}) {
            return if $receiving->{discard};
            $receiving->{base64} .= $1;
            my $whole = length($receiving->{base64}) - length($receiving->{base64}) % 4;
            my $bytes = MIME::Base64::decode_base64(substr($receiving->{base64}, 0, $whole, ''));
            $receiving->{got} += length $bytes;
            if ($receiving->{got} > $receiving->{bytes}) {
                core_failed("it arrived damaged over the console (more than the $receiving->{bytes} bytes announced)");
                return;
            }
            print { $receiving->{fh} } $bytes or core_failed("couldn't write it on the Mac: $!");
            return;
        }
        if (index($line, "$token core-end") >= 0) {
            core_received();
            return;
        }
    }
    my $at = index($line, "$token stopped ");
    if ($at >= 0 && !defined $ended_at) {
        my $before = substr($line, 0, $at);
        if ($spool) {
            $spool->add('stdout', $before) if $before ne '';
        } else {
            program_line('stdout', $before) if $before ne '';
        }
        ($stopped) = substr($line, $at + length("$token stopped ")) =~ /\A(\d+)/;
        $stopped = RunResult::stop_signal($stopped);
        return;
    }
    $at = index($line, "$token ended ");
    if ($at >= 0) {
        my $before = substr($line, 0, $at);
        # Standard output with no newline yet: with --json, the marked lines of the program's last
        # standard error can still follow (the filter writes them after this marker), so the text
        # goes into the result as the program wrote it, with no newline added, as before "err".
        if ($spool) {
            $spool->add('stdout', $before) if $before ne '';
        } else {
            program_line('stdout', $before) if $before ne '';
        }
        ($ended_status) = substr($line, $at + length("$token ended ")) =~ /(\d+)/;
        $ended_status = 255 if !defined $ended_status || $ended_status > 255;
        $ended_at = time;
        return;
    }
    if (!$receiving && (my $c = index($line, "$token core ")) >= 0) {
        my ($pid, $bytes) = substr($line, $c + length("$token core ")) =~ /\A(\d{1,10})\s+(\d{1,12})\s*\z/;
        core_start($pid, $bytes) if defined $bytes;
        return;
    }
    if ((my $c = index($line, "$token core-skipped ")) >= 0) {
        my ($pid, $bytes, $why) = substr($line, $c + length("$token core-skipped ")) =~ /(\d+)\s+(\d+)\s+(\S+)/;
        $core = { pid => $pid, skipped => skip_reason($why // '', $bytes // 0) };
        return;
    }
    $at = index($line, "$token exit ");
    if ($at >= 0) {
        my $before = substr($line, 0, $at);
        program_line('stdout', $before) if $before ne '';
        ($status) = substr($line, $at + length("$token exit ")) =~ /(\d+)/;
        $status = 255 if !defined $status || $status > 255;
        return;
    }
    # With --json, the program's standard error reaches the console through a filter that marks
    # each line (see the run script in bin/qnx-mac).
    my $mark = index($line, "$token err ");
    if ($mark >= 0) {
        # Standard output with no newline yet, which the marked line followed on the console.
        $spool->add('stdout', substr($line, 0, $mark)) if $spool && $mark > 0;
        program_line('stderr', substr($line, $mark + length("$token err ")));
        return;
    }
    program_line('stdout', $line);
}

# The events have all arrived: they are uncompressed and read. A program can print the markers too, so
# what arrived is checked: gzip data of the size announced, at most the cap once uncompressed.
sub events_received {
    my $e = $events;
    $events = undef;
    return if $e->{discard};
    my $gzipped = MIME::Base64::decode_base64($e->{base64});
    if (length $gzipped != $e->{gzipped}) {
        $memcheck_why = "librcheck's events arrived damaged over the console (" . length($gzipped) . " of $e->{gzipped} bytes)";
        return;
    }
    my $text = '';
    my $z = IO::Uncompress::Gunzip->new(\$gzipped);
    my $max = Memcheck::settings()->{max};
    if ($z) {
        my $chunk;
        while ((my $n = $z->read($chunk, 65536)) > 0) {
            $text .= $chunk;
            last if length $text > $max;
        }
    }
    if (!$z || $z->error || length $text > $max) {
        $memcheck_why = "librcheck's events arrived damaged over the console";
        return;
    }
    $memcheck = Memcheck::result(text => $text, bytes => $e->{bytes});
}

# --log: the capture has arrived; it is checked as librcheck's events are, then read.
sub log_received {
    my $c = $log_capture;
    $log_capture = undef;
    return if $c->{discard};
    my $gzipped = MIME::Base64::decode_base64($c->{base64});
    my $text = '';
    my $z = length $gzipped == $c->{gzipped} ? IO::Uncompress::Gunzip->new(\$gzipped) : undef;
    if ($z) {
        my $chunk;
        while ((my $n = $z->read($chunk, 65536)) > 0) {
            $text .= $chunk;
            last if length $text > $log_text_max;
        }
    }
    if (!$z || $z->error || length $text > $log_text_max) {
        $run_log = { entries => [], error => "the system log's entries arrived damaged over the console" };
        return;
    }
    $run_log = Slog::run_log($text, $token, $c->{pid} || undef, $ENV{QNX_MAC_RUN_LOG_NAME}, $log_max);
}

# Why the run's script didn't send a core it found.
sub skip_reason {
    my ($why, $bytes) = @_;
    return '--no-core' if $why eq 'no-core';
    if ($why eq 'too-large') {
        my $max = $ENV{QNX_MAC_CORE_CONSOLE_MAX} // '';
        $max = 16 unless $max =~ /\A[0-9]+\z/;
        return sprintf('larger than %d MB gzipped (%s): run in the persistent VM (qnx-mac vm start) to keep it',
            $max, CoreStore::human_size($bytes));
    }
    return "QNX couldn't compress it for the console" if $why eq 'gzip-failed';
    return "QNX didn't send it ($why)";
}

# The largest core the console may bring, gzipped (bin/qnx-mac's core_console_max), and the most
# that one may take once uncompressed: dumper -H 128M keeps cores of large processes small.
sub console_max {
    my $mb = $ENV{QNX_MAC_CORE_CONSOLE_MAX} // '';
    $mb = 16 unless $mb =~ /\A[0-9]+\z/;
    return $mb * 1048576;
}
my $core_max_bytes = 1024 * 1048576;

my ($core_dir, $core_sent);
sub core_start {
    my ($pid, $bytes) = @_;
    $core_sent = 1;
    if ($bytes > console_max()) {
        # Only a program faking the markers sends more than the script would. Its lines are dropped.
        $core = { pid => $pid, skipped => 'it was larger than the console may bring (' . CoreStore::human_size($bytes) . ')' };
        $receiving = { pid => $pid, discard => 1 };
        return;
    }
    $core_dir //= File::Temp::tempdir('core.XXXXXX', DIR => File::Basename::dirname($log), CLEANUP => 1);
    open(my $fh, '>:raw', "$core_dir/core.gz") or die "qnx-mac: can't write $core_dir/core.gz: $!\n";
    $receiving = { pid => $pid, bytes => $bytes, fh => $fh, base64 => '', got => 0, started => time };
}

# Gives up on the core being received: the rest of its lines, up to core-end, are dropped.
# Usage: core_failed <why>
sub core_failed {
    my ($why) = @_;
    return unless $receiving && !$receiving->{discard};
    close $receiving->{fh};
    unlink "$core_dir/core.gz";
    $core = { pid => $receiving->{pid}, skipped => $why };
    $receiving->{discard} = 1;
}

sub core_received {
    my $r = $receiving;
    $receiving = undef;
    return if $r->{discard};
    print { $r->{fh} } MIME::Base64::decode_base64($r->{base64}) if $r->{base64} ne '';
    if (!close $r->{fh}) {
        unlink "$core_dir/core.gz";
        $core = { pid => $r->{pid}, skipped => "couldn't write it on the Mac: $!" };
        return;
    }
    my $got = -s "$core_dir/core.gz";
    if ($got != $r->{bytes}) {
        unlink "$core_dir/core.gz";
        $core = { pid => $r->{pid}, skipped => "it arrived damaged over the console ($got of $r->{bytes} bytes)" };
        return;
    }
    my $why = gunzip_core("$core_dir/core.gz", "$core_dir/core");
    unlink "$core_dir/core.gz";
    if (defined $why) {
        unlink "$core_dir/core";
        $core = { pid => $r->{pid}, skipped => $why };
        return;
    }
    my $name = CoreStore::run_name($ENV{QNX_MAC_CORE_RUN});
    $core = CoreStore::keep_run_core(core => "$core_dir/core", name => $name // 'program', pid => $r->{pid},
        exit_code => $ended_status, signal => signal_name($ended_status // 0), vm => 'one-shot',
        qnx_path => "$CoreStore::qnx_dir/" . ($name // 'program') . "-$r->{pid}.core", copies => $ENV{QNX_MAC_CORE_COPIES});
}

# Uncompresses a core that arrived, up to $core_max_bytes, and checks that it is an ELF core file
# (ET_CORE). Returns why not, or undef. Usage: gunzip_core <gzip file> <core file>
sub gunzip_core {
    my ($from, $to) = @_;
    my $z = IO::Uncompress::Gunzip->new($from)
        or return "it arrived damaged over the console ($IO::Uncompress::Gunzip::GunzipError)";
    sysopen(my $out, $to, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), 0600)
        or return "couldn't write it on the Mac: $!";
    binmode $out;
    my ($total, $head, $chunk) = (0, '');
    while ((my $n = $z->read($chunk, 1048576)) > 0) {
        $total += $n;
        return 'it was larger than a core may be (over ' . CoreStore::human_size($core_max_bytes) . ')' if $total > $core_max_bytes;
        $head .= substr($chunk, 0, 18 - length $head) if length $head < 18;
        print $out $chunk or return "couldn't write it on the Mac: $!";
    }
    return "it arrived damaged over the console ($IO::Uncompress::Gunzip::GunzipError)" if $z->error;
    close $out or return "couldn't write it on the Mac: $!";
    # e_ident starts \x7fELF; e_type, at 16, is 4 (ET_CORE), little-endian on aarch64.
    return "what arrived isn't a core file" unless length $head == 18 && substr($head, 0, 4) eq "\x7fELF"
        && unpack('v', substr($head, 16, 2)) == 4;
    return undef;
}

# Takes the core's lines out of the console log once the run is over, so that the core is only in
# the store: the log keeps a line saying they were there. QEMU may still be writing the old file;
# what it writes after the run doesn't matter.
sub strip_core_from_log {
    return unless $core_sent;
    $core_sent = 0;
    open(my $in, '<:raw', $log) or return;
    my $tmp = "$log.strip.$$";
    sysopen(my $out, $tmp, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_TRUNC(), 0600) or return;
    binmode $out;
    my ($in_core, $removed) = (0, 0);
    while (my $line = <$in>) {
        if ($in_core && $line =~ m{\A:[A-Za-z0-9+/=]*\r*\n?\z}) { $removed++; next }
        if ($in_core) {
            print $out "[qnx-mac: $removed lines of a core file were taken out of this log]\r\n" if $removed;
            ($in_core, $removed) = (0, 0);
        }
        $in_core = 1 if index($line, "$token core ") >= 0;
        print $out $line;
    }
    print $out "[qnx-mac: $removed lines of a core file were taken out of this log]\r\n" if $removed;
    close $in;
    close $out or do { unlink $tmp; return };
    rename($tmp, $log) or unlink $tmp;
}

# Once the program has ended, the run ends with its status whatever happens to the core's transfer.
sub end_after_program {
    my ($why) = @_;
    core_failed("its transfer over the console was cut short: $why");
    $status = $ended_status;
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
    if (getppid() != $parent) {
        kill 'TERM', $qemu_pid;
        exit 1;
    }
    if (defined $interrupted) {
        handle_line($buffer) if defined $booted_at && $buffer ne '' && !$receiving;
        core_failed('the run was interrupted');
        $failure = $interrupted eq 'INT'  ? 'interrupted'
                 : $interrupted eq 'PIPE' ? 'standard output was closed, so the run was stopped'
                 :                          "interrupted by SIG$interrupted";
        $status = $signal_status{$interrupted};
        last;
    }
    if (defined $ended_at) {
        if (time - $ended_at > $transfer_seconds) {
            end_after_program("it took over ${transfer_seconds}s");
            last;
        }
    } elsif (time - $start > $timeout) {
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
        if (defined $ended_at) {
            end_after_program('QEMU stopped');
            last;
        }
        $failure = defined $booted_at ? "QEMU stopped before the program finished"
                                      : "QEMU stopped before QNX finished booting";
        $status = 125;
        last;
    }
    sleep 0.1 unless $got;
}

# The run's script said the program's end before its core's: the transfer stopped half way.
core_failed("its transfer over the console didn't finish");
if ($memcheck_on && !defined $memcheck) {
    $memcheck_why //= $events ? "librcheck's events didn't finish arriving over the console"
        : defined $ended_at ? "librcheck's events didn't arrive over the console"
        : "the program didn't finish, and a one-shot run's events come only after it has";
    $memcheck = Memcheck::result(text => undef, why => $memcheck_why);
}
if ($log_on && !defined $run_log) {
    $run_log = { entries => [], error => $log_capture ? "the system log's entries didn't finish arriving over the console"
        : defined $ended_at ? "the system log's entries didn't arrive over the console"
        : "the program didn't finish, and a one-shot run's log entries come only after it has" };
}
# Whether a stop signal stopped the program, which the script then ended: its status says that signal.
sub program_stopped { return defined $stopped && defined $status && $status == 128 + $stopped ? 1 : 0 }

# --coverage: the profiles that came, written into the coverage directory and summarised.
my $coverage;
if ($coverage_on) {
    my $program_status = defined $failure ? undef : $status;
    $coverage = Coverage::finish(
        receiver => $coverage_in,
        signal => defined $program_status && $program_status > 128 ? signal_name($program_status) : undef,
        stopped => !defined $failure && program_stopped(),
        failure => !defined $failure ? undef : $status == 124 ? 'timeout' : defined $interrupted ? 'interrupted' : 'lost',
        why => !defined $failure ? ($coverage_in && $coverage_in->receiving ? "the profiles didn't finish arriving over the console" : "the profiles didn't arrive over the console")
            : $status == 124 && defined $booted_at ? "the program didn't finish, and a one-shot run's profiles come back only after it has (in the persistent VM, qnx-mac vm start, continuous mode keeps a timed-out program's counts)"
            : defined $interrupted ? 'the run was interrupted before the profiles came back'
            : "the program didn't finish, and a one-shot run's profiles come back only after it has",
        messages => \@coverage_messages);
}
strip_core_from_log();
# A signal librcheck caught ended the program with SIGABRT: the status is the program's own signal's.
my $qnx_signal;
($status, $qnx_signal) = Memcheck::signal_status($memcheck, $status) unless defined $failure;
my $signal = !defined $failure ? signal_name($status) : undef;
my $was_stopped = !defined $failure && program_stopped();
my $signal_source = !defined $signal ? undef : $was_stopped ? 'stop' : defined $qnx_signal ? 'memcheck' : $core ? 'core' : 'status';
my $program_status = $status;
$status = Memcheck::apply_status($memcheck, $status) unless defined $failure;
if (defined $result_mark) {
    if (open(my $mark, ">", $result_mark)) { close $mark }
}

my $end = time;
if ($json) {
    # Each output field is written straight from its file.
    $| = 0;
    print '{' . join(',',
        '"ok":' . ($status == 0 ? 'true' : 'false'),
        "\"exit_code\":$status",
        '"signal":' . (defined $signal ? json_string($signal) : 'null'),
        '"signal_source":' . (defined $signal_source ? json_string($signal_source) : 'null'),
        sprintf('"boot_seconds":%s', defined $booted_at ? sprintf('%.1f', $booted_at - $begin) : 'null'),
        sprintf('"run_seconds":%s', defined $booted_at ? sprintf('%.1f', ($ended_at // $end) - $booted_at) : 'null'),
    );
    for my $name (qw(output stdout stderr)) {
        print ',';
        $spool->print_field(\*STDOUT, $name);
    }
    print ',"vm":"one-shot"';
    print ',"core":' . CoreStore::run_core_json($core);
    print ',"memcheck":' . Memcheck::to_json($memcheck);
    print ',"ubsan":' . $ubsan->to_json;
    print ',"log":' . Slog::run_log_json($run_log, RunResult::max_output());
    print ',"coverage":' . Coverage::to_json($coverage);
    if (defined $failure) {
        print ',"error":' . json_string($failure);
        print ',"console_tail":' . json_string(join("\n", @recent)) unless defined $booted_at;
    }
    print "}\n";
} elsif (defined $failure) {
    print STDERR "qnx-mac: $failure\n";
    if (!defined $booted_at && !$console && @recent) {
        print STDERR "qnx-mac: last console lines:\n";
        print STDERR "  $_\n" for @recent;
    }
    print STDERR Memcheck::report_text($memcheck, $core), $ubsan->report_text, Slog::run_log_text($run_log) if defined $booted_at;
    print STDERR Coverage::report_text($coverage);
} else {
    printf STDERR "qnx-mac: exit status %d%s after %.1fs\n", $program_status,
        $was_stopped ? " ($signal)" : Memcheck::signal_text($signal, $core, $qnx_signal), ($ended_at // $end) - $booted_at;
    print STDERR RunResult::stopped_text($signal) if $was_stopped;
    print STDERR CoreStore::run_report_text($core);
    print STDERR Memcheck::report_text($memcheck, $core), $ubsan->report_text;
    print STDERR "qnx-mac: exiting with $status (--memcheck-status), for memcheck's findings\n" if $memcheck && $memcheck->{status_applied};
    print STDERR Slog::run_log_text($run_log);
    print STDERR Coverage::report_text($coverage);
}
# A result its reader didn't take (gone before it was printed) is 141, as SIGPIPE gives, unless
# the run was interrupted first.
close(STDOUT) or !$!{EPIPE} or $interrupted //= 'PIPE';
exit(($interrupted // '') eq 'PIPE' ? $signal_status{PIPE} : $status);
