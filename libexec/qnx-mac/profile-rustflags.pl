#!/usr/bin/perl
# Reads a Cargo manifest for qnx-mac cargo, which gives cargo the remapping of std's sources to
# /rustc/<commit> as [profile.dev] and [profile.release] rustflags in a configuration (--config).
#
# A configuration's rustflags for a profile replace the manifest's for that profile, so qnx-mac cargo
# leaves the remapping out of dev or release when the workspace's root manifest sets rustflags there.
# This prints those, one per line: "dev" and "release", for a profile whose rustflags are a list that
# isn't empty ("dev remapped" when they already hold --remap-path-prefix=<remap>, or the option and
# <remap> as two flags).
#
# With the profiles a command builds, it also prints, for each, the manifest's table whose rustflags
# std gets in place of the remapping, unless they hold it: "lost [profile.test]". Cargo gives std the
# rustflags of the first of these that sets them: a [profile.<p>.package."*"] table, from the profile
# built up through the profiles it inherits; else the rustflags of the profile built, or of the
# nearest it inherits (test inherits dev, bench release, a custom profile its "inherits"); dev and
# release count only when qnx-mac left the remapping out of them. A profile's other package tables and
# build-override don't reach std. A custom profile that the manifest doesn't define, with its
# "inherits", is looked up as dev and as release.
#
# The manifest is read as TOML 1.1, as cargo 1.96 and later read it, with a parser of its own (macOS
# has no TOML module for Perl or Python 3.9, and cargo config get refuses floats and dates, which a
# manifest's [package.metadata] may hold): comments, every kind of string and escape, quoted and dotted
# keys, inline tables over several lines, with comments and a trailing comma, and arrays of tables, so
# that no comment, string or inline table can pass for a table or a key, or hide one. It reads in time
# linear in the file's size. Exits 0, or 1 with the reason on standard error when the file can't be
# read or isn't TOML as far as it can tell (cargo then says what is wrong).
# Usage: profile-rustflags.pl <Cargo.toml> [<remap> [<profile>...]]
use strict;
use warnings;

my ($file, $remap, @built) = @ARGV;
defined $file or die "usage: profile-rustflags.pl <Cargo.toml> [<remap> [<profile>...]]\n";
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

