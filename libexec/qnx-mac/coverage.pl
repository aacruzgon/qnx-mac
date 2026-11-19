#!/usr/bin/perl
# qnx-mac coverage report and clean: reports on a coverage directory that qnx-mac run --coverage
# filled (its profiles, merged into coverage.profdata, and the copies of the binaries they need in
# binaries/) with Homebrew's llvm-cov, or removes its profiles. Coverage.pm does the work.
#
# Usage: coverage.pl report [<dir>] [--format text|functions|lcov|html|json] [--output <path>]
#                           [--uncovered] [--object <file>]... [--ignore <regex>]... [--all-files]
#        coverage.pl clean [<dir>] [--json]
# The directory is ./qnx-coverage, or QNX_MAC_COVERAGE, by default. Exits 0, 1 when it couldn't do
# what was asked (no profile in the directory, a binary missing, a directory qnx-mac didn't write),
# or 2 for a usage error.
use strict;
use warnings;
use File::Basename ();
use lib File::Basename::dirname(__FILE__);
use Cwd ();
use File::Path ();
use File::Spec ();
use JSON::PP ();
use Coverage ();

my $llvm = $ENV{QNX_MAC_LLVM} || '/opt/homebrew/opt/llvm';
my $command = shift @ARGV // '';
my $json_out = 0;

sub usage_error {
    my ($message) = @_;
    if ($json_out) {
        print JSON::PP->new->canonical->encode({ ok => JSON::PP::false(), error => $message }), "\n";
    } else {
        print STDERR "qnx-mac: $message\n";
    }
    exit 2;
}

