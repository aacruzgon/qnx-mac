#!/usr/bin/perl
# qnx-mac's serial bridge: the commands under `qnx-mac vm serial`, and the helper process that
# copies bytes between a Mac serial device (/dev/cu.*) and one of the persistent VM's serial ports,
# a Unix socket that QEMU serves. bin/qnx-mac runs it with the VM's directory and state in the
# environment. Only modules that come with macOS's Perl. See docs/design/serial-bridge.md.
#
# Usage: serial-bridge.pl list|attach|detach|reset [options]   (the vm serial commands)
#        serial-bridge.pl stop-all                              (vm stop and vm start: prints a count)
#        serial-bridge.pl count                                 (vm status: ports with a helper)
#
# Files per port, in $QNX_MAC_HOME/vm/persistent/serial (mode 700):
#   N.sock   QEMU's socket            N.lock   flocked by the helper for its lifetime
#   N.state  what is attached         N.stats  the helper's counters, once a second and at exit
#   N.log    the helper's messages    N.ctl    the helper's control socket (reset)
# and $QNX_MAC_HOME/serial/devices/<device name>.lock, flocked while a device is in use.
use strict;
use warnings;
use FindBin;
use lib $FindBin::RealBin;
use B ();
use Cwd qw(abs_path getcwd);
use Errno qw(EAGAIN EWOULDBLOCK EINTR EIO ENXIO EPIPE ECONNRESET);
use Fcntl qw(:flock O_RDWR O_CREAT);
use IO::Socket::UNIX;
use IO::Select;
use JSON::PP;
use POSIX qw(setsid strftime WNOHANG);
use Socket qw(SOCK_STREAM);
use Time::HiRes qw(time sleep);
use SerialDevice;
use Pcapng;

my @PORTS = (2 .. 8);
# --port's default order: the virtio ports first, so that the UART stays free for a program that
# needs a real UART driver.
my @PORT_ORDER = (3 .. 8, 2);
# What the helper keeps for the guest when it isn't reading, before it drops bytes as a UART would.
my $TO_VM_LIMIT = 256 * 1024;
# What it keeps for the device before it stops reading the guest, which flow control then holds back.
my $TO_DEVICE_LIMIT = 64 * 1024;

my $vm_dir = $ENV{QNX_MAC_SERIAL_VM_DIR} or die "serial-bridge.pl: run it through qnx-mac\n";
my $home = $ENV{QNX_MAC_HOME} // "$ENV{HOME}/.qnx-mac";
my $vm_state = $ENV{QNX_MAC_SERIAL_VM} // 'stopped';
my $serial_dir = "$vm_dir/serial";
my $devices_dir = "$home/serial/devices";
my $json = 0;

# ------------------------------------------------------------------------------------------- JSON

# An object whose keys keep their order: obj(key => value, ...).
sub obj { return bless [@_], 'SerialBridge::Object' }
my $JSON_SCALAR = JSON::PP->new->allow_nonref->ascii->canonical;
sub num { my ($v) = @_; return defined $v && length $v ? 0 + $v : undef }
sub bool { return $_[0] ? JSON::PP::true : JSON::PP::false }

sub encode {
    my ($v) = @_;
    return 'null' unless defined $v;
    if (ref $v eq 'SerialBridge::Object') {
        my @pairs = @$v;
        my @out;
        while (my ($k, $value) = splice(@pairs, 0, 2)) {
            push @out, encode("$k") . ':' . encode($value);
        }
        return '{' . join(',', @out) . '}';
    }
    return '[' . join(',', map { encode($_) } @$v) . ']' if ref $v eq 'ARRAY';
    return $v ? 'true' : 'false' if JSON::PP::is_bool($v);
    return '{' . join(',', map { encode("$_") . ':' . encode($v->{$_}) } sort keys %$v) . '}' if ref $v eq 'HASH';
    # A value Perl holds as a number is one, even if it was also used as a string (in a path, say);
    # one read from a file or the command line is a string unless num() made it a number.
    my $flags = B::svref_2object(\$v)->FLAGS;
    if (($flags & (B::SVf_IOK() | B::SVf_NOK())) && $v =~ /^-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?$/) {
        return $v + 0 eq $v ? "$v" : $JSON_SCALAR->encode($v + 0);
    }
    # A string's bytes are read as UTF-8 where they can be; others stay as they are, escaped, so the
    # result is valid JSON whatever a path or a message holds.
    my $copy = $v;
    utf8::decode($copy) unless utf8::is_utf8($copy);
    return $JSON_SCALAR->encode($copy);
}

# Prints a command's result: JSON with --json, else the text.
sub done {
    my ($result, $text) = @_;
    if ($json) {
        print encode($result), "\n";
    } elsif (defined $text && length $text) {
        print $text;
    }
    exit 0;
}

# Reports a failure as {"ok": false, "error": ...} or on standard error, and exits 1.
sub fail {
    my ($message) = @_;
    chomp $message;
    if ($json) {
        print encode(obj(ok => JSON::PP::false, error => $message)), "\n";
    } else {
        print STDERR "qnx-mac: $message\n";
    }
    exit 1;
}

# -------------------------------------------------------------------------------------- the files

sub read_kv {
    my ($file) = @_;
    my %kv;
    open(my $f, '<', $file) or return undef;
    while (my $line = <$f>) {
        chomp $line;
        $kv{$1} = $2 if $line =~ /^([a-z_]+)=(.*)$/;
    }
    close $f;
    return \%kv;
}

# Writes key=value lines atomically. Usage: write_kv(<file>, key => value, ...)
sub write_kv {
    my ($file, @pairs) = @_;
    my $tmp = "$file.$$.tmp";
    open(my $f, '>', $tmp) or return 0;
    while (my ($k, $v) = splice(@pairs, 0, 2)) {
        $v //= '';
        $v =~ s/[\r\n]/ /g;
        print $f "$k=$v\n";
    }
    close $f or return 0;
    return rename($tmp, $file);
}

