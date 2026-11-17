#!/usr/bin/perl
# Compares qnx-mac log's entries with what QNX's slog2info -n prints of the same log, for
# tests/vm-tests.sh: slog2info -n prints each line of a message as an entry of its own, with its
# columns, and leaves empty lines out, so each entry of qnx-mac log --json becomes those lines here,
# and both lists must be the same. With --overlap, for a log that was written to between the two
# reads, only the time both cover counts.
#
# Usage: log-compare.pl [--overlap] <qnx-mac log --json file> <slog2info -n -f -t -s file>
# Prints "same <n>" (n lines) or the first differences.
use strict;
use warnings;
use JSON::PP;
use Encode ();

my $overlap = @ARGV && $ARGV[0] eq '--overlap' ? shift @ARGV : undef;
my ($json_file, $text_file) = @ARGV;
open(my $j, '<:raw', $json_file) or die "log-compare: $json_file: $!\n";
my $result = JSON::PP->new->utf8->decode(do { local $/; <$j> });
my (@ours, @theirs);
for my $e (@{ $result->{entries} }) {
    my $message = $e->{message};
    utf8::encode($message);
    for my $line (split /\n/, $message) {
        next if $line eq '';
        push @ours, join(' ', $e->{epoch_ms}, "$e->{buffer_set}.$e->{pid}", $e->{buffer}, $e->{tid}, $e->{code}, $e->{severity_level}, $line);
    }
}
open(my $t, '<:raw', $text_file) or die "log-compare: $text_file: $!\n";
while (my $line = <$t>) {
    $line =~ s/\r?\n\z//;
    # <s>.<ms> <set>.<pid>[..n] <buffer>[*] <tid> <code> <severity>  <line>
    my ($s, $ms, $file, $buffer, $tid, $code, $level, $text) =
        $line =~ /\A(\d+)\.(\d{3}) +(\S+) +(\S+?)\*? +(\d+) +(\d+) +(\d)  (.*)\z/s or next;
    $file =~ s/\.\.\d+\z//;
    # JSON has U+FFFD for each byte that isn't UTF-8.
    $text = Encode::encode('UTF-8', Encode::decode('UTF-8', $text));
    push @theirs, join(' ', "$s$ms", $file, $buffer, $tid, $code, $level, $text);
}
# The two were read one after the other, and each buffer set's buffers are rings: only the time both
# reads cover counts, for each buffer set, without its first and last millisecond (a ring may have
# dropped part of one).
my %window;
for my $list (\@ours, \@theirs) {
    my %range;
    for (@$list) {
        my ($t, $file) = split / /;
        $range{$file}[0] = $t if !defined $range{$file}[0] || $t < $range{$file}[0];
        $range{$file}[1] = $t if !defined $range{$file}[1] || $t > $range{$file}[1];
    }
    for my $file (keys %range) {
        my $w = $window{$file} //= [0, 9e15, 0];
        $w->[0] = $range{$file}[0] if $range{$file}[0] > $w->[0];
        $w->[1] = $range{$file}[1] if $range{$file}[1] < $w->[1];
        $w->[2]++;
    }
}
my $inside = sub { my ($t, $file) = split / /, $_[0]; my $w = $window{$file}; $w->[2] == 2 && $t > $w->[0] && $t < $w->[1] };
@$_ = grep { $inside->($_) } @$_ for $overlap ? (\@ours, \@theirs) : ();
my %count;
$count{$_}++ for @ours;
$count{$_}-- for @theirs;
my @diff = grep { $count{$_} } sort keys %count;
if (!@diff) {
    print 'same ', scalar(@ours), "\n";
    exit 0;
}
printf "%d differ (ours %d, slog2info's %d):\n", scalar @diff, scalar @ours, scalar @theirs;
printf "  %+d %s\n", $count{$_}, $_ for @diff[0 .. ($#diff < 9 ? $#diff : 9)];
exit 1;
