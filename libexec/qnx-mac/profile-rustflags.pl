#!/usr/bin/perl
# Reads a Cargo manifest and prints which of the profiles dev and release set rustflags of their own
# (a list that isn't empty), one per line, for qnx-mac cargo: a configuration's profile rustflags, such
# as the remapping of std's sources that qnx-mac cargo gives cargo, replace a manifest profile's, so
# qnx-mac cargo leaves its own out of a profile whose rustflags the workspace's root manifest sets. Only
# [profile.dev] and [profile.release] themselves count: their package and build-override tables, and a
# custom profile's own rustflags, are applied after a configuration's, and stay. With <remap>, a
# profile whose rustflags already hold --remap-path-prefix=<remap> (or the option and <remap> as two
# flags) is printed as "<name> remapped".
#
# The manifest is read as TOML, with a parser of its own (macOS has no TOML module for Perl or Python
# 3.9, and cargo config get refuses floats and dates, which a manifest's [package.metadata] may
# hold): comments, every kind of string, quoted and dotted keys, inline tables and arrays of tables,
# so that no comment, string or inline table can pass for a table or a key, or hide one. Exits 0, or 1
# with the reason on standard error when the file can't be read or isn't TOML as far as it can tell
# (cargo then says what is wrong). Usage: profile-rustflags.pl <Cargo.toml> [<remap>]
use strict;
use warnings;

my ($file, $remap) = @ARGV;
defined $file or die "usage: profile-rustflags.pl <Cargo.toml> [<remap>]\n";
open(my $fh, '<:raw', $file) or do { print STDERR "$file: $!\n"; exit 1 };
my $s = do { local $/; <$fh> };
close $fh;
$s = '' unless defined $s;
$s =~ s/\A\xEF\xBB\xBF//;

