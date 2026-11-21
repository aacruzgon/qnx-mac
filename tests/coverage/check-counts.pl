#!/usr/bin/perl
# Compares the line counts in an lcov file (llvm-cov export -format=lcov, or gcov-lcov.pl's) with the
# "count: <name> <n>" comments in the test programs (tests/coverage/): the count each line has
# when every process's profile is counted once.
#
# Usage: check-counts.pl <lcov file> [--only <name>,...] [--expect <name>=<n>|any ...] <source>...
#   --only      check only these marked lines
#   --expect    the count this case is known to give instead (a fork() counts some lines twice),
#               or any: print it, don't check it (threads that race on counters)
# Prints one line per marked line: file, name, line, expected, counted, ok or DIFFERS. Exits 1 if any
# differs.
use strict;
use warnings;
use File::Basename qw(basename);

my $lcov = shift @ARGV or die "usage: check-counts.pl <lcov file> [--only names] [--expect name=n] <source>...\n";
my (%only, %expect, @sources);
while (@ARGV) {
    my $arg = shift @ARGV;
    if ($arg eq '--only') { $only{$_} = 1 for split /,/, shift @ARGV }
    elsif ($arg eq '--expect') {
        my ($name, $n) = (shift @ARGV) =~ /\A([\w-]+)=(\d+|any)\z/ or die "check-counts.pl: --expect <name>=<n>|any\n";
        $expect{$name} = $n;
    }
    else { push @sources, $arg }
}

# lcov: SF:<file>, then DA:<line>,<count>; a line can appear once per function instance.
my (%counts, $file);
open(my $in, '<', $lcov) or die "check-counts.pl: $lcov: $!\n";
while (<$in>) {
    if (/^SF:(.*)$/) { $file = basename($1) }
    elsif (/^DA:(\d+),(\d+)/ && defined $file) { $counts{$file}{$1} += $2 }
}
close $in;

my $bad = 0;
for my $source (@sources) {
    open(my $s, '<', $source) or die "check-counts.pl: $source: $!\n";
    my $name = basename($source);
    while (my $line = <$s>) {
        next unless $line =~ m{(?:/\*|//) count: ([\w-]+) (\d+)};
        my ($mark, $want) = ($1, $2);
        next if %only && !$only{$mark};
        $want = $expect{$mark} if exists $expect{$mark};
        my $got = $counts{$name}{$.};
        my $ok = $want eq 'any' || (defined $got && $got == $want);
        $bad++ unless $ok;
        printf "  %-12s %-11s line %3d  expected %8s  counted %8s  %s\n", $name, $mark, $., $want,
            defined $got ? $got : 'none', $want eq 'any' ? 'not checked' : $ok ? 'ok' : 'DIFFERS';
    }
    close $s;
}
exit($bad ? 1 : 0);
