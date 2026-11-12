# A Mac serial device as qnx-mac's serial bridge and recorder open it: exclusively, raw, 8N1, at the
# rate asked for, without touching DTR and RTS. Only modules that come with macOS's Perl.
# See docs/design/serial-bridge.md, "Opening the device" and "termios and the control lines".
package SerialDevice;

use strict;
use warnings;
use Fcntl qw(O_RDWR O_NOCTTY O_NONBLOCK);
use POSIX qw(:termios_h EBUSY ENOENT ENXIO EACCES);
use Time::HiRes qw(sleep);

# macOS's ioctl numbers (sys/ttycom.h and IOKit/serial/ioss.h).
use constant {
    TIOCEXCL => 0x2000740d,
    TIOCMBIS => 0x8004746c,
    TIOCMBIC => 0x8004746b,
    TIOCMGET => 0x4004746a,
    IOSSIOSPEED => 0x80085402,
    TIOCM_DTR => 0x2,
    TIOCM_RTS => 0x4,
};

# The rates termios takes by itself; any other goes through IOSSIOSPEED.
our @STANDARD_RATES = (50, 75, 110, 134, 150, 200, 300, 600, 1200, 1800, 2400, 4800, 7200, 9600, 14400,
    19200, 28800, 38400, 57600, 76800, 115200, 230400, 460800, 921600);
our $MIN_BAUD = 50;
our $MAX_BAUD = 4_000_000;

# Why an open failed, in words for the person who asked.
sub open_error {
    my ($path, $errno) = @_;
    local $! = $errno;
    my $text = "$!";
    return "$path doesn't exist: is the device plugged in? qnx-mac vm serial list shows the Mac's serial devices"
        if $errno == ENOENT;
    return "can't open $path: $text: another program has it open (lsof $path names it)" if $errno == EBUSY;
    return "can't open $path: $text: the device has gone" if $errno == ENXIO;
    return "can't open $path: $text" if $errno == EACCES;
    return "can't open $path: $text";
}

# Opens and configures a device. Returns the handle, or dies with a message. The handle is
# non-blocking. Usage: SerialDevice::open_device(<path>, <baud>)
sub open_device {
    my ($path, $baud) = @_;
    my $fh;
    sysopen($fh, $path, O_RDWR | O_NOCTTY | O_NONBLOCK) or die open_error($path, $! + 0) . "\n";
    # No other open is allowed while this one lasts, except root's: another program gets "Resource
    # busy". Pseudo-terminals accept this without enforcing it.
    unless (ioctl($fh, TIOCEXCL, 0)) {
        my $error = "$!";
        close $fh;
        die "can't take $path for itself (TIOCEXCL): $error\n";
    }
    eval { configure($fh, $path, $baud); 1 } or do {
        my $error = $@;
        close $fh;
        die $error;
    };
    return $fh;
}

# Raw mode, 8N1, the receiver on, modem status ignored, HUPCL left as it is (macOS's default is on),
# at the rate asked for: the nearest standard rate at or below it with tcsetattr, then the exact rate
# with IOSSIOSPEED if it isn't a standard one.
sub configure {
    my ($fh, $path, $baud) = @_;
    my $fd = fileno $fh;
    my $t = POSIX::Termios->new;
    $t->getattr($fd) or die "$path isn't a serial device: $!\n";
    my $standard = $STANDARD_RATES[0];
    for my $rate (@STANDARD_RATES) { $standard = $rate if $rate <= $baud }
    $t->setiflag(0);
    $t->setoflag(0);
    $t->setlflag(0);
    $t->setcflag(CS8 | CREAD | CLOCAL | ($t->getcflag & HUPCL));
    $t->setcc(VMIN, 1);
    $t->setcc(VTIME, 0);
    # On macOS a speed_t is the rate itself.
    $t->setispeed($standard);
    $t->setospeed($standard);
    $t->setattr($fd, TCSANOW) or die "$path doesn't take $standard baud: $!\n";
    if ($standard != $baud) {
        ioctl($fh, IOSSIOSPEED, pack('Q', $baud)) or die "$path doesn't take $baud baud: $!\n";
    }
    return 1;
}

# Whether a rate is one the bridge accepts.
sub valid_baud {
    my ($baud) = @_;
    return defined $baud && $baud =~ /^[1-9][0-9]*$/ && $baud >= $MIN_BAUD && $baud <= $MAX_BAUD;
}

sub set_lines {
    my ($fh, $request, $lines) = @_;
    return ioctl($fh, $request, pack('i', $lines));
}

# Reboots an ESP32-style board, whose DTR and RTS drive its reset and boot-mode pins: DTR off holds it
# in reset, then RTS off releases it into a normal boot, then both back on, as an open leaves them.
# It never passes through DTR on with RTS off before the boot, which would start the ROM's
# bootloader. Dies with a message if the lines can't be set.
sub reset_board {
    my ($fh, $path) = @_;
    my $fail = sub { die "can't reset $path: its control lines can't be set ($_[0])\n" };
    my $lines = pack('i', 0);
    ioctl($fh, TIOCMGET, $lines) or $fail->("$!");
    set_lines($fh, TIOCMBIC, TIOCM_DTR) or $fail->("$!");
    sleep 0.1;
    set_lines($fh, TIOCMBIC, TIOCM_RTS) or $fail->("$!");
    sleep 0.1;
    set_lines($fh, TIOCMBIS, TIOCM_DTR) or $fail->("$!");
    set_lines($fh, TIOCMBIS, TIOCM_RTS) or $fail->("$!");
    return 1;
}

# The rate a device reads back at.
sub speed {
    my ($fh) = @_;
    my $t = POSIX::Termios->new;
    $t->getattr(fileno $fh) or return undef;
    return $t->getospeed;
}

# Whether macOS names a USB serial device after the chip's serial number, which follows it to any USB
# port (1), after its USB location, which changes with the port (0), or isn't a USB device (undef).
# Reads the I/O Registry; opens nothing.
sub name_is_stable {
    my ($path) = @_;
    return undef unless $path =~ m{^/dev/cu\.usb(?:serial|modem)-?(\S+)$};
    my $suffix = $1;
    my $registry = `/usr/sbin/ioreg -p IOUSB -l -w0 2>/dev/null`;
    return undef unless defined $registry && length $registry;
    for my $serial ($registry =~ /"USB Serial Number" = "([^"]*)"/g) {
        return 1 if $serial eq $suffix || index($suffix, $serial) == 0;
    }
    return 0;
}

1;
