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
#   base64, or says why not ("<token> core-skipped <pid> <bytes> <reason>"); the core goes into the
#   core store (CoreStore.pm; QNX_MAC_RUN_CORE_STORE, QNX_MAC_CORE_RUN and QNX_MAC_CORE_COPIES come from
#   qnx-mac run). Once the program has ended, its timeout no longer counts: the transfer has 120
#   seconds of its own, so that a program that crashes just before its timeout still gets its core.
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
use File::Temp ();
use MIME::Base64 ();
use IO::Uncompress::Gunzip ();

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
my $transfer_seconds = 120;
my @recent;
# The program's lines, each followed by \n in its files; the last \n is left out of the result.
my $spool;
if ($json) {
    $spool_dir = File::Temp::tempdir(CLEANUP => 1) unless defined $spool_dir && $spool_dir ne '';
    $spool = RunResult::Spool->new($spool_dir, RunResult::max_output());
}
sub program_line {
    my ($stream, $line) = @_;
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
        return;
    }
    if ($receiving) {
        if (index($line, "$token core-end") >= 0) {
            core_received();
        } else {
            $line =~ s/\s+//g;
            $receiving->{base64} .= $line;
            my $whole = length($receiving->{base64}) - length($receiving->{base64}) % 4;
            print { $receiving->{fh} } MIME::Base64::decode_base64(substr($receiving->{base64}, 0, $whole, ''))
                or core_failed("couldn't write it on the Mac: $!");
        }
        return;
    }
    my $at = index($line, "$token ended ");
    if ($at >= 0) {
        my $before = substr($line, 0, $at);
        program_line('stdout', $before) if $before ne '';
        ($ended_status) = substr($line, $at + length("$token ended ")) =~ /(\d+)/;
        $ended_status = 255 if !defined $ended_status || $ended_status > 255;
        $ended_at = time;
        return;
    }
    if ((my $c = index($line, "$token core ")) >= 0) {
        my ($pid, $bytes) = substr($line, $c + length("$token core ")) =~ /(\d+)\s+(\d+)/;
        core_start($pid, $bytes);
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

my $core_dir;
sub core_start {
    my ($pid, $bytes) = @_;
    $core_dir //= File::Temp::tempdir('core.XXXXXX', DIR => File::Basename::dirname($log), CLEANUP => 1);
    open(my $fh, '>:raw', "$core_dir/core.gz") or die "qnx-mac: can't write $core_dir/core.gz: $!\n";
    $receiving = { pid => $pid, bytes => $bytes, fh => $fh, base64 => '', started => time };
}

# Gives up on the core being received. Usage: core_failed <why>
sub core_failed {
    my ($why) = @_;
    return unless $receiving;
    close $receiving->{fh};
    $core = { pid => $receiving->{pid}, skipped => $why };
    $receiving = undef;
}

sub core_received {
    my $r = $receiving;
    print { $r->{fh} } MIME::Base64::decode_base64($r->{base64}) if $r->{base64} ne '';
    close $r->{fh} or return core_failed("couldn't write it on the Mac: $!");
    $receiving = undef;
    my $got = -s "$core_dir/core.gz";
    if ($got != $r->{bytes}) {
        $core = { pid => $r->{pid}, skipped => "it arrived damaged over the console ($got of $r->{bytes} bytes)" };
        return;
    }
    if (!IO::Uncompress::Gunzip::gunzip("$core_dir/core.gz" => "$core_dir/core")) {
        $core = { pid => $r->{pid}, skipped => "it arrived damaged over the console ($IO::Uncompress::Gunzip::GunzipError)" };
        return;
    }
    unlink "$core_dir/core.gz";
    my $name = CoreStore::run_name($ENV{QNX_MAC_CORE_RUN});
    $core = CoreStore::keep_run_core(core => "$core_dir/core", name => $name // 'program', pid => $r->{pid},
        exit_code => $ended_status, signal => signal_name($ended_status // 0), vm => 'one-shot',
        qnx_path => "$CoreStore::qnx_dir/" . ($name // 'program') . "-$r->{pid}.core", copies => $ENV{QNX_MAC_CORE_COPIES});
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

my $signal = !defined $failure ? signal_name($status) : undef;
my $signal_source = !defined $signal ? undef : $core ? 'core' : 'status';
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
} else {
    printf STDERR "qnx-mac: exit status %d%s after %.1fs\n", $status,
        defined $signal ? ($core ? " ($signal)" : " (probably $signal)") : '', ($ended_at // $end) - $booted_at;
    print STDERR CoreStore::run_report_text($core);
}
# A result its reader didn't take (gone before it was printed) is 141, as SIGPIPE gives, unless
# the run was interrupted first.
close(STDOUT) or !$!{EPIPE} or $interrupted //= 'PIPE';
exit(($interrupted // '') eq 'PIPE' ? $signal_status{PIPE} : $status);
