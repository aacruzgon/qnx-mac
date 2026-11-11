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

# Prints the contents of a file as a JSON string, as json_string would, without the file's last
# newline, if it ends in one. It is read and escaped a piece at a time, so that program output of
# any size takes little memory. Usage: print_json_file(<output handle>, <path>)
sub print_json_file {
    my ($out, $path) = @_;
    open(my $in, '<:raw', $path) or die "qnx-mac: can't read $path: $!\n";
    my $left = -s $in;
    if ($left) {
        seek($in, $left - 1, 0);
        read($in, my $last, 1);
        $left-- if $last eq "\n";
        seek($in, 0, 0);
    }
    print $out '"';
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
    print $out '"';
    close $in;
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

# A program's output, kept in three files (output, stdout, stderr) in a directory rather than in
# memory, for a JSON result: 20 MB of output took over 300 MB in memory. Usage:
#   my $spool = RunResult::Spool->new(<directory>);
#   $spool->add('stdout', <bytes>);    # output gets them too
#   $spool->print_field(<handle>, 'stdout');    # "stdout":"..."
#   $spool->clear;
package RunResult::Spool;

sub new {
    my ($class, $dir) = @_;
    my %fh;
    for my $name (qw(output stdout stderr)) {
        open($fh{$name}, '+>:raw', "$dir/$name") or die "qnx-mac: can't write $dir/$name: $!\n";
        select((select($fh{$name}), $| = 0)[0]);
    }
    return bless { dir => $dir, fh => \%fh }, $class;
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
    RunResult::print_json_file($out, "$self->{dir}/$name");
}

1;