# Exits 1 with <message>, and what to warn of (a list), if anything.
sub fail {
    my ($message, $warnings) = @_;
    my @warnings = @{ $warnings // [] };
    if ($json_out) {
        print JSON::PP->new->canonical->encode({ ok => JSON::PP::false(), error => $message,
            (@warnings ? (warning => join('; ', @warnings)) : ()) }), "\n";
    } else {
        warn_of(@warnings);
        print STDERR "qnx-mac: $message\n";
    }
    exit 1;
}

sub warn_of { print STDERR "qnx-mac: coverage: warning: $_\n" for @_ }

# The directory: as given, or QNX_MAC_COVERAGE, or ./qnx-coverage; absolute.
sub directory {
    my ($given) = @_;
    my $dir = $given // (($ENV{QNX_MAC_COVERAGE} // '') ne '' ? $ENV{QNX_MAC_COVERAGE} : 'qnx-coverage');
    # Absolute, as given: not through links (macOS's /var is /private/var), as run --coverage names it.
    my $abs = File::Spec->rel2abs($dir);
    $abs =~ s{(?<=.)/+\z}{};
    fail("no coverage directory at $dir: qnx-mac run --coverage" . (defined $given ? "=$given" : '') . ' makes it') unless -d $abs;
    return $abs;
}

if ($command eq 'clean') {
    my $dir;
    for my $arg (@ARGV) {
        if ($arg eq '--json') { $json_out = 1 }
        elsif ($arg =~ /\A-/) { usage_error("unknown coverage clean option: $arg") }
        elsif (defined $dir) { usage_error('coverage clean takes one directory') }
        else { $dir = $arg }
    }
    $dir = directory($dir);
    # Only a directory that qnx-mac run wrote: its marker says so.
    fail("$dir isn't a coverage directory that qnx-mac run wrote (it has no $Coverage::marker): nothing was removed")
        unless -f "$dir/$Coverage::marker";
    my @gone = Coverage::profiles_in($dir);
    for my $path (@gone) { unlink $path or fail("can't remove $path: $!") }
    unlink "$dir/coverage.profdata", "$dir/$Coverage::profiles_cache";
    # The copies of builds that are no program's latest: no profile needs them now.
    my ($current) = Coverage::builds_of($dir);
    for my $b (@{ Coverage::read_builds($dir) }) {
        next if $current->{ $b->{id} };
        unlink "$dir/binaries/$b->{id}/$b->{name}";
        rmdir "$dir/binaries/$b->{id}";
    }
    File::Path::remove_tree("$dir/html") if -d "$dir/html" && -f "$dir/html/index.html";
    if ($json_out) {
        print JSON::PP->new->canonical->encode({ ok => JSON::PP::true(), dir => $dir, removed => scalar @gone }), "\n";
    } else {
        printf "qnx-mac: removed %d profile%s from %s; its binaries stay\n", scalar @gone, @gone == 1 ? '' : 's', $dir;
    }
    exit 0;
}

usage_error('usage: qnx-mac coverage report|clean|runtime [options]; qnx-mac coverage --help') unless $command eq 'report';

my ($dir, $format, $output, $uncovered, $all_files, @objects, @ignore);
$format = 'text';
while (@ARGV) {
    my $arg = shift @ARGV;
    if ($arg eq '--format' || $arg eq '--output' || $arg eq '--object' || $arg eq '--ignore') {
        usage_error("$arg needs a value") unless @ARGV;
        my $value = shift @ARGV;
        if ($arg eq '--format') { $format = $value }
        elsif ($arg eq '--output') { $output = $value }
        elsif ($arg eq '--object') { push @objects, $value }
        else { push @ignore, $value }
    }
    elsif ($arg =~ /\A--(format|output|object|ignore)=(.*)\z/s) {
        if ($1 eq 'format') { $format = $2 } elsif ($1 eq 'output') { $output = $2 }
        elsif ($1 eq 'object') { push @objects, $2 } else { push @ignore, $2 }
    }
    elsif ($arg eq '--uncovered') { $uncovered = 1 }
    elsif ($arg eq '--all-files') { $all_files = 1 }
    elsif ($arg eq '--json') { $format = 'json' }
    elsif ($arg =~ /\A-/) { usage_error("unknown coverage report option: $arg") }
    elsif (defined $dir) { usage_error('coverage report takes one directory') }
    else { $dir = $arg }
}
$json_out = 1 if $format eq 'json';
usage_error("--format takes text, functions, lcov, html or json, not $format") unless $format =~ /\A(?:text|functions|lcov|html|json)\z/;
usage_error("--uncovered goes with --format text (the default) or json, not $format") if $uncovered && $format !~ /\A(?:text|json)\z/;
for my $re (@ignore) {
    usage_error("--ignore $re isn't a regular expression: $@") unless eval { qr/$re/; 1 };
}
$dir = directory($dir);
for my $object (@objects) {
    fail("--object $object: no such file") unless -f $object;
}
my @binaries = (Coverage::binaries_in($dir), map { File::Spec->rel2abs($_) } @objects);
fail("there are no profiles in $dir: run a program built with -fprofile-instr-generate -fcoverage-mapping with qnx-mac run --coverage")
    unless Coverage::profiles_in($dir);
fail(Coverage::missing_why($dir, $llvm) // "$dir has no binaries with a coverage mapping (qnx-mac run --coverage copies them into $dir/binaries); name them with --object")
    unless @binaries;
my $ignore = join('|', ($all_files ? () : Coverage::system_regex($ENV{QNX_MAC_SYSROOT} // '')), map { "($_)" } @ignore);

if ($format eq 'json' || $uncovered) {
    my ($report, $why, $warnings) = Coverage::dir_report($dir, $llvm, $ignore, map { File::Spec->rel2abs($_) } @objects);
    fail($why, $warnings) unless $report;
    warn_of(@$warnings) unless $format eq 'json';
    my $text;
    if ($format eq 'json') {
        my $files = [map { { path => $_->{path}, summary => $_->{summary}, uncovered => $_->{uncovered}, functions => $_->{functions} } } @{ $report->{files} }];
        $text = JSON::PP->new->canonical->encode({ ok => JSON::PP::true(), dir => $dir, profdata => $report->{profdata},
            binaries => $report->{binaries}, profiles => scalar(Coverage::profiles_in($dir)), summary => $report->{summary},
            files => $files, warning => $report->{warning}, error => undef }) . "\n";
    } else {
        $text = '';
        for my $f (@{ $report->{files} }) {
            $text .= "$f->{path}:" . ($_->[0] == $_->[1] ? $_->[0] : "$_->[0]-$_->[1]") . "\n" for @{ $f->{uncovered} };
        }
    }
    write_output($text);
    exit 0;
}

my ($profdata, $why, $notes) = Coverage::merge($dir, $llvm, map { File::Spec->rel2abs($_) } @objects);
my @warnings = @{ $notes->{warnings} };
fail($why, \@warnings) unless defined $profdata;
fail(Coverage::missing_text($dir, $notes->{missing}), \@warnings) if @{ $notes->{missing} };
warn_of(@warnings);
my @common = (Coverage::object_args(@binaries), "-instr-profile=$profdata", ($ignore ne '' ? "-ignore-filename-regex=$ignore" : ()));
if ($format eq 'html') {
    my $to = $output // "$dir/html";
    my ($text, $error) = Coverage::llvm_cov($llvm, 'show', '-format=html', "-output-dir=$to", '-show-branches=count',
        '-show-line-counts-or-regions', @common);
    fail("couldn't write the HTML report: $error") unless defined $text;
    print "qnx-mac: the report is in " . File::Spec->rel2abs($to) . "/index.html\n";
    exit 0;
}
my @args;
if ($format eq 'text') { @args = ('report', '-show-region-summary=true', '-show-branch-summary=true', @common) }
elsif ($format eq 'lcov') { @args = ('export', '-format=lcov', @common) }
else {
    # Per function: llvm-cov wants the sources named, which its export lists.
    my ($data, $error) = Coverage::export_json($llvm, $profdata, $ignore, \@binaries, '-summary-only');
    fail($error) unless $data;
    my @sources = sort map { $_->{filename} } @{ $data->{data}[0]{files} // [] };
    fail("the coverage in $dir has no source files to report on") unless @sources;
    @args = ('report', '-show-functions', @common, @sources);
}
my ($text, $error) = Coverage::llvm_cov($llvm, @args);
fail("llvm-cov couldn't make the report: $error") unless defined $text;
write_output($text);
exit 0;

sub write_output {
    my ($text) = @_;
    if (defined $output) {
        open(my $f, '>', $output) or fail("can't write $output: $!");
        print $f $text;
        close $f or fail("can't write $output: $!");
    } else {
        print $text;
    }
}
