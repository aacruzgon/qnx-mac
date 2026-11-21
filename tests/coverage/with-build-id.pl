#!/usr/bin/perl
# Writes a copy of a raw profile with a build ID in it, as QNX's profile runtime writes one for each
# module: for the tests on the Mac, whose profiles come from macOS builds (which write none) and stand
# for QNX builds' profiles. The build IDs section goes right after the header (each ID: its length as
# a 64-bit word, its bytes, zeros to a multiple of 8), and the header's BinaryIdsSize says its size.
# The header's size is read from Homebrew's InstrProfData.inc (one 64-bit word per
# INSTR_PROF_RAW_HEADER), for the raw format version it names; the profile must have no build ID yet.
#
# Usage: with-build-id.pl <profile> <build ID in hexadecimal> <output>
# Environment: QNX_MAC_LLVM (Homebrew's LLVM, /opt/homebrew/opt/llvm by default).
use strict;
use warnings;

my ($in, $id, $out) = @ARGV;
die "usage: with-build-id.pl <profile> <build ID> <output>\n" unless defined $out && $id =~ /\A(?:[0-9a-f]{2})+\z/;
my $llvm = $ENV{QNX_MAC_LLVM} || '/opt/homebrew/opt/llvm';
open(my $inc, '<', "$llvm/include/llvm/ProfileData/InstrProfData.inc") or die "with-build-id.pl: no InstrProfData.inc in $llvm: $!\n";
my ($fields, $version, $in_header) = (0, undef, 0);
while (<$inc>) {
    $in_header = 1 if m{/\* INSTR_PROF_RAW_HEADER  start \*/};
    $in_header = 0 if m{/\* INSTR_PROF_RAW_HEADER  end \*/};
    $fields++ if $in_header && /\AINSTR_PROF_RAW_HEADER\(/;
    $version = $1 if /\A#define INSTR_PROF_RAW_VERSION (\d+)\s*\z/;
}
close $inc;
die "with-build-id.pl: can't read the raw header's fields from InstrProfData.inc\n" unless $fields && defined $version;
open(my $f, '<:raw', $in) or die "with-build-id.pl: can't read $in: $!\n";
my $data = do { local $/; <$f> };
close $f;
my $header = 8 * $fields;
my ($got, undef, $ids_size) = unpack('Va4Q<', substr($data, 8, 16));
die "with-build-id.pl: $in is raw profile format version $got, not $version\n" unless $got == $version;
die "with-build-id.pl: $in already has build IDs\n" if $ids_size;
my $bytes = pack('H*', $id);
my $section = pack('Q<', length $bytes) . $bytes . ("\0" x ((8 - length($bytes) % 8) % 8));
substr($data, 16, 8) = pack('Q<', length $section);
substr($data, $header, 0) = $section;
open(my $o, '>:raw', $out) or die "with-build-id.pl: can't write $out: $!\n";
print $o $data;
close $o or die "with-build-id.pl: can't write $out: $!\n";
