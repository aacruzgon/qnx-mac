#!/usr/bin/perl
# Reads an events file that QNX's librcheck wrote, as qnx-mac run --memcheck does once the file is on
# the Mac (Memcheck.pm), and prints the findings with their stacks symbolised: the memcheck object of
# run --json, or the text run prints. For tests (tests/memcheck.sh), and for an events file kept by
# hand (--env MALLOC_FILE=... with qnx-mac run, then copied from QNX).
#
# Usage: memcheck.pl [--json] [--mode report|leaks|abort] [--stacks] [--dir <directory>] [--max <bytes>]
#                    [--bytes <n>] <events file>
#   --dir    the program and its libraries as they ran, named as on QNX (default: the events file's
#            directory); QNX's own libraries come from the target files (QNX_MAC_SYSROOT)
#   --max    the most bytes read, as a run's cap (default 1 MB); --bytes the size the file had on QNX,
#            when it was cut there
# Exit status: 0, or 1 for bad arguments or a file that can't be read.
use strict;
use warnings;
use File::Basename ();
use lib File::Basename::dirname(__FILE__);
use Getopt::Long ();
use Memcheck ();

my ($json, $mode, $stacks, $dir, $max, $bytes) = (0, 'report', 0);
Getopt::Long::Configure('no_ignore_case');
Getopt::Long::GetOptions('json' => \$json, 'mode=s' => \$mode, 'stacks' => \$stacks, 'dir=s' => \$dir,
    'max=i' => \$max, 'bytes=i' => \$bytes) or exit 1;
my ($file) = @ARGV;
if (!defined $file || @ARGV != 1 || $mode !~ /\A(?:report|leaks|abort)\z/) {
    print STDERR "usage: memcheck.pl [--json] [--mode report|leaks|abort] [--stacks] [--dir <directory>] [--max <bytes>] [--bytes <n>] <events file>\n";
    exit 1;
}
open(my $f, '<:raw', $file) or do { print STDERR "memcheck.pl: can't read $file: $!\n"; exit 1 };
my $text = do { local $/; <$f> } // '';
close $f;
$ENV{QNX_MAC_MEMCHECK} = $mode;
$ENV{QNX_MAC_MEMCHECK_STACKS} = $stacks ? 1 : 0;
$ENV{QNX_MAC_MEMCHECK_MAX} = $max if defined $max;
$ENV{QNX_MAC_CORE_COPIES} = $dir // File::Basename::dirname($file);
$ENV{QNX_MAC_SYSROOT} //= ($ENV{QNX_MAC_HOME} // "$ENV{HOME}/.qnx-mac") . '/qnx800';
my $cap = Memcheck::settings()->{max};
my $result = Memcheck::result(text => substr($text, 0, $cap), bytes => $bytes // length $text);
if ($json) {
    print Memcheck::to_json($result), "\n";
} else {
    print Memcheck::report_text($result, undef);
}
exit 0;
