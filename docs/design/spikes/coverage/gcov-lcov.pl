#!/usr/bin/perl
# Turns llvm-cov gcov's .gcov files into lcov's line records (SF and DA), for check-counts.pl.
# Usage: gcov-lcov.pl <file.gcov>...
use strict;
use warnings;

for my $gcov (@ARGV) {
    open(my $in, '<', $gcov) or die "gcov-lcov.pl: $gcov: $!\n";
    my $source = $gcov =~ s/\.gcov\z//r;
    print "SF:$source\n";
    while (<$in>) {
        # "<count>:<line>:<text>", with ##### or ===== for a line never run and - for no code.
        next unless /\A\s*(\d+|#####|=====)\*?:\s*(\d+):/;
        my ($count, $line) = ($1, $2);
        print "DA:$line,", ($count =~ /\A\d+\z/ ? $count : 0), "\n";
    }
    print "end_of_record\n";
    close $in;
}
