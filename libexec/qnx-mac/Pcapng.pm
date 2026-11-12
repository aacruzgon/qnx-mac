# Recordings of serial traffic as pcapng (https://www.ietf.org/archive/id/draft-ietf-opsawg-pcapng-03.html),
# for qnx-mac's serial bridge, serial record, serial info and replay. Only modules that come with
# macOS's Perl. See docs/design/replay.md, "File format: pcapng".
#
# One Interface Description Block per device (link type LINKTYPE_USER0, if_name the device,
# if_description its label, if_speed the baud rate, nanosecond timestamps); one Enhanced Packet
# Block per chunk, its direction in epb_flags (1 from the device, 2 to it); events ("device gone",
# "device back", "reset", "recording stopped") as Interface Statistics Blocks with a comment and the
# packets dropped so far (isb_ifdrop: chunks the bridge couldn't pass on in whole or in part). Every
# block is written whole with one write, so a recording that was cut off reads up to its last
# complete block.
package Pcapng;

use strict;
use warnings;
use Fcntl qw(O_WRONLY O_CREAT O_EXCL);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC_RAW);

use constant {
    SHB => 0x0A0D0D0A,
    IDB => 1,
    EPB => 6,
    ISB => 5,
    BYTE_ORDER_MAGIC => 0x1A2B3C4D,
    LINKTYPE_USER0 => 147,
    # Apple's libpcap refuses every packet of an interface whose snap length is 0 ("no limit").
    SNAPLEN => 262144,
    IN => 1,
    OUT => 2,
};

# ------------------------------------------------------------------------------------- writing

sub option {
    my ($code, $value) = @_;
    my $pad = (4 - length($value) % 4) % 4;
    return pack('vv', $code, length $value) . $value . ("\0" x $pad);
}

sub options {
    my @pairs = @_;
    my $out = '';
    while (my ($code, $value) = splice(@pairs, 0, 2)) {
        next unless defined $value && length $value;
        $out .= option($code, $value);
    }
    return length $out ? $out . pack('vv', 0, 0) : '';
}

sub block {
    my ($type, $body) = @_;
    my $length = 12 + length $body;
    return pack('VV', $type, $length) . $body . pack('V', $length);
}

sub utf8_bytes {
    my ($s) = @_;
    return undef unless defined $s;
    utf8::encode($s) if utf8::is_utf8($s);
    return $s;
}

