#!/usr/bin/perl
# Prints the one JSON result of `qnx-mac cargo --json`, from what cargo printed and what its runner
# recorded:
#   - cargo's standard output: its JSON messages (--message-format=json-render-diagnostics), with any
#     other line (rustdoc's doctest report) kept as text;
#   - cargo's standard error: its progress and the rendered diagnostics;
#   - the runner's results directory: one `qnx-mac run --json` result per program cargo ran on QNX;
#   - with --coverage (QNX_MAC_CARGO_COVERAGE, the coverage directory), the directory's profiles,
#     summarised with Homebrew's llvm-cov (QNX_MAC_LLVM) by Coverage.pm.
#
# Usage: cargo-summary.pl <status> <seconds> <command> <toolchain> <rustc release> <bootstrap 0|1>
#        <stdout file> <stderr file> <results dir or ""> <llvm-readelf>
use strict;
use warnings;
use Encode qw(decode encode);
use JSON::PP;
use File::Basename ();
use lib File::Basename::dirname(__FILE__);

my ($status, $seconds, $command, $toolchain, $release, $bootstrap, $stdout_file, $stderr_file, $results, $readelf) = @ARGV;
my $json = JSON::PP->new->utf8->allow_nonref->canonical;
my $decoder = JSON::PP->new->utf8;

sub slurp {
  my ($file) = @_;
  open(my $f, '<:raw', $file) or return '';
  local $/;
  my $text = <$f>;
  return defined $text ? $text : '';
}

# Text for a JSON string: invalid UTF-8 becomes U+FFFD.
sub text {
  my ($bytes) = @_;
  return decode('UTF-8', $bytes, Encode::FB_DEFAULT);
}

# What llvm-readelf says about an ELF file, as qnx-mac build reports it.
sub describe {
  my ($path) = @_;
  my %about = (path => $path);
  my $file = encode('UTF-8', $path);
  open(my $r, '-|', $readelf, '-h', '-l', '-d', $file) or return \%about;
  my @needed;
  while (my $line = <$r>) {
    $about{machine} = $1 if $line =~ /^\s*Machine:\s*(.*?)\s*$/;
    $about{interpreter} = $1 if $line =~ /Requesting program interpreter: (.*)\]/;
    push @needed, $1 if $line =~ /\(NEEDED\).*\[(.*)\]/;
  }
  close $r;
  $about{needed} = \@needed if exists $about{machine};
  $about{bytes} = -s $file;
  return \%about;
}