sub fail {
  my $line = 1 + (() = substr($s, 0, pos($s) // 0) =~ /\n/g);
  print STDERR "$file: line $line: $_[0]\n";
  exit 1;
}

# Whether the whole file has been read. (No zero-length match with /gc here or below: after one, Perl
# refuses the next zero-length match at the same place.)
sub at_end { (pos($s) // 0) >= length $s }

# Spaces and tabs; and newlines and comments too, where TOML allows them (between statements, in arrays).
sub ws { $s =~ /\G[ \t]+/gc }
sub ws_lines { 1 while $s =~ /\G(?:[ \t\r\n]+|#[^\n]*)/gc }
sub end_of_line {
  ws();
  $s =~ /\G#[^\n]*/gc;
  $s =~ /\G\r?\n/gc or at_end() or fail('expected the end of the line');
}

my %escape = (b => "\b", t => "\t", n => "\n", f => "\f", r => "\r", e => "\e", '"' => '"', '\\' => '\\');
sub unescape {
  my ($t) = @_;
  $t =~ s/\\(?:([btnfre"\\])|x([0-9A-Fa-f]{2})|u([0-9A-Fa-f]{4})|U([0-9A-Fa-f]{8}))/
    defined $1 ? $escape{$1} : chr(hex($2 \/\/ $3 \/\/ $4))/ge;
  return $t;
}

# A string, whatever its kind, after its opening quote has been seen (not consumed).
sub string {
  if ($s =~ /\G"""((?:[^"\\]|\\.|"{1,2}(?!"))*)("{3,5})/sgc) { return $1 . ('"' x (length($2) - 3)) }
  if ($s =~ /\G'''((?:[^']|'{1,2}(?!'))*)('{3,5})/sgc) { return $1 . ("'" x (length($2) - 3)) }
  if ($s =~ /\G"((?:[^"\\\n]|\\.)*)"/gc) { return unescape($1) }
  if ($s =~ /\G'([^'\n]*)'/gc) { return $1 }
  fail('a string without its end');
}

# A key: bare or quoted parts, joined by dots.
sub key {
  my @parts;
  do {
    ws();
    if ($s =~ /\G(?=["'])/) {
      $s =~ /\G(?:"""|''')/gc and fail('a key can\'t be a multi-line string');
      push @parts, string();
    } elsif ($s =~ /\G([A-Za-z0-9_-]+)/gc) {
      push @parts, $1;
    } else {
      fail('expected a key');
    }
    ws();
  } while ($s =~ /\G\./gc);
  return @parts;
}

# The table a key's parts lead to from <table>, made as needed; the last of an array of tables.
sub table_at {
  my ($t, @parts) = @_;
  for my $k (@parts) {
    $t->{$k} //= {};
    my $v = $t->{$k};
    $v = $v->[-1] if ref $v eq 'ARRAY' && @$v && ref $v->[-1] eq 'HASH';
    ref $v eq 'HASH' or fail("$k isn't a table");
    $t = $v;
  }
  return $t;
}

sub assign {
  my ($t, $value, @parts) = @_;
  my $last = pop @parts;
  table_at($t, @parts)->{$last} = $value;
}

sub value {
  if ($s =~ /\G(?=["'])/) { return string() }
  if ($s =~ /\G\[/gc) {
    my @a;
    while (1) {
      ws_lines();
      last if $s =~ /\G\]/gc;
      push @a, value();
      ws_lines();
      next if $s =~ /\G,/gc;
      $s =~ /\G\]/gc or fail('expected , or ] in an array');
      last;
    }
    return \@a;
  }
  if ($s =~ /\G\{/gc) {
    my %t;
    ws();
    return \%t if $s =~ /\G\}/gc;
    while (1) {
      my @parts = key();
      $s =~ /\G=/gc or fail('expected = in an inline table');
      ws();
      assign(\%t, value(), @parts);
      ws();
      next if $s =~ /\G,/gc;
      $s =~ /\G\}/gc or fail('expected , or } in an inline table');
      last;
    }
    return \%t;
  }
  # A number, a boolean or a date and time, whose space between date and time is part of it.
  return $1 if $s =~ /\G(\d{4}-\d\d-\d\d[ T]\d\d:\d\d[^\s,\]\}#]*|[^\s,\]\}#]+)/gc;
  fail('expected a value');
}

my %root;
my $current = \%root;
while (1) {
  ws_lines();
  last if at_end();
  if ($s =~ /\G\[\[/gc) {
    my @parts = key();
    $s =~ /\G\]\]/gc or fail('expected ]] after an array of tables\' name');
    my $last = pop @parts;
    my $t = table_at(\%root, @parts);
    $t->{$last} //= [];
    ref $t->{$last} eq 'ARRAY' or fail("$last isn't an array of tables");
    push @{$t->{$last}}, {};
    $current = $t->{$last}[-1];
  } elsif ($s =~ /\G\[/gc) {
    my @parts = key();
    $s =~ /\G\]/gc or fail('expected ] after a table\'s name');
    $current = table_at(\%root, @parts);
  } else {
    my @parts = key();
    $s =~ /\G=/gc or fail('expected =');
    ws();
    assign($current, value(), @parts);
  }
  end_of_line();
}

my $profiles = ref $root{profile} eq 'HASH' ? $root{profile} : {};
for my $name (qw(dev release)) {
  my $p = $profiles->{$name};
  next unless ref $p eq 'HASH' && exists $p->{rustflags};
  my $flags = $p->{rustflags};
  next if ref $flags eq 'ARRAY' && !@$flags;
  my $remapped = '';
  if (defined $remap && ref $flags eq 'ARRAY') {
    for my $i (0 .. $#$flags) {
      next if ref $flags->[$i];
      $remapped = ' remapped' if $flags->[$i] eq "--remap-path-prefix=$remap" ||
        ($flags->[$i] eq '--remap-path-prefix' && defined $flags->[$i + 1] && !ref $flags->[$i + 1] && $flags->[$i + 1] eq $remap);
    }
  }
  print "$name$remapped\n";
}