# Creates a recording; dies with a message if the file exists or can't be written.
# Usage: Pcapng->create(<path>, userappl => ..., hardware => ..., os => ..., comment => ...,
#                       merge_us => <microseconds; 0 keeps every chunk towards the device apart>)
sub create {
    my ($class, $path, %o) = @_;
    my $fh;
    sysopen($fh, $path, O_WRONLY | O_CREAT | O_EXCL, 0644)
        or die($!{EEXIST} ? "$path already exists: give the recording another name, or remove it\n"
            : "can't write $path: $!\n");
    binmode $fh;
    my $self = bless {
        fh => $fh, path => $path, interfaces => 0, pending => {},
        merge_ns => 1000 * ($o{merge_us} // 1000),
        wall0_ns => wall_ns(), mono0 => clock_gettime(CLOCK_MONOTONIC_RAW),
    }, $class;
    $self->write(block(SHB, pack('VvvVV', BYTE_ORDER_MAGIC, 1, 0, 0xFFFFFFFF, 0xFFFFFFFF)
        . options(1, utf8_bytes($o{comment}), 2, utf8_bytes($o{hardware}), 3, utf8_bytes($o{os}),
            4, utf8_bytes($o{userappl}))));
    return $self;
}

# The wall clock in nanoseconds since the epoch, as an integer: a double holds only about 238 ns
# steps at today's dates.
sub wall_ns {
    my ($seconds, $microseconds) = Time::HiRes::gettimeofday();
    return $seconds * 1_000_000_000 + $microseconds * 1000;
}

# Now, in nanoseconds since the epoch, as an integer: the wall clock when the recording started plus
# the monotonic clock's time since (small enough for a double to hold to the nanosecond), so that a
# clock change during a recording doesn't make time jump. macOS's CLOCK_MONOTONIC counts only
# microseconds; CLOCK_MONOTONIC_RAW counts nanoseconds, and goes on while the Mac sleeps too.
sub now_ns {
    my ($self) = @_;
    return $self->{wall0_ns} + int((clock_gettime(CLOCK_MONOTONIC_RAW) - $self->{mono0}) * 1e9 + 0.5);
}

# A timestamp's two 32-bit halves, high first.
sub halves { my ($t) = @_; return ($t >> 32, $t & 0xFFFFFFFF) }

sub write {
    my ($self, $data) = @_;
    my $fh = $self->{fh} or return;
    my $done = 0;
    while ($done < length $data) {
        my $w = syswrite($fh, $data, length($data) - $done, $done);
        unless (defined $w) {
            # A full disk ends the recording, not what is being recorded: the file keeps what was
            # written whole, and error() says why it stopped.
            $self->{error} = "can't write $self->{path}: $!";
            CORE::close($fh);
            undef $self->{fh};
            return;
        }
        $done += $w;
    }
    $self->{bytes_written} += length $data;
}

# Adds an interface: a device. Returns its index.
# Usage: $writer->add_interface(name => <device>, description => <label>, speed => <baud>)
sub add_interface {
    my ($self, %o) = @_;
    $self->write(block(IDB, pack('vvV', LINKTYPE_USER0, 0, SNAPLEN)
        . options(2, utf8_bytes($o{name}), 3, utf8_bytes($o{description}),
            8, (defined $o{speed} ? pack('Q<', $o{speed}) : undef), 9, pack('C', 9))));
    my $index = $self->{interfaces}++;
    $self->{stats}[$index] = { in_packets => 0, in_bytes => 0, out_packets => 0, out_bytes => 0 };
    return Pcapng::Interface->new($self, $index);
}

sub epb {
    my ($self, $if, $t, $direction, $data) = @_;
    my $pad = (4 - length($data) % 4) % 4;
    $self->write(block(EPB, pack('VVVVV', $if, halves($t), length $data, length $data)
        . $data . ("\0" x $pad) . options(2, pack('V', $direction))));
    my $s = $self->{stats}[$if];
    my $key = $direction == IN ? 'in' : 'out';
    $s->{"${key}_packets"}++;
    $s->{"${key}_bytes"} += length $data;
}

# Writes what is waiting to be merged, on every interface, so that blocks stay in time order.
sub flush_all {
    my ($self) = @_;
    for my $if (sort keys %{$self->{pending}}) {
        my $p = delete $self->{pending}{$if};
        $self->epb($if, $p->{t}, OUT, $p->{data});
    }
}

# A chunk read from the device (in) or written to it (out). Chunks towards the device that come
# within merge_us of the first one waiting are merged into one packet, stamped with its first
# byte's time: QEMU hands the guest's writes over a byte at a time.
sub packet {
    my ($self, $if, $direction, $data, $t) = @_;
    $t //= $self->now_ns;
    if ($direction eq 'out' && $self->{merge_ns} > 0) {
        my $p = $self->{pending}{$if};
        if ($p && $t - $p->{t} < $self->{merge_ns} && length($p->{data}) + length($data) <= SNAPLEN) {
            $p->{data} .= $data;
            return;
        }
        $self->flush_all;
        $self->{pending}{$if} = { t => $t, data => $data };
        return;
    }
    $self->flush_all;
    while (length $data > SNAPLEN) {
        $self->epb($if, $t, $direction eq 'in' ? IN : OUT, substr($data, 0, SNAPLEN, ''));
    }
    $self->epb($if, $t, $direction eq 'in' ? IN : OUT, $data);
}

# Seconds until a merge in progress must be written, or undef if none is waiting.
sub flush_due {
    my ($self, $now) = @_;
    my @t = map { $_->{t} } values %{$self->{pending}};
    return undef unless @t;
    my ($first) = sort { $a <=> $b } @t;
    return ($first + $self->{merge_ns} - $self->now_ns) / 1e9;
}

# Writes a merge whose time is up.
sub flush {
    my ($self) = @_;
    return unless %{$self->{pending}};
    my $now = $self->now_ns;
    $self->flush_all if grep { $now - $_->{t} >= $self->{merge_ns} } values %{$self->{pending}};
}

# An event on an interface, with the packets dropped so far, now or at a time in nanoseconds.
sub event {
    my ($self, $if, $comment, $dropped, $t) = @_;
    $self->flush_all;
    $t //= $self->now_ns;
    $self->write(block(ISB, pack('VVV', $if, halves($t))
        . options(1, utf8_bytes($comment), 5, pack('Q<', $dropped // 0))));
}

sub stats { my ($self, $if) = @_; return $self->{stats}[$if] }
sub error { return $_[0]{error} }

sub close {
    my ($self) = @_;
    return unless $self->{fh};
    $self->flush_all;
    CORE::close($self->{fh});
    undef $self->{fh};
}

# One interface of a recording, for the bridge: packet(), event(), flush_due(), flush(), close().
package Pcapng::Interface;

sub new { my ($class, $writer, $index) = @_; return bless { w => $writer, if => $index }, $class }
sub number { return $_[0]{if} }
sub packet { my ($self, $direction, $data) = @_; $self->{w}->packet($self->{if}, $direction, $data) }
sub event { my ($self, $comment, $dropped) = @_; $self->{w}->event($self->{if}, $comment, $dropped) }
sub flush_due { return $_[0]{w}->flush_due }
sub flush { $_[0]{w}->flush }
sub stats { my ($self) = @_; return $self->{w}->stats($self->{if}) }
sub error { return $_[0]{w}->error }

# Ends the interface's recording with an event, and closes the file.
sub close {
    my ($self, $comment, $dropped) = @_;
    $self->{w}->event($self->{if}, $comment, $dropped) if defined $comment;
    $self->{w}->close;
}

# ------------------------------------------------------------------------------------- reading

package Pcapng::Reader;

# Opens a recording for reading. Dies with a message if it isn't one. With offsets => 1, packets
# come with the file offset and length of their bytes instead of the bytes, for a reader that keeps
# only an index. Usage: Pcapng::Reader->open(<path>, [offsets => 1])
sub open {
    my ($class, $path, %o) = @_;
    CORE::open(my $fh, "<", $path) or die "can't read $path: $!\n";
    binmode $fh;
    my $self = bless { fh => $fh, path => $path, interfaces => [], base => 0, sections => 0,
        unknown_blocks => 0, corrupt_blocks => 0, truncated => 0, le => 1, offsets => $o{offsets},
        buf => '', base_at => 0, pos => 0 }, $class;
    my $head = '';
    read($fh, $head, 12);
    die "$path isn't a pcapng recording\n" unless length $head == 12 && substr($head, 0, 4) eq pack('V', Pcapng::SHB);
    seek($fh, 0, 0);
    binmode $fh;
    return $self;
}

sub u16 { my ($self, $b) = @_; return unpack($self->{le} ? 'v' : 'n', $b) }
sub u32 { my ($self, $b) = @_; return unpack($self->{le} ? 'V' : 'N', $b) }
sub u64 {
    my ($self, $b) = @_;
    return $self->{le} ? unpack('Q<', $b) : unpack('Q>', $b);
}

# A block's options as a list of [code, value]; undef if one runs past the end of the block.
sub parse_options {
    my ($self, $data) = @_;
    my @options;
    my $at = 0;
    while ($at + 4 <= length $data) {
        my $code = $self->u16(substr($data, $at, 2));
        my $len = $self->u16(substr($data, $at + 2, 2));
        last if $code == 0;
        return undef if $at + 4 + $len > length $data;
        push @options, [$code, substr($data, $at + 4, $len)];
        $at += 4 + $len + (4 - $len % 4) % 4;
    }
    return \@options;
}

# A timestamp in nanoseconds, from the interface's resolution, in integers.
sub to_ns {
    my ($ts, $resol) = @_;
    if ($resol & 0x80) {
        # Units of 2^-n seconds: whole seconds, then the fraction (exact while n is at most 30).
        my $n = $resol & 0x7f;
        return int($ts * 1e9 / 2**$n) if $n > 30;
        return ($ts >> $n) * 1_000_000_000 + ((($ts & ((1 << $n) - 1)) * 1_000_000_000) >> $n);
    }
    return $ts * 10**(9 - $resol) if $resol <= 9;
    return 0 if $resol > 27;
    my $d = 10**($resol - 9);
    use integer;
    return $ts / $d;
}

# The next block of interest, as a hash: {type => 'packet', if, t, direction ('in', 'out' or
# undef), data, or offset and length with offsets => 1}, {type => 'event', if, t, comment, dropped}, {type => 'interface', ...} or
# {type => 'section', ...}; undef at the end. A block cut off at the end of the file ends the
# reading and sets truncated. A block too short for what it says it holds (a packet longer than its
# block, an option running past it, lengths that disagree) is skipped and counted in corrupt_blocks.
sub next_block {
    my ($self) = @_;
    while (1) {
        # The file is read a mebibyte at a time: $self->{buf} holds it from file offset $self->{base_at},
        # and the next block starts at $self->{pos} in it.
        my $pos = $self->{pos};
        my $head = $pos + 8 <= length $self->{buf} ? substr($self->{buf}, $pos, 8) : $self->take(8);
        return undef unless length $head;
        if (length $head < 8) { $self->{truncated} = 1; return undef }
        my $at = $self->{base_at} + $self->{pos};
        my $type_le = unpack('V', $head);
        if ($type_le == Pcapng::SHB) {
            # The byte order is the section's, from its magic.
            my $magic = $self->take(4, 8);
            if (length $magic != 4) { $self->{truncated} = 1; return undef }
            $self->{le} = unpack('V', $magic) == Pcapng::BYTE_ORDER_MAGIC ? 1 : 0;
        }
        my ($type, $length) = unpack($self->{le} ? 'VV' : 'NN', $head);
        if ($length < 12 || $length % 4) { $self->{truncated} = 1; return undef }
        $pos = $self->{pos};
        my $block = $pos + $length <= length $self->{buf} ? substr($self->{buf}, $pos, $length) : $self->take($length);
        if (length $block != $length) { $self->{truncated} = 1; return undef }
        $self->{pos} += $length;
        $self->{at} = $at;
        my $parsed = $self->block($type, substr($block, 8, $length - 12));
        if (!defined $parsed || unpack($self->{le} ? 'V' : 'N', substr($block, $length - 4, 4)) != $length) {
            $self->{corrupt_blocks}++;
            next;
        }
        return $parsed if ref $parsed;
    }
}

# The next <n> bytes, <skip> bytes past where the next block starts, without moving past them;
# fewer at the end of the file.
sub take {
    my ($self, $n, $skip) = @_;
    $skip //= 0;
    my $need = $self->{pos} + $skip + $n;
    while (length $self->{buf} < $need && !$self->{eof}) {
        # Drop what has been read, then add a mebibyte (or what the block needs).
        if ($self->{pos}) {
            $self->{buf} = substr($self->{buf}, $self->{pos});
            $self->{base_at} += $self->{pos};
            $need -= $self->{pos};
            $self->{pos} = 0;
        }
        my $want = $need - length $self->{buf};
        $want = 1 << 20 if $want < 1 << 20;
        my $got = read($self->{fh}, $self->{buf}, $want, length $self->{buf});
        $self->{eof} = 1 unless $got;
    }
    return substr($self->{buf}, $self->{pos} + $skip, $n) // '';
}

# A block's contents: a hash for the kinds next_block returns, 0 for a block to skip, undef for one
# that is too short for what it says it holds.
sub block {
    my ($self, $type, $body) = @_;
    my $size = length $body;
    if ($type == Pcapng::SHB) {
        return undef if $size < 16;
        my $options = $self->parse_options(substr($body, 16)) or return undef;
        $self->{base} = scalar @{$self->{interfaces}};
        $self->{sections}++;
        my %s = (type => 'section');
        for my $o (@$options) {
            $s{comment} = $o->[1] if $o->[0] == 1;
            $s{hardware} = $o->[1] if $o->[0] == 2;
            $s{os} = $o->[1] if $o->[0] == 3;
            $s{userappl} = $o->[1] if $o->[0] == 4;
        }
        return \%s;
    }
    if ($type == Pcapng::IDB) {
        return undef if $size < 8;
        my $options = $self->parse_options(substr($body, 8)) or return undef;
        my %i = (type => 'interface', index => scalar @{$self->{interfaces}},
            linktype => $self->u16(substr($body, 0, 2)), tsresol => 6);
        for my $o (@$options) {
            $i{name} = $o->[1] if $o->[0] == 2;
            $i{description} = $o->[1] if $o->[0] == 3;
            $i{speed} = $self->u64($o->[1]) if $o->[0] == 8 && length $o->[1] == 8;
            $i{tsresol} = unpack('C', $o->[1]) if $o->[0] == 9 && length $o->[1] == 1;
        }
        push @{$self->{interfaces}}, \%i;
        return \%i;
    }
    if ($type == Pcapng::EPB || $type == Pcapng::ISB) {
        return undef if $size < ($type == Pcapng::EPB ? 20 : 12);
        my $if = $self->{base} + unpack($self->{le} ? 'V' : 'N', $body);
        my $interface = $self->{interfaces}[$if];
        unless ($interface) { $self->{unknown_blocks}++; return 0 }
        my $le = $self->{le};
        my (undef, $hi, $lo, $caplen) = unpack($le ? 'VVVV' : 'NNNN', $body);
        my $resol = $interface->{tsresol};
        my $t = $resol == 9 ? ($hi << 32) | $lo : to_ns(($hi << 32) | $lo, $resol);
        if ($type == Pcapng::EPB) {
            my $padded = $caplen + (4 - $caplen % 4) % 4;
            return undef if 20 + $padded > $size;
            # The options, inline: a packet block's are read hundreds of thousands of times.
            my $direction;
            my $at = 20 + $padded;
            while ($at + 4 <= $size) {
                my ($code, $len) = unpack($le ? 'vv' : 'nn', substr($body, $at, 4));
                last if $code == 0;
                return undef if $at + 4 + $len > $size;
                if ($code == 2 && $len == 4) {
                    my $flags = unpack($le ? 'V' : 'N', substr($body, $at + 4, 4)) & 3;
                    $direction = $flags == 1 ? 'in' : $flags == 2 ? 'out' : undef;
                }
                $at += 4 + $len + (4 - $len % 4) % 4;
            }
            return { type => 'packet', if => $if, t => $t, direction => $direction, length => $caplen,
                $self->{offsets} ? (offset => $self->{at} + 28) : (data => substr($body, 20, $caplen)) };
        }
        my $options = $self->parse_options(substr($body, 12)) or return undef;
        my %e = (type => 'event', if => $if, t => $t, dropped => 0);
        for my $o (@$options) {
            $e{comment} = $o->[1] if $o->[0] == 1;
            $e{dropped} = $self->u64($o->[1]) if $o->[0] == 5 && length $o->[1] == 8;
        }
        return \%e;
    }
    $self->{unknown_blocks}++;
    return 0;
}

sub interfaces { return $_[0]{interfaces} }
sub truncated { return $_[0]{truncated} }
sub unknown_blocks { return $_[0]{unknown_blocks} }
sub corrupt_blocks { return $_[0]{corrupt_blocks} }
sub close { CORE::close($_[0]{fh}) }

1;