# cargo's messages: the artifacts it built for QNX (programs, test binaries, examples, shared
# libraries), in the order it built them. Build scripts and proc macros run on the Mac: left out.
my (@artifacts, @other_lines, %seen);
for my $line (split /\n/, slurp($stdout_file)) {
  my $message = $line =~ /^\{/ ? eval { $decoder->decode($line) } : undef;
  if (!$message) {
    push @other_lines, $line;
    next;
  }
  next unless ($message->{reason} // '') eq 'compiler-artifact';
  my $target = $message->{target} || {};
  my @kinds = @{$target->{kind} || []};
  next if grep { $_ eq 'custom-build' || $_ eq 'proc-macro' } @kinds;
  my @paths = grep { defined } $message->{executable};
  push @paths, grep { /\.so$/ } @{$message->{filenames} || []} unless @paths;
  for my $path (@paths) {
    next if $seen{$path}++;
    my $about = describe($path);
    $about->{name} = $target->{name};
    $about->{kind} = ($message->{profile} || {})->{test} ? 'test' : ($kinds[0] // 'bin');
    push @artifacts, $about;
  }
}

# A test harness's summary line: "test result: ok. 3 passed; 1 failed; 0 ignored; 0 measured; ...".
sub counts {
  my ($output) = @_;
  # In a one-shot run the program's output is QNX's console, a terminal, so the harness colours it:
  # "ok\e[m\x0f." Its escape sequences and shift characters are left out to read it.
  $output =~ s/\e\[[0-9;?]*[A-Za-z]//g;
  $output =~ tr/\x0e\x0f//d;
  my @found = $output =~ /^test result: (\w+)\. (\d+) passed; (\d+) failed; (\d+) ignored; (\d+) measured/mg;
  return undef unless @found;
  return {passed => 0 + $found[1], failed => 0 + $found[2], ignored => 0 + $found[3], measured => 0 + $found[4]};
}

my (@runs, @tests);
if ($results ne '' && -f "$results/index") {
  for my $file (split /\n/, slurp("$results/index")) {
    my $argv = eval { $decoder->decode(slurp("$file.argv")) } || [];
    my $result = eval { $decoder->decode(slurp($file)) };
    # A run that gave no result: qnx-mac run was killed before it could print one.
    $result ||= {ok => JSON::PP::false, exit_code => 126, error => 'qnx-mac run stopped before it gave a result',
      output => '', stdout => '', stderr => ''};
    my %run = (program => $argv->[0], args => [@$argv[1 .. $#$argv]], %$result);
    push @runs, \%run;
    if (my $counts = counts($result->{stdout} // '')) {
      push @tests, {path => $argv->[0], exit_code => $result->{exit_code}, %$counts};
    } elsif (($command eq 'test' || $command eq 'bench') && ($argv->[0] // '') !~ m{/rustdoctest[^/]*/[^/]+$}) {
      # A test binary that crashed or timed out before its summary. A doctest's program prints none:
      # rustdoc reports on doctests itself (below).
      push @tests, {path => $argv->[0], exit_code => $result->{exit_code}, passed => undef, failed => undef,
        ignored => undef, measured => undef, error => $result->{error}};
    }
  }
}

my $stderr = slurp($stderr_file);
# Doctests: rustdoc runs each through the runner (above), and prints its own report on cargo's
# standard output, one summary per crate, after cargo's "Doc-tests <crate>" on standard error.
my $other = join("\n", @other_lines);
my @doc_crates = $stderr =~ /^\s*Doc-tests (\S+)/mg;
my @doc_reports = split /^(?=running \d+ tests?$)/m, $other;
for my $report (@doc_reports) {
  my $counts = counts($report) or next;
  push @tests, {doctests => text(shift(@doc_crates) // ''), exit_code => $counts->{failed} ? 101 : 0, %$counts};
}

my %summary = (
  ok => $status == 0 ? JSON::PP::true : JSON::PP::false,
  exit_code => 0 + $status,
  seconds => 0 + $seconds,
  command => $command,
  toolchain => $toolchain,
  rustc => $release,
  bootstrap => $bootstrap ? JSON::PP::true : JSON::PP::false,
  artifacts => \@artifacts,
  diagnostics => text($stderr),
);
$summary{output} = text($other) if $other =~ /\S/;
$summary{runs} = \@runs if $command eq 'run' || $command eq 'test' || $command eq 'bench';
$summary{tests} = \@tests if $command eq 'test' || $command eq 'bench';

# qnx-mac run --memcheck's findings across the runs (each run's own are in its memcheck): null when
# no run was checked.
my @checked = grep { ref $_->{memcheck} eq 'HASH' } @runs;
if (@checked) {
  my %total = (runs => scalar @checked, error_count => 0, leak_count => 0, leaked_bytes => 0, programs_with_findings => []);
  for my $run (@checked) {
    my $m = $run->{memcheck};
    $total{$_} += $m->{$_} // 0 for qw(error_count leak_count leaked_bytes);
    push @{$total{programs_with_findings}}, $run->{program} if $m->{error_count} || $m->{leak_count};
  }
  $summary{memcheck} = \%total;
} elsif ($command eq 'run' || $command eq 'test' || $command eq 'bench') {
  $summary{memcheck} = undef;
}

# qnx-mac cargo --coverage: what the runs brought back (each run's own coverage), and the summary of
# the directory's profiles of each program's latest build: null without --coverage.
my $coverage_dir = $ENV{QNX_MAC_CARGO_COVERAGE} // '';
if ($coverage_dir ne '' && ($command eq 'run' || $command eq 'test' || $command eq 'bench')) {
  require Coverage;
  my @covered = grep { ref $_->{coverage} eq 'HASH' } @runs;
  my %c = (dir => $coverage_dir, runs => scalar @covered, profiles => [map { @{ $_->{coverage}{profiles} // [] } } @covered],
    programs_without_profile => [map { $_->{program} } grep { !@{ $_->{coverage}{profiles} // [] } } @covered],
    complete => (@covered && !grep { !$_->{coverage}{complete} } @covered) ? JSON::PP::true : JSON::PP::false,
    profdata => undef, summary => undef, error => undef, warning => undef);
  # The warning: each run's, with its program's name (the runner leaves the directory's summary out
  # of them, since each run saw the directory as it was then), then the directory's summary's, once.
  my (@warnings, %said);
  for my $run (@covered) {
    my $w = $run->{coverage}{warning};
    next unless defined $w && $w ne '';
    my $named = (defined $run->{program} ? File::Basename::basename($run->{program}) . ': ' : '') . $w;
    push @warnings, $named unless $said{$named}++;
  }
  if (Coverage::profiles_in($coverage_dir)) {
    my ($s, $why, $profdata, $warning) = Coverage::dir_summary($coverage_dir, $ENV{QNX_MAC_LLVM} || '/opt/homebrew/opt/llvm',
      Coverage::system_regex($ENV{QNX_MAC_SYSROOT} // ''));
    @c{qw(summary profdata error)} = ($s, $profdata, $why);
    push @warnings, $warning if defined $warning && !$said{$warning}++;
  } else {
    my ($first) = map { $_->{coverage}{error} // () } @covered;
    $c{error} = !@runs ? 'cargo ran no program on QNX'
      : 'no run brought a profile back: ' . ($first // "see each run's coverage");
  }
  $c{warning} = @warnings ? join('; ', @warnings) : undef;
  $summary{coverage} = \%c;
} elsif ($command eq 'run' || $command eq 'test' || $command eq 'bench') {
  $summary{coverage} = undef;
}

# The fields in a fixed order, the most useful first.
my @order = qw(ok exit_code seconds command toolchain rustc bootstrap artifacts tests runs memcheck coverage output diagnostics);
print '{', join(',', map { $json->encode($_) . ':' . $json->encode($summary{$_}) }
  grep { exists $summary{$_} } @order), "}\n";
