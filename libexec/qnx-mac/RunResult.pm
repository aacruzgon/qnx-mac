# What the two `qnx-mac run` back ends share: watch-console.pl (a one-shot boot, read from the
# console) and vm-run.pl (a running VM, over SSH).
package RunResult;
use strict;
use warnings;
use Exporter 'import';
use IO::Handle ();
our @EXPORT_OK = qw(json_string json_escape print_json_file signal_name);

# A well-formed UTF-8 sequence (RFC 3629: no overlong forms, no surrogates, nothing above U+10FFFF).
my $utf8 = qr/[\x00-\x7f]|[\xc2-\xdf][\x80-\xbf]|\xe0[\xa0-\xbf][\x80-\xbf]|[\xe1-\xec\xee\xef][\x80-\xbf]{2}
    |\xed[\x80-\x9f][\x80-\xbf]|\xf0[\x90-\xbf][\x80-\xbf]{2}|[\xf1-\xf3][\x80-\xbf]{3}|\xf4[\x80-\x8f][\x80-\xbf]{2}/x;

# Bytes to the inside of a JSON string. Program output is bytes and JSON must be UTF-8, so each byte
# that isn't part of a well-formed UTF-8 sequence becomes U+FFFD, and control characters are
# escaped. It works on bytes alone, so that a string escaped in pieces (print_json_file) gives the
# same result as escaped whole.
sub json_escape {
    my ($s) = @_;
    # Runs of ASCII are taken whole, other characters one at a time (a quantified alternation would
    # hit perl's recursion limit on long runs).
    $s =~ s/\G(?:([\x00-\x7f]+|$utf8)|.)/defined $1 ? $1 : "\xef\xbf\xbd"/gse if $s =~ /[\x80-\xff]/;
    $s =~ s/(["\\])/\\$1/g;
    $s =~ s/\n/\\n/g;
    $s =~ s/\t/\\t/g;
    $s =~ s/([\x00-\x1f])/sprintf('\\u%04x', ord $1)/ge;
    return $s;
}

sub json_string { return '"' . json_escape($_[0]) . '"' }

# How many bytes at the end of <bytes> start a UTF-8 sequence that the next bytes may complete.
sub incomplete_tail {
    my ($bytes) = @_;
    my $length = length $bytes;
    for my $back (1 .. ($length < 3 ? $length : 3)) {
        my $byte = ord substr($bytes, $length - $back, 1);
        next if ($byte & 0xc0) == 0x80;    # a continuation byte: look further back
        my $needs = ($byte & 0xe0) == 0xc0 ? 2 : ($byte & 0xf0) == 0xe0 ? 3 : ($byte & 0xf8) == 0xf0 ? 4 : 1;
        return $needs > $back ? $back : 0;
    }
    return 0;
}

our $piece = 1 << 20;    # bytes read at a time

# The smallest --max-output: room for the marker line and some output on each side of it.
our $min_max_output = 256;

# The line that stands where output was left out.
sub omitted_marker { return "[\xe2\x80\xa6 $_[0] bytes left out by qnx-mac run --max-output \xe2\x80\xa6]\n" }

# Copies <count> bytes of <in> (read from <path>) from <offset> to <out>, escaped as json_escape would, a piece at a
# time, so that output of any size takes little memory.
sub print_escaped {
    my ($out, $in, $path, $offset, $left) = @_;    # $left: the count
    seek($in, $offset, 0) or die "qnx-mac: can't read $path: $!\n";
    my $carry = '';
    while ($left > 0) {
        my $n = read($in, my $chunk, $left < $piece ? $left : $piece);
        die "qnx-mac: can't read $path: $!\n" unless $n;
        $left -= $n;
        $chunk = $carry . $chunk;
        # A UTF-8 sequence cut by the end of the piece is escaped with the next one.
        my $keep = $left > 0 ? incomplete_tail($chunk) : 0;
        $carry = $keep ? substr($chunk, -$keep, $keep, '') : '';
        print $out json_escape($chunk);
    }
}

# <count> bytes of <in> from <offset>.
sub read_at {
    my ($in, $path, $offset, $count) = @_;
    seek($in, $offset, 0) or die "qnx-mac: can't read $path: $!\n";
    my $bytes = '';
    while (length $bytes < $count) {
        my $n = read($in, $bytes, $count - length $bytes, length $bytes);
        die "qnx-mac: can't read $path: $!\n" unless $n;
    }
    return $bytes;
}

my $line_search = 4096;    # how far from a cut a line end is looked for

# Where a head of at most <budget> bytes ends: after a line end in its last 4 KiB and second half, if
# there is one, else not inside a UTF-8 sequence.
sub head_end {
    my ($in, $path, $budget) = @_;
    my $window = $budget / 2 < $line_search ? int($budget / 2) : $line_search;
    my $from = $budget - $window;
    my $bytes = read_at($in, $path, $from, $window + 1);    # with the byte after the head
    my $newline = rindex($bytes, "\n", $window - 1);
    return $from + $newline + 1 if $newline >= 0;
    my $end = $window;
    $end-- while $end > 0 && $window - $end < 3 && (ord(substr($bytes, $end, 1)) & 0xc0) == 0x80;
    return $from + $end;
}

# Where a tail of at most <budget> bytes of the first <length> starts: after a line end in its first
# 4 KiB and first half, if there is one, else not inside a UTF-8 sequence.
sub tail_start {
    my ($in, $path, $length, $budget) = @_;
    my $window = $budget / 2 < $line_search ? int($budget / 2) : $line_search;
    my $start = $length - $budget;
    my $bytes = read_at($in, $path, $start, $window);
    my $newline = index($bytes, "\n");
    return $start + $newline + 1 if $newline >= 0;
    my $at = 0;
    $at++ while $at < 3 && $at < $window && (ord(substr($bytes, $at, 1)) & 0xc0) == 0x80;
    return $start + $at;
}

# Prints the contents of a file as a JSON string, as json_string would, without the file's last
# newline, if it ends in one. With <max>, a file longer than that keeps its first quarter and its
# last three quarters, cut at line ends within 4 KiB where there are any, with omitted_marker's line
# where the gap is, in at most <max> bytes (at least $min_max_output). Returns the bytes left out.
# Usage: print_json_file(<output handle>, <path>[, <max>])
sub print_json_file {
    my ($out, $path, $max) = @_;
    open(my $in, '<:raw', $path) or die "qnx-mac: can't read $path: $!\n";
    my $length = -s $in;
    if ($length) {
        seek($in, $length - 1, 0);
        read($in, my $last, 1);
        $length-- if $last eq "\n";
    }
    print $out '"';
    my $omitted = 0;
    if (defined $max && $length > $max) {
        # Room for the marker with the largest count it can show, and a line end before it.
        my $budget = $max - length(omitted_marker($length)) - 1;
        my $head_end = head_end($in, $path, int($budget / 4));
        my $tail_start = tail_start($in, $path, $length, $budget - int($budget / 4));
        $tail_start = $head_end if $tail_start < $head_end;
        $omitted = $tail_start - $head_end;
        print_escaped($out, $in, $path, 0, $head_end);
        print $out '\\n' if $head_end > 0 && read_at($in, $path, $head_end - 1, 1) ne "\n";
        print $out json_escape(omitted_marker($omitted));
        print_escaped($out, $in, $path, $tail_start, $length - $tail_start);
    } else {
        print_escaped($out, $in, $path, 0, $length);
    }
    print $out '"';
    close $in;
    return $omitted;
}

# QNX's shell reports a program killed by signal N as status 128 + N. A program can also exit with
# such a status itself, so the name is only probable. The numbers are QNX's, from <signal.h>.
my @signal_names = (undef, qw(SIGHUP SIGINT SIGQUIT SIGILL SIGTRAP SIGABRT SIGEMT SIGFPE SIGKILL
    SIGBUS SIGSEGV SIGSYS SIGPIPE SIGALRM SIGTERM SIGUSR1 SIGUSR2 SIGCHLD SIGPWR SIGWINCH SIGURG
    SIGPOLL SIGSTOP SIGTSTP SIGCONT SIGTTIN SIGTTOU SIGVTALRM SIGPROF SIGXCPU SIGXFSZ SIGDOOM));
@signal_names[41, 56] = qw(SIGRTMIN SIGRTMAX);
$signal_names[$_] = 'SIGRTMIN+' . ($_ - 41) for 42 .. 55;

sub signal_name {
    my ($status) = @_;
    return $status > 128 ? $signal_names[$status - 128] : undef;
}

# A program that a stop signal stopped (the run's script says "<token> stopped <number>"): the
# number, if it is a stop signal's (SIGSTOP, SIGTSTP, SIGTTIN, SIGTTOU), else undef.
sub stop_signal {
    my ($number) = @_;
    return defined $number && $number =~ /\A(?:23|24|26|27)\z/ ? $number + 0 : undef;
}

# The line that says so, for the run's text output.
sub stopped_text {
    my ($signal) = @_;
    return "qnx-mac: the program was stopped by $signal (by itself or another process), and nothing would continue it, "
        . "so qnx-mac ended it\n";
}

# qnx-mac run --max-output, which qnx-mac gives its helpers in QNX_MAC_RUN_MAX_OUTPUT; undef without it.
sub max_output {
    my $max = $ENV{QNX_MAC_RUN_MAX_OUTPUT};
    return defined $max && $max ne '' ? $max : undef;
}

# A program's output, kept in three files (output, stdout, stderr) in a directory rather than in
# memory, for a JSON result: 20 MB of output took over 300 MB in memory. Usage:
#   my $spool = RunResult::Spool->new(<directory>[, <max bytes per field>]);
#   $spool->add('stdout', <bytes>);    # output gets them too
#   $spool->print_field(<handle>, 'stdout');    # "stdout":"...", and with a max "stdout_omitted_bytes":<n>
#   $spool->clear;
package RunResult::Spool;

sub new {
    my ($class, $dir, $max) = @_;
    my %fh;
    for my $name (qw(output stdout stderr)) {
        open($fh{$name}, '+>:raw', "$dir/$name") or die "qnx-mac: can't write $dir/$name: $!\n";
        select((select($fh{$name}), $| = 0)[0]);
    }
    return bless { dir => $dir, fh => \%fh, max => $max }, $class;
}

sub add {
    my ($self, $name, $bytes) = @_;
    for my $file ($name, 'output') {
        print { $self->{fh}{$file} } $bytes or die "qnx-mac: can't write $self->{dir}/$file: $!\n";
    }
}

sub clear {
    my ($self) = @_;
    for my $fh (values %{ $self->{fh} }) {
        truncate($fh, 0);
        seek($fh, 0, 0);
    }
}

sub print_field {
    my ($self, $out, $name) = @_;
    my $fh = $self->{fh}{$name};
    $fh->flush or die "qnx-mac: can't write $self->{dir}/$name: $!\n";
    print $out qq("$name":);
    my $omitted = RunResult::print_json_file($out, "$self->{dir}/$name", $self->{max});
    print $out qq(,"${name}_omitted_bytes":$omitted) if defined $self->{max};
}

1;