# A basic string's escape, at a backslash, in UTF-8 like the rest of the file: TOML 1.1's \e, and \xHH,
# the code point U+00HH. Any other is an error, as it is to cargo.
my %escape = (b => "\b", t => "\t", n => "\n", f => "\f", r => "\r", e => "\e", '"' => '"', '\\' => '\\');
sub escape {
  return $escape{$1} if $s =~ /\G\\([btnfre"\\])/gc;
  if ($s =~ /\G\\(?:x([0-9A-Fa-f]{2})|u([0-9A-Fa-f]{4})|U([0-9A-Fa-f]{8}))/gc) {
    my $c = chr(hex($1 // $2 // $3));
    utf8::encode($c);
    return $c;
  }
  fail('an escape that TOML doesn\'t have');
}

# A string, whatever its kind, after its opening quote has been seen (not consumed). Read a piece at a
# time, with no regular expression that looks for the end beyond the string (one that did made a file
# with many strings take time quadratic in its size) or repeats a group for each character (Perl gives
# up after 32766 times).
sub string {
  my $p = pos($s) // 0;
  my $q = substr($s, $p, 1);
  my $t = '';
  if (substr($s, $p, 3) eq $q x 3) {
    pos($s) = $p + 3;
    $s =~ /\G\r?\n/gc;  # A newline right after the opening quotes isn't part of the string.
    while (1) {
      if ($q eq "'" ? $s =~ /\G([^']+)/gc : $s =~ /\G([^"\\]+)/gc) { $t .= $1 }
      elsif ($q eq '"' && $s =~ /\G\\[ \t]*\r?\n[ \t\r\n]*/gc) { }  # A line-ending backslash.
      elsif ($q eq '"' && substr($s, pos($s), 1) eq '\\') { $t .= escape() }
      elsif ($s =~ /\G\Q$q\E{3,5}/gc) { return $t . ($q x ($+[0] - $-[0] - 3)) }
      elsif ($s =~ /\G(\Q$q\E{1,2})/gc) { $t .= $1 }
      else { fail('a string without its end') }
    }
  }
  pos($s) = $p + 1;
  if ($q eq "'") {
    $s =~ /\G([^'\n]*)'/gc or fail('a string without its end');
    return $1;
  }
  while (1) {
    if ($s =~ /\G([^"\\\n]+)/gc) { $t .= $1 }
    elsif (substr($s, pos($s), 1) eq '\\') { $t .= escape() }
    elsif ($s =~ /\G"/gc) { return $t }
    else { fail('a string without its end') }
  }
}

# A key: bare or quoted parts, joined by dots.
sub key {
  my @parts;
  do {
    ws();
    if ($s =~ /\G(?=["'])/) {
      substr($s, pos($s), 3) =~ /^(?:"""|''')/ and fail('a key can\'t be a multi-line string');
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
  # TOML 1.1, which cargo 1.96 and later read, lets an inline table take several lines, with comments,
  # and end in a comma; cargo also takes newlines and comments around its = (not in a key).
  if ($s =~ /\G\{/gc) {
    my %t;
    while (1) {
      ws_lines();
      last if $s =~ /\G\}/gc;
      my @parts = key();
      ws_lines();
      $s =~ /\G=/gc or fail('expected = in an inline table');
      ws_lines();
      assign(\%t, value(), @parts);
      ws_lines();
      last if $s =~ /\G\}/gc;
      $s =~ /\G,/gc or fail('expected , or } in an inline table');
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
sub profile { my $p = $profiles->{$_[0]}; ref $p eq 'HASH' ? $p : {} }

# Whether rustflags hold the remapping, as one flag or two.
sub remapped {
  my ($flags) = @_;
  return 0 unless defined $remap && ref $flags eq 'ARRAY';
  for my $i (0 .. $#$flags) {
    next if ref $flags->[$i];
    return 1 if $flags->[$i] eq "--remap-path-prefix=$remap" ||
      ($flags->[$i] eq '--remap-path-prefix' && defined $flags->[$i + 1] && !ref $flags->[$i + 1] && $flags->[$i + 1] eq $remap);
  }
  return 0;
}

# dev's and release's own rustflags, which make qnx-mac cargo leave its remapping out of them.
my %own;
for my $name (qw(dev release)) {
  my $flags = profile($name)->{rustflags};
  next unless defined $flags && !(ref $flags eq 'ARRAY' && !@$flags);
  $own{$name} = 1;
  print $name, (remapped($flags) ? ' remapped' : ''), "\n";
}

# A profile and those it inherits, ending in dev or release; none for a custom profile that the
# manifest doesn't define with its "inherits" (cargo's configuration may), or for a loop.
sub chain {
  my ($name) = @_;
  my (@chain, %seen);
  while (defined $name && !ref $name && !$seen{$name}++) {
    push @chain, $name;
    return @chain if $name eq 'dev' || $name eq 'release';
    $name = $name eq 'test' ? 'dev' : $name eq 'bench' ? 'release' : profile($name)->{inherits};
  }
  return ();
}

# The table whose rustflags std gets in place of the remapping, along a chain; undef when std gets
# the remapping.
sub lost {
  my @chain = @_;
  for my $name (@chain) {
    my $package = profile($name)->{package};
    my $star = ref $package eq 'HASH' && ref $package->{'*'} eq 'HASH' ? $package->{'*'} : {};
    next unless exists $star->{rustflags};
    return remapped($star->{rustflags}) ? undef : "[profile.$name.package.\"*\"]";
  }
  for my $name (@chain) {
    my $flags = profile($name)->{rustflags};
    if ($name eq 'dev' || $name eq 'release') {
      return $own{$name} && !remapped($flags) ? "[profile.$name]" : undef;
    }
    next unless exists profile($name)->{rustflags};
    return remapped($flags) ? undef : "[profile.$name]";
  }
  return undef;
}

my %said;
for my $built (@built) {
  my @chain = chain($built);
  for my $chain (@chain ? (\@chain) : ([chain('dev')], [chain('release')])) {
    my $lost = lost(@$chain);
    print "lost $lost\n" if defined $lost && !$said{$lost}++;
  }
}