sub guest_device { return "/dev/ser$_[0]" }
sub driver_device { return $_[0] == 2 ? '/dev/ser2' : "/dev/vcon$_[0]" }
sub port_kind { return $_[0] == 2 ? 'uart' : 'virtio' }
sub iso_time { return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($_[0] // time)) }

# A process's start time, in the C locale, as bin/qnx-mac's started_at records it.
sub started_at {
    my ($pid) = @_;
    local $ENV{LC_ALL} = 'C';
    my $started = `/bin/ps -p $pid -o lstart= 2>/dev/null`;
    $started =~ s/\s+$// if defined $started;
    return $started // '';
}

# Whether a process is still the one that was recorded: same id, same start time.
sub same_process {
    my ($pid, $started) = @_;
    return 0 unless $pid && $pid =~ /^\d+$/ && kill(0, $pid);
    return 1 unless defined $started && length $started;
    return started_at($pid) eq $started;
}

# Takes a lock file without waiting. Returns the handle, or undef if someone holds it.
sub try_lock {
    my ($file) = @_;
    sysopen(my $f, $file, O_RDWR | O_CREAT, 0600) or die "can't open $file: $!\n";
    return flock($f, LOCK_EX | LOCK_NB) ? $f : undef;
}

# The same, retried for a moment: list and count take a port's lock for an instant to see whether a
# helper holds it, and an attach at that instant mustn't take that for a helper.
sub take_lock {
    my ($file) = @_;
    for (1 .. 15) {
        my $f = try_lock($file);
        return $f if $f;
        sleep 0.02;
    }
    return undef;
}

# What holds a port: its state, if a helper holds its lock. A port whose helper is gone (killed
# outright, or ended with the VM) has its files removed and gives undef.
sub port_holder {
    my ($port) = @_;
    # No lock file: nothing was ever attached to the port in this VM.
    return undef unless -e "$serial_dir/$port.lock";
    if (my $lock = try_lock("$serial_dir/$port.lock")) {
        unlink "$serial_dir/$port.state", "$serial_dir/$port.ctl";
        unlink "$serial_dir/$port.stats" unless -e "$serial_dir/$port.state";
        close $lock;
        return undef;
    }
    return read_kv("$serial_dir/$port.state") // {};
}

# The device lock's file for a device path: one per device name.
sub device_lock_file {
    my ($device) = @_;
    (my $name = $device) =~ s{.*/}{};
    $name =~ s/[^A-Za-z0-9._-]/_/g;
    return "$devices_dir/$name.lock";
}

# Who holds a device, as words, from what its lock file says.
sub device_holder {
    my ($device) = @_;
    my $kv = read_kv(device_lock_file($device)) // {};
    if (($kv->{mode} // '') eq 'record') {
        return "a qnx-mac serial record" . ($kv->{pid} ? " (process $kv->{pid})" : '');
    }
    return "port $kv->{port}" . ($kv->{pid} ? " (process $kv->{pid})" : '') if $kv->{port};
    return 'another qnx-mac command';
}

# Records who holds a lock, in the lock file itself: written in place, since a new file (a rename)
# would leave the lock on the old one.
sub note_lock {
    my ($lock, @pairs) = @_;
    my $text = '';
    while (my ($k, $v) = splice(@pairs, 0, 2)) { $text .= "$k=$v\n" }
    truncate($lock, 0);
    sysseek($lock, 0, 0);
    syswrite($lock, $text);
}

sub read_stats {
    my ($port) = @_;
    return read_kv("$serial_dir/$port.stats") // {};
}

# Why a bridge's recording or a replay's capture stopped being written, from its stats; undef if it
# didn't.
sub record_error {
    my ($stats) = @_;
    return length($stats->{record_error} // '') ? $stats->{record_error} : undef;
}

my @COUNTERS = qw(bytes_to_vm bytes_to_device dropped_to_vm dropped_to_device reopens);

# ---------------------------------------------------------------------------------- arguments

sub need_value {
    my ($args, $option) = @_;
    fail("$option needs a value") unless @$args;
    return shift @$args;
}

sub parse_port {
    my ($value, $what) = @_;
    fail("$what must be a port from 2 to 8, as qnx-mac vm serial list shows")
        unless defined $value && $value =~ /^[2-8]$/;
    return 0 + $value;
}

# A path given by the user, made absolute (the helper works in the serial directory).
sub absolute {
    my ($path) = @_;
    return $path if $path =~ m{^/};
    return getcwd() . "/$path";
}

# Checks a device path, and gives it back as it will be opened.
sub check_device {
    my ($device) = @_;
    fail("the device path has a control character") if $device =~ /[\x00-\x1f\x7f]/;
    if ($device =~ m{^/dev/tty\.(.+)$}) {
        fail("use /dev/cu.$1, not $device: opening a /dev/tty.* device waits for a carrier signal on macOS");
    }
    $device = absolute($device);
    return $device if $device =~ m{^/dev/cu\.};
    # Anything else that is a terminal device, such as a pseudo-terminal, is accepted too.
    my $target = -l $device ? abs_path($device) : $device;
    if (!-e $device) {
        fail("$device doesn't exist: is the device plugged in? qnx-mac vm serial list shows the Mac's serial devices");
    }
    fail("$device isn't a serial device (use a /dev/cu.* device)") unless defined $target && -c $target;
    return $device;
}

# Where a recording goes: a bare name in $QNX_MAC_HOME/recordings (mode 700), any other path as given.
# The folder is made only when the recording is (open_recording), so that a usage error writes nothing.
sub recording_path {
    my ($path, $option) = @_;
    fail("$option needs a file name") unless length $path;
    fail("$option: the file name has a control character") if $path =~ /[\x00-\x1f\x7f]/;
    return absolute($path) if $path =~ m{/};
    return "$home/recordings/$path";
}

sub parse_merge {
    my ($value) = @_;
    fail("--merge-us must be a whole number of microseconds, 0 to keep every write apart")
        unless $value =~ /^[0-9]+$/ && $value <= 1_000_000;
    return 0 + $value;
}

# The Mac, for a recording's header.
sub mac_description {
    my $model = `/usr/sbin/sysctl -n hw.model 2>/dev/null` // '';
    my $version = `/usr/bin/sw_vers -productVersion 2>/dev/null` // '';
    chomp($model, $version);
    return ($model, "macOS $version");
}

# Creates a recording, with the command that made it as its comment. Fails with a message.
sub open_recording {
    my ($path, $merge_us, $command, @args) = @_;
    if (index($path, "$home/recordings/") == 0) {
        mkdir $home, 0700;
        mkdir "$home/recordings", 0700;
    }
    my ($hardware, $os) = mac_description();
    my $line = join(' ', 'qnx-mac', $command, map { /^[A-Za-z0-9_.\/:=,+-]+$/ ? $_ : "'" . s/'/'\\''/gr . "'" } @args);
    my $writer = eval {
        Pcapng->create($path, merge_us => $merge_us, userappl => 'qnx-mac', hardware => $hardware, os => $os,
            comment => $line);
    } or fail($@);
    return $writer;
}

# ------------------------------------------------------------------------------------- the helper

my $quit;

# Closes every descriptor but the ones given, so that the helper doesn't keep the caller's pipes
# open (a $(...) or a tool waiting for qnx-mac's output would wait for the helper).
sub close_others {
    my %keep = map { $_ => 1 } (0, 1, 2, @_);
    for my $fd (3 .. 255) {
        POSIX::close($fd) unless $keep{$fd};
    }
}

# Starts the helper: forks, and the child leaves the terminal's session, writes the port's state,
# says it is ready through a pipe, and runs <loop>. Returns the helper's process id once it is
# ready, or fails. Usage: start_helper(<port>, <state pairs>, <descriptors to keep>, <loop>)
sub start_helper {
    my ($ports, $state, $keep, $loop) = @_;
    pipe(my $ready_r, my $ready_w) or fail("can't start the helper: $!");
    my $pid = fork();
    fail("can't start the helper: $!") unless defined $pid;
    if ($pid == 0) {
        close $ready_r;
        setsid();
        open(STDIN, '<', '/dev/null');
        open(STDOUT, '>>', "$serial_dir/$ports->[0].log");
        open(STDERR, '>&', \*STDOUT);
        STDOUT->autoflush(1);
        close_others(fileno $ready_w, @$keep);
        $SIG{$_} = sub { $quit //= 'signal' } for qw(TERM INT HUP);
        $SIG{PIPE} = 'IGNORE';
        my $started = started_at($$);
        for my $port (@$ports) {
            write_kv("$serial_dir/$port.state", @$state, pid => $$, started => $started);
        }
        print STDOUT iso_time(), " helper $$ started for port @$ports\n";
        syswrite($ready_w, "ready\n");
        close $ready_w;
        my $status = eval { $loop->(); 1 } ? 0 : 1;
        print STDOUT iso_time(), " helper failed: $@" if $status;
        unlink map { ("$serial_dir/$_.state", "$serial_dir/$_.ctl") } @$ports;
        POSIX::_exit($status);
    }
    close $ready_w;
    my $line = '';
    if (IO::Select->new($ready_r)->can_read(5)) {
        sysread($ready_r, $line, 64);
    }
    close $ready_r;
    fail("the helper didn't start; its log is $serial_dir/$ports->[0].log") unless $line =~ /^ready/;
    return $pid;
}

# Listens on a port's control socket, N.ctl, for requests from vm serial reset and step.
sub listen_ctl {
    my ($port) = @_;
    unlink "$port.ctl";
    my $ctl = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => "$port.ctl", Listen => 4)
        or die "can't listen on $serial_dir/$port.ctl: $!\n";
    $ctl->blocking(0);
    return $ctl;
}

# Sends a request to a helper's control socket and returns its one-line JSON answer. While it waits,
# <check>, if given, is called twice a second and can end the wait by failing with a message.
sub ctl_request {
    my ($port, $request, $timeout, $check) = @_;
    chdir $serial_dir or fail("can't use $serial_dir: $!");
    my $s = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => "$port.ctl")
        or fail("can't reach port ${port}'s helper: $!");
    syswrite($s, "$request\n");
    my $answer = '';
    my $end = time + $timeout;
    while ($answer !~ /\n/) {
        my $left = $end - time;
        fail("port ${port}'s helper didn't answer within ${timeout}s") if $left <= 0;
        unless (IO::Select->new($s)->can_read($left < 0.5 ? $left : 0.5)) {
            if ($check && defined(my $problem = $check->())) { fail($problem) }
            next;
        }
        sysread($s, my $chunk, 65536) or last;
        $answer .= $chunk;
    }
    my $reply = eval { JSON::PP->new->decode($answer) };
    fail("port ${port}'s helper gave no answer") unless ref $reply eq 'HASH';
    return $reply;
}

# Reads a request line from a control client; gives undef until a whole line is there.
sub ctl_read {
    my ($client, $buffer) = @_;
    my $got = sysread($client, my $chunk, 4096);
    return ('', 1) if defined $got && $got == 0;
    $$buffer .= $chunk if $got;
    return ($1, 0) if $$buffer =~ s/^([^\n]*)\n//;
    return (undef, 0);
}

sub ctl_reply {
    my ($client, $reply) = @_;
    $client->blocking(1);
    syswrite($client, encode($reply) . "\n");
    close $client;
}

# The bridge's loop: device to VM and VM to device, until detach, vm stop or the VM going away.
sub bridge_loop {
    my ($b) = @_;
    my ($port, $device, $baud, $sock) = @$b{qw(port device baud sock)};
    my $dev = $b->{dev};
    my $ctl = listen_ctl($port);
    my %stats = (device_state => 'open', map { $_ => 0 } @COUNTERS);
    $stats{last_error} = '';
    $stats{record_error} = '';
    my ($to_vm, $to_device) = ('', '');
    # For the recording's events (isb_ifdrop): how many packets, chunks read from one side, were
    # dropped in whole or in part, and how many chunks are waiting for the device.
    my ($dropped_packets, $to_device_chunks) = (0, 0);
    my (%clients, %client_buffer);
    my ($next_stats, $next_reopen) = (0, 0);
    my $rec = $b->{rec};
    my $why = 'detached';

    my $write_stats = sub {
        write_kv("$port.stats", %stats, updated => iso_time());
    };
    # A recording that can't be written any more (a full disk) ends; the bridge goes on, and says so.
    my $check_record = sub {
        return unless $rec && !length $stats{record_error} && defined(my $error = $rec->error);
        $stats{record_error} = $error;
        print STDOUT iso_time(), " recording stopped: $error; the bridge goes on\n";
        $write_stats->();
    };
    my $gone = sub {
        my ($reason) = @_;
        close $dev if $dev;
        undef $dev;
        $stats{device_state} = 'waiting';
        $stats{last_error} = "device gone: $reason";
        $stats{dropped_to_device} += length $to_device;
        $dropped_packets += $to_device_chunks;
        ($to_device, $to_device_chunks) = ('', 0);
        $rec->event('device gone', $dropped_packets) if $rec;
        print STDOUT iso_time(), " $device gone: $reason; waiting for it to come back\n";
        $write_stats->();
    };

    until ($quit) {
        my $now = time;
        my ($rin, $win) = ('', '');
        vec($rin, fileno $sock, 1) = 1 if length $to_device < $TO_DEVICE_LIMIT;
        vec($win, fileno $sock, 1) = 1 if length $to_vm;
        if ($dev) {
            vec($rin, fileno $dev, 1) = 1;
            vec($win, fileno $dev, 1) = 1 if length $to_device;
        }
        vec($rin, fileno $ctl, 1) = 1;
        vec($rin, fileno $_, 1) = 1 for values %clients;
        my $timeout = 0.2;
        if ($rec) {
            my $due = $rec->flush_due;
            $timeout = $due if defined $due && $due < $timeout;
        }
        $timeout = 0 if $timeout < 0;
        my $n = select(my $rout = $rin, my $wout = $win, undef, $timeout);
        last if $quit;
        if ($n < 0) {
            next if $! == EINTR;
            die "select: $!\n";
        }
        $now = time;
        $rec->flush($now) if $rec;

        if ($dev && vec($rout, fileno $dev, 1)) {
            my $got = sysread($dev, my $data, 4096);
            if ($got) {
                $rec->packet('in', $data) if $rec;
                my $room = $TO_VM_LIMIT - length $to_vm;
                if ($got > $room) {
                    $dropped_packets++;
                    $stats{dropped_to_vm} += $got - ($room > 0 ? $room : 0);
                    $data = $room > 0 ? substr($data, 0, $room) : '';
                }
                $to_vm .= $data;
            } elsif (!defined $got && ($! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR)) {
            } else {
                $gone->(defined $got ? 'end of file' : "$!");
            }
        }
        if (vec($rout, fileno $sock, 1)) {
            my $got = sysread($sock, my $data, 65536);
            if ($got) {
                $rec->packet('out', $data) if $rec;
                if ($dev) {
                    $to_device .= $data;
                    $to_device_chunks++;
                } else {
                    $stats{dropped_to_device} += $got;
                    $dropped_packets++;
                }
            } elsif (!defined $got && ($! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR)) {
            } else {
                $why = 'the VM went away';
                last;
            }
        }
        if (length $to_vm && vec($wout, fileno $sock, 1)) {
            my $w = syswrite($sock, $to_vm);
            if ($w) {
                substr($to_vm, 0, $w, '');
                $stats{bytes_to_vm} += $w;
            } elsif (!defined $w && $! != EAGAIN && $! != EWOULDBLOCK && $! != EINTR) {
                $why = 'the VM went away';
                last;
            }
        }
        if ($dev && length $to_device && vec($wout, fileno $dev, 1)) {
            my $w = syswrite($dev, $to_device);
            if ($w) {
                substr($to_device, 0, $w, '');
                $to_device_chunks = 0 unless length $to_device;
                $stats{bytes_to_device} += $w;
            } elsif (!defined $w && $! != EAGAIN && $! != EWOULDBLOCK && $! != EINTR) {
                $gone->("$!");
            }
        }
        if (vec($rout, fileno $ctl, 1)) {
            if (my $c = $ctl->accept) {
                $c->blocking(0);
                $clients{fileno $c} = $c;
                $client_buffer{fileno $c} = '';
            }
        }
        for my $fd (keys %clients) {
            my $c = $clients{$fd};
            next unless vec($rout, $fd, 1);
            my ($request, $eof) = ctl_read($c, \$client_buffer{$fd});
            if ($eof) {
                delete $clients{$fd};
                close $c;
                next;
            }
            next unless defined $request;
            delete $clients{$fd};
            if ($request eq 'reset') {
                if (!$dev) {
                    ctl_reply($c, obj(ok => JSON::PP::false, error => "$device is unplugged: it can't be reset until it is back"));
                } elsif (eval { SerialDevice::reset_board($dev, $device); 1 }) {
                    $rec->event('reset', $dropped_packets) if $rec;
                    print STDOUT iso_time(), " reset $device\n";
                    ctl_reply($c, obj(ok => JSON::PP::true));
                } else {
                    ctl_reply($c, obj(ok => JSON::PP::false, error => "$@" =~ s/\n$//r));
                }
            } else {
                ctl_reply($c, obj(ok => JSON::PP::false, error => "port $port is bridged: it takes no \"$request\""));
            }
        }
        # A device that has gone is looked for every 200 ms, and opened again with the same settings
        # when it is back.
        if (!$dev && $now >= $next_reopen) {
            $next_reopen = $now + 0.2;
            if (-e $device) {
                if (my $fh = eval { SerialDevice::open_device($device, $baud) }) {
                    $dev = $fh;
                    $stats{device_state} = 'open';
                    $stats{reopens}++;
                    $stats{last_error} = '';
                    $rec->event('device back', $dropped_packets) if $rec;
                    print STDOUT iso_time(), " $device back\n";
                    $write_stats->();
                } else {
                    $stats{last_error} = "$@" =~ s/\n$//r;
                }
            }
        }
        $check_record->();
        if ($now >= $next_stats) {
            $next_stats = $now + 1;
            $write_stats->();
        }
    }
    $why = 'detached' if $quit;
    # What the guest wrote last still goes to the device, if it can within a moment.
    if ($dev && length $to_device) {
        $dev->blocking(1);
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm 1;
        eval { my $w = syswrite($dev, $to_device); $stats{bytes_to_device} += $w if $w; };
        alarm 0;
    }
    close $dev if $dev;
    $rec->close('recording stopped', $dropped_packets) if $rec;
    $check_record->();
    $stats{device_state} = 'closed';
    write_kv("$port.stats", %stats, updated => iso_time(), ended => $why);
    print STDOUT iso_time(), " bridge on port $port ended: $why\n";
}

# --------------------------------------------------------------------------------------- commands

sub require_vm {
    fail("the persistent VM isn't running; start it with: qnx-mac vm start") unless $vm_state eq 'running';
    fail("the persistent VM has no serial ports: stop it and start it again (qnx-mac vm stop, then vm start)")
        unless -S "$serial_dir/3.sock" || -S "$serial_dir/2.sock";
}

# A port's entry in list, attach and detach results.
sub port_entry {
    my ($port, $holder) = @_;
    my @entry = (port => $port, guest_device => guest_device($port), driver_device => driver_device($port),
        kind => port_kind($port), attached => bool($holder));
    unless ($holder) {
        # The result of the replay that last ended on its own here.
        if (open(my $f, '<', "$serial_dir/$port.last")) {
            my $last = eval { JSON::PP->new->decode(scalar <$f>) };
            push @entry, last_replay => $last if ref $last eq 'HASH';
        }
        return obj(@entry);
    }
    my $stats = read_stats($port);
    my $mode = $holder->{mode} // 'bridge';
    push @entry, mode => $mode, pid => num($holder->{pid}), attached_at => $holder->{attached_at};
    if ($mode eq 'bridge') {
        push @entry, device => $holder->{device}, baud => num($holder->{baud}),
            device_state => $stats->{device_state} // 'open',
            (map { $_ => num($stats->{$_} // 0) } @COUNTERS),
            last_error => (length($stats->{last_error} // '') ? $stats->{last_error} : undef),
            record => (length($holder->{record} // '') ? $holder->{record} : undef),
            record_error => record_error($stats);
    } else {
        push @entry, replay_entry($port, $holder, $stats);
    }
    return obj(@entry);
}

sub replay_entry {
    my ($port, $holder, $stats) = @_;
    return replay_fields($port, $holder, $stats);
}

# The Mac's serial devices, without opening any, and which port has each.
sub mac_devices {
    my %held;
    for my $port (@PORTS) {
        my $kv = read_kv("$serial_dir/$port.state") or next;
        $held{$kv->{device}} = $port if ($kv->{mode} // '') eq 'bridge' && $kv->{device};
    }
    my @devices;
    for my $path (sort glob('/dev/cu.*')) {
        push @devices, obj(path => $path, port => $held{$path}, stable_name => do {
            my $stable = SerialDevice::name_is_stable($path);
            defined $stable ? bool($stable) : undef;
        });
    }
    return \@devices;
}

sub cmd_list {
    my @args = @_;
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 } else { fail("unknown option for vm serial list: $a") }
    }
    my @ports;
    if ($vm_state eq 'running') {
        push @ports, port_entry($_, port_holder($_)) for @PORTS;
    }
    my $devices = mac_devices();
    my $text = '';
    if ($vm_state ne 'running') {
        $text .= "The persistent VM isn't running: its serial ports appear when it is (qnx-mac vm start).\n";
    } else {
        $text .= "Ports in the VM:\n";
        for my $p (@ports) {
            my %e = @$p;
            my $line = sprintf "  %-2d %-10s %-6s ", $e{port}, $e{guest_device}, $e{kind};
            if (!$e{attached}) {
                $line .= "free";
            } elsif ($e{mode} eq 'bridge') {
                $line .= "$e{device} at $e{baud} baud, $e{device_state}, $e{bytes_to_vm} bytes to QNX, $e{bytes_to_device} to the device";
                $line .= ", $e{dropped_to_vm}+$e{dropped_to_device} dropped" if $e{dropped_to_vm} || $e{dropped_to_device};
                $line .= ", recording to $e{record}" if defined $e{record};
                $line .= " (stopped: $e{record_error})" if defined $e{record_error};
            } else {
                $line .= "replaying $e{file}, " . ($e{state} // 'playing');
                $line .= ", capture stopped: $e{record_error}" if defined $e{record_error};
            }
            $text .= "$line\n";
        }
    }
    $text .= "Serial devices on the Mac:\n";
    $text .= "  (none)\n" unless @$devices;
    for my $d (@$devices) {
        my %e = @$d;
        $text .= "  $e{path}" . (defined $e{port} ? " (attached to port $e{port})" : '') . "\n";
    }
    done(obj(ok => JSON::PP::true, vm => ($vm_state eq 'running' ? 'running' : 'stopped'), ports => \@ports,
        devices => $devices), $text);
}

sub cmd_attach {
    my @args = @_;
    my @command_line = @args;
    my ($device, $port, $baud, $record, $reset, $merge_us, $label) = (undef, undef, 115200, undef, 0, 1000, undef);
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 }
        elsif ($a eq '--port') { $port = parse_port(need_value(\@args, $a), '--port') }
        elsif ($a eq '--baud') { $baud = need_value(\@args, $a) }
        elsif ($a eq '--reset') { $reset = 1 }
        elsif ($a eq '--record') { $record = recording_path(need_value(\@args, $a), $a) }
        elsif ($a eq '--merge-us') { $merge_us = parse_merge(need_value(\@args, $a)) }
        elsif ($a eq '--label') { $label = need_value(\@args, $a) }
        elsif ($a =~ /^-/) { fail("unknown option for vm serial attach: $a") }
        elsif (defined $device) { fail("vm serial attach takes one device; attach each device to its own port") }
        else { $device = $a }
    }
    fail("usage: qnx-mac vm serial attach <device> [--port N] [--baud B] [--reset] [--json]") unless defined $device;
    fail("--baud must be a whole number of bits per second from $SerialDevice::MIN_BAUD to $SerialDevice::MAX_BAUD")
        unless SerialDevice::valid_baud($baud);
    $device = check_device($device);
    require_vm();
    chdir $serial_dir or fail("can't use $serial_dir: $!");

    # The port: the one asked for, or the first free one.
    my ($port_lock, @tried);
    if (defined $port) {
        $port_lock = take_lock("$port.lock");
        unless ($port_lock) {
            my $holder = read_kv("$port.state") // {};
            my $what = ($holder->{mode} // '') eq 'replay' ? "a replay of $holder->{file}" : ($holder->{device} // 'something');
            fail("port $port is in use: $what" . ($holder->{pid} ? " (process $holder->{pid})" : '')
                . "; detach it with: qnx-mac vm serial detach $port");
        }
    } else {
        for my $candidate (@PORT_ORDER) {
            $port_lock = try_lock("$candidate.lock") or next;
            $port = $candidate;
            last;
        }
        fail("every serial port is in use; detach one with: qnx-mac vm serial detach <port>") unless $port_lock;
    }
    unlink "$port.state", "$port.stats", "$port.last";

    # The device: one port at a time.
    mkdir $home, 0700;
    mkdir "$home/serial", 0700;
    mkdir $devices_dir, 0700;
    my $device_lock = take_lock(device_lock_file($device))
        or fail("$device is already in use by " . device_holder($device));

    my $dev = eval { SerialDevice::open_device($device, $baud) } or fail($@);
    my $sock = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => "$port.sock")
        or fail("can't connect to port ${port}'s socket ($serial_dir/$port.sock): $!");
    $sock->blocking(0);
    # The recording starts before a reset, so that it holds the board's start-up.
    my ($writer, $rec);
    if (defined $record) {
        $writer = open_recording($record, $merge_us, 'vm serial attach', @command_line);
        $rec = $writer->add_interface(name => $device, description => $label, speed => $baud);
    }
    if ($reset) {
        eval { SerialDevice::reset_board($dev, $device); 1 } or do { unlink $record if defined $record; fail($@) };
        $rec->event('reset', 0) if $rec;
    }
    if ($writer && defined(my $error = $writer->error)) {
        unlink $record;
        fail($error);
    }
    my @warnings;
    if (defined(my $stable = SerialDevice::name_is_stable($device))) {
        push @warnings, "$device is named after its USB port, since its chip has no serial number: plugged into another port it gets another name, and the bridge only finds it again where it was" unless $stable;
    }
    my $attached_at = iso_time();
    my $b = { port => $port, device => $device, baud => $baud, dev => $dev, sock => $sock, rec => $rec };
    my $pid = start_helper([$port],
        [mode => 'bridge', port => $port, device => $device, baud => $baud, record => $record // '', attached_at => $attached_at],
        [fileno $dev, fileno $sock, fileno $port_lock, fileno $device_lock, ($writer ? fileno $writer->{fh} : ())],
        sub {
            note_lock($device_lock, mode => 'bridge', port => $port, pid => $$);
            bridge_loop($b);
        });
    my $text = "attached $device to port $port (" . guest_device($port) . " in QNX) at $baud baud"
        . ($reset ? ", after resetting it" : '') . (defined $record ? ", recording to $record" : '') . "\n";
    print STDERR "qnx-mac: warning: $_\n" for $json ? () : @warnings;
    done(obj(ok => JSON::PP::true, port => $port, guest_device => guest_device($port), driver_device => driver_device($port),
        kind => port_kind($port), device => $device, baud => 0 + $baud, pid => $pid, record => $record, reset => bool($reset),
        device_state => 'open', attached_at => $attached_at, warnings => \@warnings), $text);
}

# Stops a port's helper: SIGTERM, then SIGKILL after 2 s. Returns its final entry, or undef if
# nothing was attached.
sub stop_port {
    my ($port) = @_;
    my $holder = port_holder($port) or return undef;
    my $pid = $holder->{pid};
    if ($pid && same_process($pid, $holder->{started})) {
        kill 'TERM', $pid;
        my $end = time + 2;
        my $lock;
        until ($lock = try_lock("$serial_dir/$port.lock")) {
            last if time > $end;
            sleep 0.02;
        }
        unless ($lock) {
            kill 'KILL', $pid;
            sleep 0.1 while kill(0, $pid) && time < $end + 1;
        }
        close $lock if $lock;
    }
    my $stats = read_stats($port);
    my $mode = $holder->{mode} // 'bridge';
    my @entry = (port => $port, mode => $mode);
    if ($mode eq 'bridge') {
        push @entry, device => $holder->{device}, (map { $_ => num($stats->{$_} // 0) } @COUNTERS),
            record => (length($holder->{record} // '') ? $holder->{record} : undef), record_error => record_error($stats);
    } else {
        push @entry, replay_result($port, $holder);
    }
    unlink "$serial_dir/$port.state", "$serial_dir/$port.stats", "$serial_dir/$port.ctl";
    return obj(@entry);
}

# A replay's result, for detach: what it sent, how late it was, how long QNX held it back.
sub replay_result {
    my ($port, $holder) = @_;
    my $stats = read_stats($port);
    return (file => $holder->{file}, sent_packets => num($stats->{sent_packets} // 0),
        sent_bytes => num($stats->{sent_bytes} // 0), remaining_packets => num($stats->{remaining_packets}),
        late_ms_max => num($stats->{late_ms_max} // 0), stalled_seconds => num($stats->{stalled_seconds} // 0),
        loops => num($stats->{loops} // 0), capture => (length($holder->{capture} // '') ? $holder->{capture} : undef),
        record_error => record_error($stats));
}

# Which ports a <port|device> argument names.
sub ports_named {
    my ($what, $command) = @_;
    return (parse_port($what, "the port")) if $what =~ /^\d+$/;
    for my $port (@PORTS) {
        my $kv = read_kv("$serial_dir/$port.state") or next;
        my $device = $kv->{device} // '';
        return ($port) if $device eq $what || ($what !~ m{^/} && $device eq absolute($what));
    }
    fail("$what isn't attached to any port (qnx-mac vm serial list shows what is)") if $command eq 'reset';
    return ();
}

sub cmd_detach {
    my @args = @_;
    my ($all, @targets);
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 }
        elsif ($a eq '--all') { $all = 1 }
        elsif ($a =~ /^-/) { fail("unknown option for vm serial detach: $a") }
        else { push @targets, $a }
    }
    fail("usage: qnx-mac vm serial detach <port|device|--all> [--json]") unless $all || @targets;
    fail("vm serial detach takes ports and devices, or --all, not both") if $all && @targets;
    my @ports = $all ? @PORTS : map { ports_named($_, 'detach') } @targets;
    my (%seen, @detached);
    # A replay into several ports stops as a whole: its other ports are then free, and skipped.
    for my $port (grep { !$seen{$_}++ } @ports) {
        my $entry = stop_port($port) or next;
        push @detached, $entry;
    }
    my $text = @detached ? join('', map { my %e = @$_; "detached port $e{port}" . ($e{device} ? " ($e{device})" : '') . "\n" } @detached)
        : "nothing was attached\n";
    done(obj(ok => JSON::PP::true, detached => \@detached), $text);
}

sub cmd_reset {
    my @args = @_;
    my $target;
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 }
        elsif ($a =~ /^-/) { fail("unknown option for vm serial reset: $a") }
        elsif (defined $target) { fail("vm serial reset takes one port or device") }
        else { $target = $a }
    }
    fail("usage: qnx-mac vm serial reset <port|device> [--json]") unless defined $target;
    require_vm();
    my ($port) = ports_named($target, 'reset');
    my $holder = port_holder($port) or fail("nothing is attached to port $port");
    fail("port $port is replaying a recording: there is no board to reset") if ($holder->{mode} // '') ne 'bridge';
    my $reply = ctl_request($port, 'reset', 10);
    fail($reply->{error} // "port ${port}'s helper couldn't reset the device") unless $reply->{ok};
    done(obj(ok => JSON::PP::true, port => $port, device => $holder->{device}, reset => JSON::PP::true),
        "reset $holder->{device} on port $port\n");
}

# For vm stop and vm start: stops every helper and prints how many there were.
sub cmd_stop_all {
    my $count = 0;
    for my $port (@PORTS) {
        $count++ if stop_port($port);
    }
    print "$count\n";
    exit 0;
}

# For vm status: how many ports are attached (a replay into several ports counts each of them).
sub cmd_count {
    my $count = grep { port_holder($_) } @PORTS;
    print "$count\n";
    exit 0;
}

# ----------------------------------------------------------------------------------------- replay

# What a replay port shows in list: its file, where it is and how it is doing.
sub replay_fields {
    my ($port, $holder, $stats) = @_;
    my ($interface) = map { /^(\d+):(\d+)$/ && $2 == $port ? $1 : () } split /,/, $holder->{map} // '';
    return (file => $holder->{file}, interface => num($interface), how => $holder->{how},
        speed => num($holder->{speed}), state => $stats->{state} // 'playing',
        position_seconds => num($stats->{position_seconds} // 0), sent_packets => num($stats->{sent_packets} // 0),
        sent_bytes => num($stats->{sent_bytes} // 0), remaining_packets => num($stats->{remaining_packets}),
        late_ms_max => num($stats->{late_ms_max} // 0), stalled_seconds => num($stats->{stalled_seconds} // 0),
        loops => num($stats->{loops} // 0),
        capture => (length($holder->{capture} // '') ? $holder->{capture} : undef), record_error => record_error($stats));
}

# The interface a --interface or --map names: an index, a device path or a label.
sub find_interface {
    my ($rec, $what) = @_;
    my @interfaces = @{$rec->{interfaces}};
    if ($what =~ /^\d+$/) {
        return 0 + $what if $what < @interfaces;
        fail("the recording has no interface $what: it has " . scalar(@interfaces) . " (qnx-mac serial info lists them)");
    }
    my @found = grep { ($_->{name} // '') eq $what || ($_->{description} // '') eq $what } @interfaces;
    fail("the recording has no interface named $what (qnx-mac serial info lists them)") unless @found;
    fail("$what names more than one interface in the recording: give its index") if @found > 1;
    return $found[0]{index};
}

sub parse_seconds {
    my ($value, $option) = @_;
    fail("$option must be a number of seconds from the recording's start") unless $value =~ /^[0-9]*\.?[0-9]+$/;
    return 0 + $value;
}

sub cmd_replay {
    my @args = @_;
    my @command_line = @args;
    my ($file, $port, $interface, $how, $speed, $from, $to, $capture);
    my ($loop, $merge_us, @map) = (0, 1000);
    my $set_how = sub {
        my ($new) = @_;
        fail("choose one of --speed, --max and --step") if defined $how && $how ne $new;
        $how = $new;
    };
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 }
        elsif ($a eq '--port') { $port = parse_port(need_value(\@args, $a), '--port') }
        elsif ($a eq '--map') {
            my $m = need_value(\@args, $a);
            fail("--map takes <interface>=<port>, such as --map 0=3") unless $m =~ /^(.+)=([^=]+)$/;
            push @map, [$1, parse_port($2, "--map's port")];
        }
        elsif ($a eq '--interface') { $interface = need_value(\@args, $a) }
        elsif ($a eq '--speed') {
            $set_how->('speed');
            $speed = need_value(\@args, $a);
            fail("--speed must be a factor from 0.01 to 1000, such as 1 (real time) or 4")
                unless $speed =~ /^[0-9]*\.?[0-9]+$/ && $speed >= 0.01 && $speed <= 1000;
        }
        elsif ($a eq '--max') { $set_how->('max') }
        elsif ($a eq '--step') { $set_how->('step') }
        elsif ($a eq '--from') { $from = parse_seconds(need_value(\@args, $a), $a) }
        elsif ($a eq '--to') { $to = parse_seconds(need_value(\@args, $a), $a) }
        elsif ($a eq '--loop') { $loop = 1 }
        elsif ($a eq '--capture') { $capture = recording_path(need_value(\@args, $a), $a) }
        elsif ($a eq '--merge-us') { $merge_us = parse_merge(need_value(\@args, $a)) }
        elsif ($a =~ /^-/) { fail("unknown option for vm serial replay: $a") }
        elsif (defined $file) { fail("vm serial replay takes one recording") }
        else { $file = $a }
    }
    fail("usage: qnx-mac vm serial replay <file> [--port N | --map I=N ...] [--interface I] [--speed X | --max | --step] [--from S] [--to S] [--loop] [--capture FILE] [--json]")
        unless defined $file;
    fail("--map chooses the interfaces and ports: give it instead of --port and --interface")
        if @map && (defined $port || defined $interface);
    fail("--to must be after --from") if defined $to && $to <= ($from // 0);
    $how //= 'speed';
    $speed = $how eq 'speed' ? 0 + ($speed // 1) : undef;
    $from //= 0;
    $file = absolute($file);
    require_vm();
    my $rec = read_recording($file, index => 1);
    my @interfaces = @{$rec->{interfaces}};
    fail("$file has no interfaces: nothing to replay") unless @interfaces;

    # Which interface goes into which port.
    my @pairs;
    if (@map) {
        my %ports;
        for my $m (@map) {
            my $i = find_interface($rec, $m->[0]);
            fail("port $m->[1] is given twice in --map") if $ports{$m->[1]}++;
            push @pairs, [$i, $m->[1]];
        }
    } else {
        my $i;
        if (defined $interface) {
            $i = find_interface($rec, $interface);
        } elsif (@interfaces == 1) {
            $i = 0;
        } else {
            fail("$file has " . scalar(@interfaces) . " interfaces: choose one with --interface, or several with --map (qnx-mac serial info lists them)");
        }
        push @pairs, [$i, $port];
    }

    # The packets: those from the devices, of the chosen interfaces, in the chosen part, in file order.
    my %port_of = map { $_->[0] => $_ } @pairs;
    my (%bytes_of, %count_of);
    my $packets = delete($rec->{packets})->filter(sub {
        my ($seconds, $length, $if) = @_;
        return 0 unless $port_of{$if} && $seconds >= $from && (!defined $to || $seconds < $to);
        $bytes_of{$if} += $length;
        $count_of{$if}++;
        return 1;
    });
    my $count = $packets->count;
    fail("$file has no packets from the device" . ((defined $to || $from) ? " in that part" : '') . " to replay") unless $count;
    my $last = $packets->seconds($count - 1);
    my $span = defined $to ? $to - $from : $last - $from;
    # A loop's pass lasts to --to, or one average packet interval past the last packet, so that the
    # next pass's first packet doesn't go out with the last one. A part with no length can't loop in
    # time: it would send the same packets as fast as QNX reads them, which is --max.
    my $period = $span;
    if ($loop && $how eq 'speed' && !defined $to) {
        my $first = $packets->seconds(0);
        fail("--loop needs a part that lasts, and $file has " . ($count == 1 ? 'one packet' : "$count packets all at one time")
            . " from the device there: give --to to say when each pass ends, or --max to repeat it as fast as QNX reads")
            unless $count > 1 && $last > $first;
        $period = $span + ($last - $first) / ($count - 1);
    }

    chdir $serial_dir or fail("can't use $serial_dir: $!");
    my @locks;
    for my $p (@pairs) {
        my $lock;
        if (defined $p->[1]) {
            $lock = take_lock("$p->[1].lock");
            unless ($lock) {
                my $holder = read_kv("$p->[1].state") // {};
                my $what = ($holder->{mode} // '') eq 'replay' ? "a replay of $holder->{file}" : ($holder->{device} // 'something');
                fail("port $p->[1] is in use: $what" . ($holder->{pid} ? " (process $holder->{pid})" : '')
                    . "; detach it with: qnx-mac vm serial detach $p->[1]");
            }
        } else {
            for my $candidate (@PORT_ORDER) {
                next if grep { defined $_->[1] && $_->[1] == $candidate } @pairs;
                $lock = try_lock("$candidate.lock") or next;
                $p->[1] = $candidate;
                last;
            }
            fail("every serial port is in use; detach one with: qnx-mac vm serial detach <port>") unless $lock;
        }
        push @locks, $lock;
        unlink "$p->[1].state", "$p->[1].stats", "$p->[1].last";
    }
    my (%sock, @keep);
    push @keep, eval { $packets->open_file($file) } // fail($@);
    for my $p (@pairs) {
        my $s = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => "$p->[1].sock")
            or fail("can't connect to port $p->[1]'s socket ($serial_dir/$p->[1].sock): $!");
        $s->blocking(0);
        $sock{$p->[1]} = $s;
        push @keep, fileno $s;
    }
    my ($writer, %capture_if);
    if (defined $capture) {
        $writer = open_recording($capture, $merge_us, 'vm serial replay', @command_line);
        for my $p (@pairs) {
            my $i = $interfaces[$p->[0]];
            $capture_if{$p->[1]} = $writer->add_interface(name => $i->{name}, description => $i->{description}, speed => $i->{speed});
        }
        if (defined(my $error = $writer->error)) {
            unlink $capture;
            fail($error);
        }
        push @keep, fileno $writer->{fh};
    }
    my @ports = map { $_->[1] } @pairs;
    my $attached_at = iso_time();
    my $replay = { packets => $packets, port_of => { map { $_->[0] => $_->[1] } @pairs }, sock => \%sock,
        how => $how, speed => $speed, from => $from, span => $span, period => $period, loop => $loop, ports => \@ports,
        capture => \%capture_if, writer => $writer, file => $file };
    my $pid = start_helper(\@ports,
        [mode => 'replay', ports => join(',', @ports), file => $file,
            map => join(',', map { "$_->[0]:$_->[1]" } @pairs), how => $how, speed => $speed // '',
            capture => $capture // '', attached_at => $attached_at],
        [@keep, map { fileno $_ } @locks],
        sub { replay_loop($replay) });
    my @entries = map {
        my $i = $interfaces[$_->[0]];
        obj(port => $_->[1], guest_device => guest_device($_->[1]), interface => $_->[0], device => $i->{name},
            label => $i->{description}, packets => $count_of{$_->[0]} // 0, bytes => $bytes_of{$_->[0]} // 0)
    } @pairs;
    my $text = "replaying $file into " . join(', ', map { "port $_->[1] (" . guest_device($_->[1]) . ") from interface $_->[0]" } @pairs)
        . ": $count packets over " . sprintf('%.3f', $span) . "s, "
        . ($how eq 'speed' ? "at ${speed}x" : $how eq 'max' ? 'as fast as QNX reads them' : 'a step at a time (qnx-mac vm serial step ' . $ports[0] . ')')
        . ($loop ? ', in a loop' : '') . "\n";
    done(obj(ok => JSON::PP::true, ports => \@entries, mode => $how, speed => $speed,
        duration_seconds => 0 + sprintf('%.6f', $span), from_seconds => $from, to_seconds => $to, loop => bool($loop),
        packets => $count, pid => $pid, capture => $capture, file => $file, attached_at => $attached_at), $text);
}

# The replay's loop: writes each packet into its port's socket when it is due, never dropping any:
# a port whose guest doesn't read holds the replay back, which is counted as lateness and stalls.
sub replay_loop {
    my ($r) = @_;
    my $packets = $r->{packets};
    my $total = $packets->count;
    my @ports = @{$r->{ports}};
    my %sock = %{$r->{sock}};
    my ($how, $speed, $from, $span) = @$r{qw(how speed from span)};
    my %ctl = map { $_ => listen_ctl($_) } @ports;
    my (%clients, %client_buffer, %queue, @steps);
    $queue{$_} = [] for @ports;
    my $next = 0;              # the next packet to release into a queue
    my $sent_packets = 0;
    my $sent_bytes = 0;
    my $late_max = 0;
    my $stalled = 0;
    my $stall_since;
    my $loops = 0;
    my $position = $from;      # recorded seconds from the recording's start
    my $base = time;           # when the current pass started
    # With --step, each port goes at its own pace: its packets' indexes in order (packed), how many of
    # them have been released into its queue, how many it may release, where it is, and what it sent.
    my (%order, %of_port, %cursor, %allowed, %port_position, %port_packets, %port_bytes);
    if ($how eq 'step') {
        for my $i (0 .. $total - 1) {
            $order{$r->{port_of}{$packets->interface($i)}} .= pack('V', $i);
        }
        for my $port (@ports) {
            $of_port{$port} = length($order{$port} // '') / 4;
            ($cursor{$port}, $allowed{$port}, $port_position{$port}) = (0, 0, $from);
            ($port_packets{$port}, $port_bytes{$port}) = (0, 0);
        }
    }
    my $port_index = sub { my ($port, $k) = @_; return unpack('V', substr($order{$port}, 4 * $k, 4)) };
    my $step_pending = sub { return grep { $cursor{$_} < $allowed{$_} } @ports };
    my $state = $how eq 'step' ? 'waiting_for_step' : 'playing';
    my $why = 'finished';
    my $next_stats = 0;
    my $finished;
    my $record_error = '';
    # When packet <i> is due, at --speed.
    my $due = sub {
        my ($i) = @_;
        return $base + ($packets->seconds($i) - $from) / $speed;
    };
    my $write_stats = sub {
        my %extra = @_;
        for my $port (@ports) {
            write_kv("$port.stats", state => $state, position_seconds => sprintf('%.6f', $position),
                sent_packets => $sent_packets, sent_bytes => $sent_bytes, remaining_packets => $total - $next,
                late_ms_max => sprintf('%.3f', $late_max * 1000), stalled_seconds => sprintf('%.3f', $stalled),
                loops => $loops, record_error => $record_error, updated => iso_time(), %extra);
        }
    };
    # A capture that can't be written any more (a full disk) ends; the replay goes on, and says so.
    my $check_capture = sub {
        return unless $r->{writer} && !length $record_error && defined(my $error = $r->{writer}->error);
        $record_error = $error;
        print STDOUT iso_time(), " capture stopped: $error; the replay goes on\n";
        $write_stats->();
    };
    # A step is answered once its port has sent what it released.
    my $answer_steps = sub {
        @steps = grep {
            my $s = $_;
            my $port = $s->{port};
            my $answered = $cursor{$port} >= $s->{until} && !@{$queue{$port}};
            ctl_reply($s->{client}, obj(ok => JSON::PP::true, port => $port, sent_packets => $port_packets{$port} - $s->{packets0},
                sent_bytes => $port_bytes{$port} - $s->{bytes0}, position_seconds => 0 + sprintf('%.6f', $port_position{$port}),
                remaining_packets => $of_port{$port} - $cursor{$port},
                done => bool($cursor{$port} >= $of_port{$port} && !$r->{loop}))) if $answered;
            !$answered;
        } @steps;
    };
    my $read_guests = sub {
        my ($rout) = @_;
        for my $port (@ports) {
            next unless vec($rout, fileno $sock{$port}, 1);
            my $got = sysread($sock{$port}, my $data, 65536);
            if ($got) {
                $r->{capture}{$port}->packet('out', $data) if $r->{capture}{$port};
            } elsif (!defined $got && ($! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR)) {
            } else {
                return 0;
            }
        }
        return 1;
    };

    until ($quit) {
        my $now = time;
        # Release what is due into the ports' queues; a full queue (a guest not reading) holds it back.
        # With --step, each port releases what its steps allow.
        for my $port ($how eq 'step' ? @ports : ()) {
            while ($cursor{$port} < $allowed{$port}) {
                my $queued = 0;
                $queued += length $_->{data} for @{$queue{$port}};
                last if $queued >= 65536;
                my $i = $port_index->($port, $cursor{$port});
                my $data = eval { $packets->data($i) };
                unless (defined $data) {
                    $why = "$@" =~ s/\n$//r;
                    $quit = 'gone';
                    last;
                }
                push @{$queue{$port}}, { data => $data, due => $now, started => 0, seconds => $packets->seconds($i) };
                $cursor{$port}++;
                $next++;
            }
        }
        while ($how ne 'step' && $next < $total) {
            my $port = $r->{port_of}{$packets->interface($next)};
            my $queued = 0;
            $queued += length $_->{data} for @{$queue{$port}};
            last if $queued >= 65536;
            my $when;
            if ($how eq 'max') {
                $when = $now;
            } else {
                $when = $due->($next);
                last if $when > $now;
            }
            my $data = eval { $packets->data($next) };
            unless (defined $data) {
                $why = "$@" =~ s/\n$//r;
                $quit = 'gone';
                last;
            }
            push @{$queue{$port}}, { data => $data, due => $when, started => 0, seconds => $packets->seconds($next) };
            $next++;
        }
        # A loop starts the part again once the last packet has gone.
        if ($next >= $total && $r->{loop} && !grep { @{$queue{$_}} } @ports) {
            $loops++;
            $next = 0;
            $base += $r->{period} / $speed if $how eq 'speed';
            $base = $now if $how eq 'speed' && $base < $now - 1;
            if ($how eq 'step') {
                ($cursor{$_}, $allowed{$_}, $port_position{$_}) = (0, 0, $from) for @ports;
            }
            $position = $from;
            next;
        }
        if ($next >= $total && !$r->{loop} && !grep { @{$queue{$_}} } @ports) {
            $answer_steps->();
            unless ($finished) {
                $finished = 1;
                $state = $r->{writer} ? 'capturing' : 'finished';
                $write_stats->();
            }
            # With --capture, the replay goes on recording what the program writes until detach.
            last unless $r->{writer};
        }

        my ($rin, $win) = ('', '');
        for my $port (@ports) {
            vec($rin, fileno $sock{$port}, 1) = 1;
            vec($win, fileno $sock{$port}, 1) = 1 if @{$queue{$port}};
            vec($rin, fileno $ctl{$port}, 1) = 1;
        }
        vec($rin, fileno $_->[0], 1) = 1 for values %clients;
        my $timeout = 0.2;
        if ($how eq 'speed' && $next < $total) {
            # Sleep until 2 ms before the next packet is due, then wait actively.
            my $wait = $due->($next) - $now - 0.002;
            $timeout = $wait < $timeout ? ($wait > 0 ? $wait : 0) : $timeout;
        } elsif ($how ne 'step' && $next < $total) {
            $timeout = 0;
        }
        if ($r->{writer}) {
            my $d = $r->{writer}->flush_due;
            $timeout = $d if defined $d && $d < $timeout;
            $timeout = 0 if $timeout < 0;
        }
        my $n = select(my $rout = $rin, my $wout = $win, undef, $timeout);
        last if $quit;
        if ($n < 0) {
            next if $! == EINTR;
            die "select: $!\n";
        }
        $now = time;
        $r->{writer}->flush if $r->{writer};
        unless ($read_guests->($rout)) {
            $why = 'the VM went away';
            last;
        }
        my $waiting = 0;
        my $progress = 0;
        for my $port (@ports) {
            my $q = $queue{$port};
            next unless @$q;
            $waiting = 1;
            next unless vec($wout, fileno $sock{$port}, 1);
            while (@$q) {
                my $head = $q->[0];
                my $w = syswrite($sock{$port}, $head->{data});
                if (!defined $w) {
                    last if $! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR;
                    $why = 'the VM went away';
                    $quit = 'gone';
                    last;
                }
                $progress = 1;
                unless ($head->{started}) {
                    $head->{started} = 1;
                    my $late = $now - $head->{due};
                    $late_max = $late if $late > $late_max;
                    $r->{capture}{$port}->packet('in', $head->{data}) if $r->{capture}{$port};
                }
                $sent_bytes += $w;
                $port_bytes{$port} += $w if $how eq 'step';
                substr($head->{data}, 0, $w, '');
                last if length $head->{data};
                shift @$q;
                $sent_packets++;
                $position = $head->{seconds} if $head->{seconds} > $position;
                if ($how eq 'step') {
                    $port_packets{$port}++;
                    $port_position{$port} = $head->{seconds} if $head->{seconds} > $port_position{$port};
                }
            }
        }
        # A queue that can't be written to is a stall: the guest isn't reading.
        if ($waiting && !$progress) {
            $stall_since //= $now;
            $state = 'stalled' if $now - $stall_since > 0.1;
        } else {
            $stalled += $now - $stall_since if defined $stall_since;
            undef $stall_since;
            $state = $how eq 'step' && !$step_pending->() && !$waiting ? 'waiting_for_step' : 'playing' unless $finished;
        }
        $answer_steps->();

        # Step requests (and anything else) on the control sockets.
        for my $port (@ports) {
            next unless vec($rout, fileno $ctl{$port}, 1);
            if (my $c = $ctl{$port}->accept) {
                $c->blocking(0);
                $clients{fileno $c} = [$c, $port];
                $client_buffer{fileno $c} = '';
            }
        }
        for my $fd (keys %clients) {
            next unless vec($rout, $fd, 1);
            my ($c, $port) = @{$clients{$fd}};
            my ($request, $eof) = ctl_read($c, \$client_buffer{$fd});
            if ($eof) { delete $clients{$fd}; close $c; next }
            next unless defined $request;
            delete $clients{$fd};
            if ($request !~ /^step (packets|seconds) ([0-9.]+)$/) {
                ctl_reply($c, obj(ok => JSON::PP::false, error => $request eq 'reset'
                    ? "port $port is replaying a recording: there is no board to reset" : "unknown request: $request"));
                next;
            }
            my ($unit, $amount) = ($1, $2);
            if ($how ne 'step') {
                ctl_reply($c, obj(ok => JSON::PP::false, error => "port ${port}'s replay isn't stepped: start it with --step"));
                next;
            }
            if ($finished) {
                ctl_reply($c, obj(ok => JSON::PP::true, port => $port, sent_packets => 0, sent_bytes => 0,
                    position_seconds => 0 + sprintf('%.6f', $position), remaining_packets => 0, done => JSON::PP::true));
                next;
            }
            # The port's next packets: so many, or those in the next so many recorded seconds.
            my $until = $allowed{$port};
            if ($unit eq 'packets') {
                $until += int($amount);
                $until = $of_port{$port} if $until > $of_port{$port};
            } else {
                my $target = $port_position{$port} + $amount;
                $until++ while $until < $of_port{$port} && $packets->seconds($port_index->($port, $until)) <= $target;
                $port_position{$port} = $target;
                $position = $target if $target > $position;
            }
            $allowed{$port} = $until;
            push @steps, { client => $c, port => $port, until => $until, packets0 => $port_packets{$port}, bytes0 => $port_bytes{$port} };
            $state = 'playing';
        }
        $check_capture->();
        if ($now >= $next_stats) {
            $next_stats = $now + 1;
            $write_stats->();
        }
    }
    $why = 'detached' if $quit && $quit ne 'gone';
    $stalled += time - $stall_since if defined $stall_since;
    $state = 'ended';
    if ($r->{writer}) {
        $r->{writer}->event($_->number, 'recording stopped', 0) for values %{$r->{capture}};
        $r->{writer}->close;
        $check_capture->();
    }
    for my $s (@steps) {
        ctl_reply($s->{client}, obj(ok => JSON::PP::false, error => "the replay ended: $why"));
    }
    $write_stats->(ended => $why);
    my $result = encode(obj(file => $r->{file}, ports => [map { 0 + $_ } @ports], ended => $why,
        sent_packets => $sent_packets, sent_bytes => $sent_bytes, remaining_packets => $total - $next,
        late_ms_max => 0 + sprintf('%.3f', $late_max * 1000), stalled_seconds => 0 + sprintf('%.3f', $stalled),
        loops => $loops, record_error => (length $record_error ? $record_error : undef), finished_at => iso_time()));
    for my $port (@ports) {
        if (open(my $f, '>', "$port.last")) { print $f "$result\n"; close $f }
    }
    print STDOUT iso_time(), " replay into port @ports ended: $why\n";
}

sub cmd_step {
    my @args = @_;
    my ($port, $packets, $seconds);
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 }
        elsif ($a eq '--packets') {
            $packets = need_value(\@args, $a);
            fail("--packets must be a whole number from 1 to 100000") unless $packets =~ /^[1-9][0-9]*$/ && $packets <= 100000;
        }
        elsif ($a eq '--seconds') {
            $seconds = need_value(\@args, $a);
            fail("--seconds must be a number of recorded seconds above 0") unless $seconds =~ /^[0-9]*\.?[0-9]+$/ && $seconds > 0;
        }
        elsif ($a =~ /^-/) { fail("unknown option for vm serial step: $a") }
        elsif (defined $port) { fail("vm serial step takes one port") }
        else { $port = parse_port($a, 'the port') }
    }
    fail("usage: qnx-mac vm serial step <port> [--packets N | --seconds S] [--json]") unless defined $port;
    fail("choose --packets or --seconds, not both") if defined $packets && defined $seconds;
    require_vm();
    my $holder = port_holder($port) or fail("nothing is replaying on port $port: start a replay with qnx-mac vm serial replay <file> --step");
    fail("port $port is bridged to $holder->{device}, not replaying") if ($holder->{mode} // '') ne 'replay';
    my $request = defined $seconds ? "step seconds $seconds" : "step packets " . ($packets // 1);
    # A step returns once its packets are in the port, which a program that doesn't read never lets
    # happen: after 5 s of the replay being stalled, say so instead of waiting. The packets stay
    # queued and go when it reads; another step would only queue more.
    my $stalled_since;
    my $reply = ctl_request($port, $request, 60, sub {
        my $state = read_stats($port)->{state} // '';
        if ($state ne 'stalled') { undef $stalled_since; return undef }
        $stalled_since //= time;
        return undef if time - $stalled_since < 5;
        return "port ${port}'s replay is stalled: the program in QNX isn't reading " . guest_device($port)
            . ", so the step's packets can't all go in; they stay queued and go when it reads"
            . " (qnx-mac vm serial list shows the port's state). Don't step again until it reads";
    });
    fail($reply->{error} // "port ${port}'s replay gave no answer") unless $reply->{ok};
    done(obj(ok => JSON::PP::true, map { $_ => $reply->{$_} } qw(port sent_packets sent_bytes position_seconds remaining_packets done)),
        "sent $reply->{sent_packets} packets ($reply->{sent_bytes} bytes) into port $port; at "
        . sprintf('%.3f', $reply->{position_seconds}) . "s, $reply->{remaining_packets} packets left"
        . ($reply->{done} ? " (the replay is done)" : '') . "\n");
}

# ------------------------------------------------------------------------------- record and info

# qnx-mac serial record: what one or more devices send, recorded without the VM, until --duration
# or Ctrl-C (SIGINT, SIGTERM or SIGHUP), which end it normally. Nothing is written to the devices.
sub cmd_record {
    my @args = @_;
    my @command_line = @args;
    my ($output, $duration, @devices, @labels);
    my $baud = 115200;
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 }
        elsif ($a eq '--output' || $a eq '-o') { $output = recording_path(need_value(\@args, $a), $a) }
        elsif ($a eq '--baud') { $baud = need_value(\@args, $a) }
        elsif ($a eq '--duration') { $duration = need_value(\@args, $a) }
        elsif ($a eq '--label') { push @labels, need_value(\@args, $a) }
        elsif ($a =~ /^-/) { fail("unknown option for serial record: $a") }
        else { push @devices, $a }
    }
    fail("usage: qnx-mac serial record <device>... --output <file> [--baud B] [--duration S] [--label NAME]... [--json]")
        unless @devices && defined $output;
    fail("--baud must be a whole number of bits per second from $SerialDevice::MIN_BAUD to $SerialDevice::MAX_BAUD")
        unless SerialDevice::valid_baud($baud);
    fail("--duration must be a number of seconds above 0") if defined $duration && !($duration =~ /^[0-9]*\.?[0-9]+$/ && $duration > 0);
    fail("serial record takes at most 8 devices") if @devices > 8;
    fail("there are more labels than devices: --label names the devices in order") if @labels > @devices;
    my %seen;
    @devices = map { check_device($_) } @devices;
    for (@devices) { fail("$_ is given twice") if $seen{$_}++ }

    mkdir $home, 0700;
    mkdir "$home/serial", 0700;
    mkdir $devices_dir, 0700;
    my (@locks, @d);
    for my $device (@devices) {
        my $lock = take_lock(device_lock_file($device)) or fail("$device is already in use by " . device_holder($device));
        note_lock($lock, mode => 'record', pid => $$);
        push @locks, $lock;
    }
    for my $i (0 .. $#devices) {
        my $fh = eval { SerialDevice::open_device($devices[$i], $baud) } or fail($@);
        push @d, { device => $devices[$i], label => $labels[$i], fh => $fh, reopens => 0, dropped => 0, next_reopen => 0 };
    }
    my $writer = open_recording($output, 1000, 'serial record', @command_line);
    $_->{rec} = $writer->add_interface(name => $_->{device}, description => $_->{label}, speed => $baud) for @d;

    my $stop;
    $SIG{$_} = sub { $stop = 'signal' } for qw(INT TERM HUP);
    $SIG{PIPE} = 'IGNORE';
    my $begin = time;
    unless ($json) {
        print STDERR "qnx-mac: recording ", join(', ', map { $_->{device} } @d), " at $baud baud to $output; ",
            (defined $duration ? "for ${duration}s, or until " : 'until '), "Ctrl-C\n";
    }
    until ($stop) {
        my $now = time;
        if (defined $duration && $now - $begin >= $duration) { $stop = 'duration'; last }
        my $rin = '';
        vec($rin, fileno $_->{fh}, 1) = 1 for grep { $_->{fh} } @d;
        my $timeout = 0.2;
        $timeout = $begin + $duration - $now if defined $duration && $begin + $duration - $now < $timeout;
        my $n = select(my $rout = $rin, undef, undef, $timeout > 0 ? $timeout : 0);
        last if $stop;
        if ($n < 0) { next if $! == EINTR; fail("select: $!") }
        for my $x (@d) {
            if ($x->{fh} && vec($rout, fileno $x->{fh}, 1)) {
                my $got = sysread($x->{fh}, my $data, 4096);
                if ($got) {
                    $x->{rec}->packet('in', $data);
                } elsif (!defined $got && ($! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR)) {
                } else {
                    close $x->{fh};
                    undef $x->{fh};
                    $x->{rec}->event('device gone', 0);
                    print STDERR "qnx-mac: $x->{device} has gone; recording it again when it is back\n" unless $json;
                }
            }
            if (!$x->{fh} && time >= $x->{next_reopen}) {
                $x->{next_reopen} = time + 0.2;
                if (-e $x->{device} && (my $fh = eval { SerialDevice::open_device($x->{device}, $baud) })) {
                    $x->{fh} = $fh;
                    $x->{reopens}++;
                    $x->{rec}->event('device back', 0);
                    print STDERR "qnx-mac: $x->{device} is back\n" unless $json;
                }
            }
        }
    }
    my $seconds = sprintf('%.1f', time - $begin);
    for my $x (@d) {
        close $x->{fh} if $x->{fh};
        $writer->event($x->{rec}->number, 'recording stopped', 0);
    }
    $writer->close;
    my @interfaces = map {
        my $st = $_->{rec}->stats;
        obj(index => $_->{rec}->number, device => $_->{device}, label => $_->{label}, baud => 0 + $baud,
            packets => $st->{in_packets}, bytes => $st->{in_bytes}, reopens => $_->{reopens});
    } @d;
    my $text = "recorded ${seconds}s to $output:\n" . join('', map {
        my %e = @$_; "  $e{device}: $e{bytes} bytes in $e{packets} packets" . ($e{reopens} ? ", unplugged $e{reopens} times" : '') . "\n";
    } @interfaces);
    done(obj(ok => JSON::PP::true, output => $output, seconds => 0 + $seconds, stopped_by => $stop,
        error => $writer->error, interfaces => \@interfaces), $text);
}

# Reads a recording's sections, interfaces and events, and adds up its packets without keeping them,
# since a recording can last hours. With index => 1 it also keeps an index of the packets from the
# devices (SerialBridge::Packets: 22 bytes each), for a replay that reads their bytes from the file as
# it plays them. Times are in seconds from the recording's start, its first timestamped block.
# Usage: read_recording(<path>, [index => 1]) -> hash
sub read_recording {
    my ($path, %o) = @_;
    my $r = eval { Pcapng::Reader->open($path, offsets => 1) } or fail($@);
    my (@sections, @events, %count, $start, $end);
    my $packets = SerialBridge::Packets->new;
    while (my $b = $r->next_block) {
        my $type = $b->{type};
        if ($type eq 'section') {
            push @sections, $b;
            next;
        }
        next unless $type eq 'packet' || $type eq 'event';
        my $t = $b->{t};
        $start = $t if !defined $start || $t < $start;
        $end = $t if !defined $end || $t > $end;
        if ($type eq 'event') {
            push @events, $b;
            next;
        }
        my $direction = $b->{direction} // 'in';
        my $c = $count{$b->{if}} //= { in_packets => 0, in_bytes => 0, out_packets => 0, out_bytes => 0 };
        $c->{"${direction}_packets"}++;
        $c->{"${direction}_bytes"} += $b->{length};
        # The earliest and latest, whatever order the blocks are in.
        $c->{first} = $t if !defined $c->{first} || $t < $c->{first};
        $c->{last} = $t if !defined $c->{last} || $t > $c->{last};
        $packets->add($t, $b->{offset}, $b->{length}, $b->{if}) if $o{index} && $direction eq 'in';
    }
    $r->close;
    my $seconds = sub { return defined $_[0] ? ($_[0] - $start) / 1e9 : undef };
    $_->{seconds} = $seconds->($_->{t}) for @events;
    for my $c (values %count) {
        $c->{first_seconds} = $seconds->($c->{first});
        $c->{last_seconds} = $seconds->($c->{last});
    }
    $packets->{start} = $start;
    return { sections => \@sections, interfaces => $r->interfaces, events => \@events, count => \%count,
        start_ns => $start, duration_seconds => (defined $start ? $seconds->($end) : 0), packets => $packets,
        unknown_blocks => $r->unknown_blocks, corrupt_blocks => $r->corrupt_blocks, truncated => $r->truncated };
}

sub cmd_info {
    my @args = @_;
    my $file;
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 }
        elsif ($a =~ /^-/) { fail("unknown option for serial info: $a") }
        elsif (defined $file) { fail("serial info takes one file") }
        else { $file = $a }
    }
    fail("usage: qnx-mac serial info <file> [--json]") unless defined $file;
    $file = absolute($file);
    my $rec = read_recording($file);
    my @interfaces;
    for my $i (@{$rec->{interfaces}}) {
        my $c = $rec->{count}{$i->{index}} // {};
        push @interfaces, obj(index => $i->{index}, device => $i->{name}, label => $i->{description},
            baud => num($i->{speed}), link_type => $i->{linktype},
            packets_from_device => $c->{in_packets} // 0, bytes_from_device => $c->{in_bytes} // 0,
            packets_to_device => $c->{out_packets} // 0, bytes_to_device => $c->{out_bytes} // 0,
            first_seconds => (defined $c->{first_seconds} ? 0 + sprintf('%.6f', $c->{first_seconds}) : undef),
            last_seconds => (defined $c->{last_seconds} ? 0 + sprintf('%.6f', $c->{last_seconds}) : undef));
    }
    my $last = $rec->{duration_seconds};
    my @events = map { obj(interface => $_->{if}, seconds => 0 + sprintf('%.6f', $_->{seconds}),
        event => $_->{comment}, dropped => num($_->{dropped})) } @{$rec->{events}};
    my $section = $rec->{sections}[0] // {};
    my $start;
    if (defined(my $ns = $rec->{start_ns})) {
        use integer;
        $start = strftime('%Y-%m-%dT%H:%M:%S', gmtime($ns / 1_000_000_000)) . sprintf('.%03dZ', ($ns / 1_000_000) % 1000);
    }
    my $text = "$file" . ($rec->{truncated} ? " (cut off: read up to its last whole block)" : '') . "\n"
        . (defined $start ? sprintf("  from %s, %.3fs\n", $start, $last // 0) : "  no packets\n")
        . (defined $section->{comment} ? "  recorded by: $section->{comment}\n" : '')
        . join('', map { my %e = @$_; sprintf("  interface %d: %s%s%s: %d bytes in %d packets from the device, %d bytes in %d to it\n",
            $e{index}, $e{device} // '(no name)', defined $e{label} ? " ($e{label})" : '', defined $e{baud} ? " at $e{baud} baud" : '',
            $e{bytes_from_device}, $e{packets_from_device}, $e{bytes_to_device}, $e{packets_to_device}) } @interfaces)
        . join('', map { my %e = @$_; sprintf("  %.3fs interface %d: %s\n", $e{seconds}, $e{interface}, $e{event} // '') } @events)
        . ($rec->{unknown_blocks} ? "  $rec->{unknown_blocks} blocks of other kinds, skipped\n" : '')
        . ($rec->{corrupt_blocks} ? "  $rec->{corrupt_blocks} damaged blocks (too short for what they say they hold), skipped\n" : '');
    done(obj(ok => JSON::PP::true, file => $file, start => $start, duration_seconds => 0 + sprintf('%.6f', $last // 0),
        recorded_by => $section->{comment}, application => $section->{userappl}, sections => scalar @{$rec->{sections}},
        interfaces => \@interfaces, events => \@events, unknown_blocks => $rec->{unknown_blocks},
        truncated => bool($rec->{truncated}), corrupt_blocks => $rec->{corrupt_blocks}), $text);
}

# The packets a replay plays, in file order: for each, its time, where its bytes are in the file, how
# many there are and its interface, packed in 22 bytes. data() reads a packet's bytes from the file.
package SerialBridge::Packets;

use constant { ENTRY => 'q<Q<Vv', SIZE => 22 };

sub new { return bless { index => '', count => 0, start => 0 }, $_[0] }
sub add {
    my ($self, $t, $offset, $length, $if) = @_;
    $self->{index} .= pack(ENTRY, $t, $offset, $length, $if);
    $self->{count}++;
}
sub count { return $_[0]{count} }
# A packet's time (nanoseconds since the epoch), offset, length and interface.
sub entry { my ($self, $i) = @_; return unpack(ENTRY, substr($self->{index}, $i * SIZE, SIZE)) }
sub seconds { my ($self, $i) = @_; return (($self->entry($i))[0] - $self->{start}) / 1e9 }
sub interface { my ($self, $i) = @_; return ($self->entry($i))[3] }
# Opens the recording for data(); its descriptor is kept by the helper.
sub open_file {
    my ($self, $path) = @_;
    sysopen($self->{fh}, $path, Fcntl::O_RDONLY()) or die "can't read $path: $!\n";
    $self->{path} = $path;
    return fileno $self->{fh};
}
# A packet's bytes, read from the file. Dies with a message if they can't be.
sub data {
    my ($self, $i) = @_;
    my (undef, $offset, $length) = $self->entry($i);
    my $data = '';
    sysseek($self->{fh}, $offset, 0) or die "can't read $self->{path}: $!\n";
    while (length $data < $length) {
        my $got = sysread($self->{fh}, $data, $length - length $data, length $data);
        die "can't read $self->{path}: " . (defined $got ? "it is shorter than it was" : "$!") . "\n" unless $got;
    }
    return $data;
}
# The packets for which a test is true, as a new index. The test gets a packet's seconds from the
# start, length and interface. Usage: $p->filter(sub { my ($seconds, $length, $if) = @_; ... })
sub filter {
    my ($self, $keep) = @_;
    my $out = (ref $self)->new;
    $out->{start} = $self->{start};
    my $start = $self->{start};
    my $index = \$self->{index};
    for (my $at = 0; $at < length $$index; $at += SIZE) {
        my $entry = substr($$index, $at, SIZE);
        my ($t, undef, $length, $if) = unpack(ENTRY, $entry);
        next unless $keep->(($t - $start) / 1e9, $length, $if);
        $out->{index} .= $entry;
        $out->{count}++;
    }
    return $out;
}

package main;

my %commands = (list => \&cmd_list, attach => \&cmd_attach, detach => \&cmd_detach, reset => \&cmd_reset,
    'stop-all' => \&cmd_stop_all, count => \&cmd_count, record => \&cmd_record, info => \&cmd_info,
    replay => \&cmd_replay, step => \&cmd_step);
my $command = shift @ARGV // '';
$json = 1 if grep { $_ eq '--json' } @ARGV;
my $run = $commands{$command} or fail("unknown vm serial command: $command (try qnx-mac help)");
$run->(@ARGV);
