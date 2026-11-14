#!/usr/bin/perl
# qnx-mac's port forwards: the commands under `qnx-mac vm forward`, which open a TCP port on the Mac
# that leads to a port on QNX in the persistent VM. QEMU does the forwarding itself (its user
# network's hostfwd rules), so there is no process to supervise: a rule lives exactly as long as
# QEMU. This script keeps the list of forwards the user asked for, and adds and removes QEMU's rules
# through the VM's QMP socket. bin/qnx-mac runs it with the VM's directory and state in the
# environment. Only modules that come with macOS's Perl. See docs/design/forward.md.
#
# Usage: vm-forward.pl add [--json] [--host-port <port>] <guest port>
#        vm-forward.pl list [--json]
#        vm-forward.pl rm [--json] <host port>... | --all
#        vm-forward.pl apply            (vm start: adds every saved forward; prints a JSON array)
#        vm-forward.pl status [--json]  (vm status: the forwards as a JSON array, or a line of text)
#
# Files, in $QNX_MAC_HOME/vm/persistent:
#   forwards        the saved list, one forward per line of key=value words, replaced atomically
#   forwards.lock   flocked while the list or QEMU's rules change
#   control/        mode 700, made by each vm start: QEMU's QMP socket (qmp.sock), qmp.lock (flocked
#                   by the one client QMP serves at a time), and forwards.failed (why the last
#                   vm start couldn't add a forward)
use strict;
use warnings;
use FindBin;
use lib $FindBin::RealBin;
use B ();
use Errno qw(EADDRINUSE EACCES EINTR);
use Fcntl qw(:flock O_RDWR O_CREAT);
use IO::Select;
use IO::Socket::INET;
use IO::Socket::UNIX;
use JSON::PP ();
use Socket qw(SOCK_STREAM);
use Time::HiRes qw(time sleep);
use RunResult qw(json_string);

my $vm_dir = $ENV{QNX_MAC_FORWARD_VM_DIR} or die "vm-forward.pl: run it through qnx-mac\n";
# The VM's state as bin/qnx-mac's vm_health_quick gives it: stopped, starting, running or stopping.
my $vm_state = $ENV{QNX_MAC_FORWARD_VM} // 'stopped';
# bin/qnx-mac, whose vm_ssh asks QNX who listens on a port.
my $qnx_mac = $ENV{QNX_MAC_FORWARD_QNX_MAC};
# The process id of the VM's QEMU, whose own listening sockets aren't someone else's.
my $qemu_pid = $ENV{QNX_MAC_FORWARD_QEMU_PID} // '';
# The VM's SSH port: QEMU's rule for it is the VM's own, not a forward.
my $ssh_port = $ENV{QNX_MAC_FORWARD_SSH_PORT} // '';
my $list_file = 'forwards';
my $control = 'control';
my $qmp_socket = "$control/qmp.sock";
my $failed_file = "$control/forwards.failed";
my $netdev = 'net0';
# Where a forward listens on the Mac. QNX in the VM has no default route, so it can't answer a
# connection from any other address (QEMU passes the client's address on, except loopback's, which
# it shows as 10.0.2.2): a forward reachable from the network would never work.
my $mac_address = '127.0.0.1';
# QEMU's user network gives the guest this address; forwards lead to it.
my $guest_ip = '10.0.2.15';
my $json = 0;
my @warnings;

# Socket paths are relative to the VM's directory: macOS limits a socket's path to 104 bytes, and
# QNX_MAC_HOME can be longer.
# No directory yet: no VM was ever started here, and no forward saved.
my $no_dir = !chdir $vm_dir;

# ------------------------------------------------------------------------------------------- JSON

# An object whose keys keep their order: obj(key => value, ...).
sub obj { return bless [@_], 'VmForward::Object' }
sub bool { return $_[0] ? JSON::PP::true : JSON::PP::false }

sub encode {
    my ($v) = @_;
    return 'null' unless defined $v;
    if (ref $v eq 'VmForward::Object') {
        my @pairs = @$v;
        my @out;
        while (my ($k, $value) = splice(@pairs, 0, 2)) {
            push @out, json_string("$k") . ':' . encode($value);
        }
        return '{' . join(',', @out) . '}';
    }
    return '[' . join(',', map { encode($_) } @$v) . ']' if ref $v eq 'ARRAY';
    return $v ? 'true' : 'false' if JSON::PP::is_bool($v);
    # A value Perl holds as a number is one; a string read from a file or a command stays a string.
    my $flags = B::svref_2object(\$v)->FLAGS;
    return 0 + $v if ($flags & (B::SVf_IOK() | B::SVf_NOK())) && $v =~ /^-?(?:0|[1-9][0-9]*)$/;
    return json_string($v);
}

sub say_warning {
    my ($message) = @_;
    push @warnings, $message;
    print STDERR "qnx-mac: $message\n" unless $json;
}

# Prints a command's result, JSON with --json or else the text, and exits 0.
sub done {
    my ($result, $text) = @_;
    if ($json) {
        print encode($result), "\n";
    } elsif (defined $text && length $text) {
        print $text;
    }
    exit 0;
}

# Reports a failure as {"ok": false, "error": ...} or on standard error, and exits with <status>:
# 1 when the work couldn't be done, 2 for a usage error. Usage: fail(<message>, [<status>], [extra pairs])
sub fail {
    my ($message, $status, @extra) = @_;
    chomp $message;
    if ($json) {
        print encode(obj(ok => JSON::PP::false, error => $message, @extra)), "\n";
    } else {
        print STDERR "qnx-mac: $message\n";
    }
    exit($status // 1);
}

sub usage_error { fail($_[0], 2) }

# ------------------------------------------------------------------------------------- the list

# The saved forwards, in the order they were added: hashes of proto, address, host_port, guest_port
# and created. A line that isn't one is skipped.
sub read_list {
    my @list;
    return @list if $no_dir;
    open(my $f, '<', $list_file) or return @list;
    while (my $line = <$f>) {
        my %kv = map { /^([a-z_]+)=(.*)$/ ? ($1 => $2) : () } split ' ', $line;
        next unless ($kv{proto} // '') eq 'tcp' && ($kv{address} // '') eq $mac_address
            && ($kv{host_port} // '') =~ /^[1-9][0-9]{0,4}$/ && $kv{host_port} <= 65535
            && ($kv{guest_port} // '') =~ /^[1-9][0-9]{0,4}$/ && $kv{guest_port} <= 65535;
        $kv{$_} = 0 + $kv{$_} for qw(host_port guest_port);
        $kv{created} = ($kv{created} // '') =~ /^[0-9]+$/ ? 0 + $kv{created} : 0;
        push @list, \%kv;
    }
    close $f;
    return @list;
}

sub write_list {
    my @list = @_;
    my $tmp = "$list_file.$$.tmp";
    open(my $f, '>', $tmp) or fail("can't write $vm_dir/$list_file: $!");
    for my $fw (@list) {
        printf $f "proto=%s address=%s host_port=%d guest_port=%d created=%d\n",
            $fw->{proto}, $fw->{address}, $fw->{host_port}, $fw->{guest_port}, $fw->{created};
    }
    close $f or fail("can't write $vm_dir/$list_file: $!");
    chmod 0600, $tmp;
    rename($tmp, $list_file) or fail("can't write $vm_dir/$list_file: $!");
}

# Takes a lock file, waiting up to <seconds> for whoever holds it. Returns the handle, or undef.
sub take_lock {
    my ($file, $seconds) = @_;
    sysopen(my $f, $file, O_RDWR | O_CREAT, 0600) or return undef;
    my $end = time + $seconds;
    until (flock($f, LOCK_EX | LOCK_NB)) {
        return undef if time >= $end;
        sleep 0.05;
    }
    return $f;
}

sub lock_list {
    fail("can't use $vm_dir: $!") if $no_dir;
    my $lock = take_lock('forwards.lock', 20)
        or fail('another qnx-mac vm forward is still changing the forwards; try again');
    return $lock;
}

# Why the last vm start couldn't add each forward, by host port.
sub read_failed {
    my %failed;
    open(my $f, '<', $failed_file) or return \%failed;
    while (my $line = <$f>) {
        chomp $line;
        $failed{$1} = $2 if $line =~ /^([0-9]+) (.*)$/;
    }
    close $f;
    return \%failed;
}

sub write_failed {
    my ($failed) = @_;
    return unless -d $control;
    my $tmp = "$failed_file.$$.tmp";
    open(my $f, '>', $tmp) or return;
    for my $port (sort { $a <=> $b } keys %$failed) {
        (my $why = $failed->{$port}) =~ s/[\r\n]+/ /g;
        print $f "$port $why\n";
    }
    close $f;
    rename $tmp, $failed_file;
}

# --------------------------------------------------------------------------------------- QMP

# A QMP session: the socket, its lock, and what has been read but not yet used.
sub qmp_read_line {
    my ($q) = @_;
    my $end = time + 5;
    while (1) {
        if ($q->{buffer} =~ s/^([^\n]*)\n//) {
            my $line = $1;
            $line =~ s/\r$//;
            return $line;
        }
        my $left = $end - time;
        die "QEMU's control socket didn't answer within 5 seconds\n" if $left <= 0;
        my @ready = IO::Select->new($q->{socket})->can_read($left);
        next unless @ready;
        my $got = sysread($q->{socket}, my $data, 65536);
        next if !defined $got && $! == EINTR;
        die "QEMU closed its control socket\n" unless $got;
        $q->{buffer} .= $data;
    }
}

# Reads QMP messages until a command's answer, skipping events. Returns the decoded "return" value,
# or dies with QMP's error.
sub qmp_answer {
    my ($q) = @_;
    while (1) {
        my $line = qmp_read_line($q);
        my $message = eval { JSON::PP->new->decode($line) };
        next unless ref $message eq 'HASH';
        return $message->{return} if exists $message->{return};
        if (ref $message->{error} eq 'HASH') {
            die "QEMU refused: " . ($message->{error}{desc} // 'an unknown error') . "\n";
        }
    }
}

sub qmp_execute {
    my ($q, $command, $arguments) = @_;
    my $request = { execute => $command, defined $arguments ? (arguments => $arguments) : () };
    my $text = JSON::PP->new->canonical->encode($request) . "\n";
    my $written = syswrite($q->{socket}, $text);
    die "couldn't write to QEMU's control socket: $!\n" unless defined $written && $written == length $text;
    return qmp_answer($q);
}

# Connects to QEMU's QMP socket. Returns the session, or undef with the reason in $@: "absent" when
# the VM has no socket (stopped, or started by an older qnx-mac), else what went wrong.
sub qmp_open {
    unless (-S $qmp_socket) {
        $@ = 'absent';
        return undef;
    }
    my $lock = take_lock("$control/qmp.lock", 10);
    unless ($lock) {
        $@ = "another qnx-mac command is still talking to QEMU; try again";
        return undef;
    }
    my $socket = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $qmp_socket);
    unless ($socket) {
        $@ = "can't connect to QEMU's control socket: $!";
        return undef;
    }
    my $q = { socket => $socket, lock => $lock, buffer => '' };
    my $ok = eval {
        my $greeting = qmp_read_line($q);
        die "QEMU's control socket didn't greet as QMP does\n" unless $greeting =~ /"QMP"/;
        qmp_execute($q, 'qmp_capabilities');
        1;
    };
    unless ($ok) {
        chomp(my $why = $@);
        $why .= ' (is another program connected to it?)' if $why =~ /didn't answer/;
        $@ = $why;
        return undef;
    }
    return $q;
}

# Runs one monitor command (HMP) through QMP and returns its text, without the trailing newline.
sub hmp {
    my ($q, $command) = @_;
    my $text = qmp_execute($q, 'human-monitor-command', { 'command-line' => $command }) // '';
    $text =~ s/\s+$//;
    return $text;
}

# QEMU's forwarding rules, from "info usernet": hashes of proto, address, host_port, guest_address
# and guest_port. The VM's own SSH rule is left out.
sub qemu_rules {
    my ($q) = @_;
    my @rules;
    for my $line (split /\r?\n/, hmp($q, 'info usernet')) {
        next unless $line =~ /^\s*(TCP|UDP)\[HOST_FORWARD\]\s+-?[0-9]+\s+(\S+)\s+([0-9]+)\s+(\S+)\s+([0-9]+)/;
        my %rule = (proto => lc $1, address => ($2 eq '*' ? '0.0.0.0' : $2), host_port => 0 + $3,
            guest_address => $4, guest_port => 0 + $5);
        next if $rule{proto} eq 'tcp' && $rule{guest_port} == 22 && length $ssh_port && $rule{host_port} == $ssh_port;
        push @rules, \%rule;
    }
    return @rules;
}

sub rule_spec {
    my ($fw) = @_;
    return "tcp:$fw->{address}:$fw->{host_port}-:$fw->{guest_port}";
}

# Adds a rule to QEMU. Returns undef, or QEMU's message when it couldn't: any text from hostfwd_add
# is a failure, since it says nothing when it works.
sub qemu_add {
    my ($q, $fw) = @_;
    my $text = hmp($q, "hostfwd_add $netdev " . rule_spec($fw));
    return length $text ? $text : undef;
}

sub qemu_remove {
    my ($q, $fw) = @_;
    my $text = hmp($q, "hostfwd_remove $netdev tcp:$fw->{address}:$fw->{host_port}");
    return $text =~ /removed$/ ? 1 : 0;
}

# The VM's QMP session when its QEMU is alive and has one. Without one, says why when it matters:
# a VM started by an older qnx-mac. Returns undef if the forwards can't be applied now.
sub vm_session {
    return undef unless $vm_state eq 'running' || $vm_state eq 'starting';
    my $q = qmp_open();
    return $q if $q;
    if ($@ eq 'absent') {
        say_warning('this VM was started by an older qnx-mac, which gave QEMU no control socket; restart it to apply '
            . 'forwards: qnx-mac vm stop && qnx-mac vm start') if $vm_state eq 'running';
        return undef;
    }
    fail("couldn't reach the VM's QEMU: $@");
}

# ------------------------------------------------------------------------------------ the Mac side

# Listening TCP sockets on a port that lsof can see (this user's processes): hashes of pid, command
# and address ("*" for any, "[::1]" and so on).
sub listeners {
    my ($port) = @_;
    my @found;
    open(my $lsof, '-|', 'lsof', '-nP', "-iTCP:$port", '-sTCP:LISTEN', '-Fpcn') or return @found;
    my ($pid, $command);
    while (my $line = <$lsof>) {
        chomp $line;
        if ($line =~ /^p([0-9]+)$/) { $pid = 0 + $1 }
        elsif ($line =~ /^c(.*)$/) { $command = $1 }
        elsif ($line =~ /^n(.*):([0-9]+)$/ && $2 == $port) {
            push @found, { pid => $pid, command => $command // '', address => $1 };
        }
    }
    close $lsof;
    return @found;
}

# Why a forward can't listen on <address>:<port> on the Mac, or undef if it can. Sets $holder to
# the process that has the port, when lsof names one. A listener of the VM's own QEMU isn't in the
# way: it is a forward of this VM. Usage: port_problem(<address>, <port>, \$holder)
sub port_problem {
    my ($address, $port, $holder) = @_;
    $$holder = undef;
    return "port $port on the Mac is the VM's SSH port" if length $ssh_port && $port == $ssh_port;
    # Who else listens where connections to the forward would go: the same address, or any address.
    my @in_the_way = grep {
        my $a = $_->{address};
        ($qemu_pid eq '' || $_->{pid} != $qemu_pid)
            && ($a eq $address || $a eq '*' || $a eq '[::]')
    } listeners($port);
    if (@in_the_way) {
        my $h = $in_the_way[0];
        $$holder = obj(pid => 0 + $h->{pid}, command => $h->{command});
        return "port $port on the Mac is in use by $h->{command} (process $h->{pid}, listening on $h->{address}:$port)";
    }
    # As QEMU binds: SO_REUSEADDR, so that connections still closing don't keep a port.
    my $s = IO::Socket::INET->new(Proto => 'tcp', LocalAddr => $address, LocalPort => $port, ReuseAddr => 1, Listen => 1);
    if ($s) {
        close $s;
        return undef;
    }
    my $errno = 0 + $!;
    return "port $port on the Mac is in use by another user's process" if $errno == EADDRINUSE;
    return "macOS doesn't let an ordinary user listen on ports below 1024 at $address" if $errno == EACCES && $port < 1024;
    return "can't listen on $address:$port: $!";
}

# A free port on <address>, for a forward that asked for any.
sub free_port {
    my ($address) = @_;
    my $s = IO::Socket::INET->new(Proto => 'tcp', LocalAddr => $address, LocalPort => 0, ReuseAddr => 1, Listen => 1)
        or return undef;
    my $port = $s->sockport;
    close $s;
    return $port;
}

# ----------------------------------------------------------------------------------- the QNX side

# Where QNX listens on TCP <port>: "0.0.0.0" (any address, or the VM's own), "127.0.0.1" (loopback
# only), another address, or undef when nothing does. Dies if QNX couldn't be asked.
sub guest_listener {
    my ($port) = @_;
    die "qnx-mac isn't known\n" unless $qnx_mac;
    open(my $ssh, '-|', '/bin/bash', '-c', 'source "$1" && vm_ssh "$2" </dev/null 2>/dev/null', 'qnx-mac', $qnx_mac,
        'netstat -an -f inet') or die "can't run ssh: $!\n";
    local $/;
    my $text = <$ssh> // '';
    close $ssh;
    die "netstat on QNX failed\n" if $? != 0;
    my @addresses;
    for my $line (split /\n/, $text) {
        # tcp  0  0  *.8080  *.*  LISTEN, with the address and port joined by a dot.
        next unless $line =~ /^tcp4?\s+[0-9]+\s+[0-9]+\s+(\S+)\.([0-9]+)\s+\S+\s+LISTEN/ && $2 == $port;
        push @addresses, $1;
    }
    return undef unless @addresses;
    return '0.0.0.0' if grep { $_ eq '*' || $_ eq '0.0.0.0' || $_ eq $guest_ip } @addresses;
    return $addresses[0];
}

# ---------------------------------------------------------------------------------------- results

sub url_of {
    my ($fw) = @_;
    return "http://$fw->{address}:$fw->{host_port}/";
}

sub entry {
    my ($fw, $state, $error) = @_;
    return obj(proto => $fw->{proto}, address => $fw->{address}, host_port => 0 + $fw->{host_port},
        guest_port => 0 + $fw->{guest_port}, state => $state, url => url_of($fw), error => $error);
}

sub same_rule {
    my ($fw, $rule) = @_;
    return $rule->{proto} eq $fw->{proto} && $rule->{host_port} == $fw->{host_port}
        && $rule->{address} eq $fw->{address} && $rule->{guest_port} == $fw->{guest_port};
}

# Each saved forward's entry, and QEMU's rules that aren't saved ones, with a QMP session or without.
sub states {
    my ($q, @list) = @_;
    my (@entries, @extra);
    if ($q) {
        my @rules = qemu_rules($q);
        my $failed = read_failed();
        for my $fw (@list) {
            if (grep { same_rule($fw, $_) } @rules) {
                push @entries, entry($fw, 'active', undef);
            } else {
                push @entries, entry($fw, 'failed', $failed->{$fw->{host_port}}
                    // 'QEMU doesn\'t have this forward (an add or a vm start was interrupted); add it again');
            }
        }
        for my $rule (@rules) {
            next if grep { same_rule($_, $rule) } @list;
            push @extra, obj(proto => $rule->{proto}, address => $rule->{address}, host_port => $rule->{host_port},
                guest_port => $rule->{guest_port});
        }
    } else {
        push @entries, entry($_, 'waiting', undef) for @list;
    }
    return (\@entries, \@extra);
}

sub describe {
    my ($e) = @_;
    my %e = @$e;
    return "$e{address}:$e{host_port} on the Mac to port $e{guest_port} on QNX";
}

# ---------------------------------------------------------------------------------------- arguments

sub parse_port {
    my ($value, $what, $low) = @_;
    usage_error("$what must be a port number from $low to 65535")
        unless defined $value && $value =~ /^[0-9]{1,5}$/ && $value >= $low && $value <= 65535;
    return 0 + $value;
}

# --------------------------------------------------------------------------------------- commands

sub cmd_add {
    my @args = @_;
    my ($guest_port, $host_port, $address) = (undef, undef, $mac_address);
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 }
        elsif ($a eq '--host-port') { $host_port = parse_port(shift @args, '--host-port', 0) }
        elsif ($a eq '--address') {
            usage_error('a forward always listens on 127.0.0.1: QNX in qnx-mac\'s VM has no route back to other '
                . 'addresses, so connections from them are never answered (docs/design/forward.md)');
        }
        elsif ($a =~ /^-/) { usage_error("unknown option for vm forward add: $a") }
        elsif (defined $guest_port) { usage_error("vm forward add takes one guest port; $a is one too many") }
        else { $guest_port = parse_port($a, 'the guest port', 1) }
    }
    usage_error('usage: qnx-mac vm forward add [--json] [--host-port <port>] <guest port>')
        unless defined $guest_port;
    my $lock = lock_list();
    my @list = read_list();
    my $q = vm_session();
    my @rules = $q ? qemu_rules($q) : ();

    # The same forward again: nothing to add, only to make sure QEMU has it. Without --host-port, a
    # guest port from 1024 up means the same port on the Mac, and one below means any port.
    my ($existing) = grep {
        $_->{address} eq $address && $_->{guest_port} == $guest_port
            && (defined $host_port ? $host_port != 0 && $_->{host_port} == $host_port
                : $guest_port < 1024 || $_->{host_port} == $guest_port)
    } @list;
    my $fw;
    if ($existing) {
        $fw = $existing;
    } else {
        my $wanted = $host_port // ($guest_port >= 1024 ? $guest_port : 0);
        if ($wanted) {
            my ($taken) = grep { $_->{host_port} == $wanted } @list;
            fail("port $wanted on the Mac is already forwarded, to port $taken->{guest_port} on QNX; "
                . 'choose another with --host-port, or remove that one: qnx-mac vm forward rm ' . $wanted) if $taken;
        }
        $fw = { proto => 'tcp', address => $address, host_port => $wanted, guest_port => $guest_port, created => time };
        $fw->{created} = int $fw->{created};
    }
    my $active = grep { same_rule($fw, $_) } @rules;
    my $adopted = 0;
    if ($fw->{host_port} && !$active) {
        if (my ($other) = grep { $_->{host_port} == $fw->{host_port} } @rules) {
            fail("QEMU already forwards port $fw->{host_port} on the Mac, to port $other->{guest_port} on QNX, but "
                . "qnx-mac doesn't have it saved; remove it first: qnx-mac vm forward rm $fw->{host_port}");
        }
        my $holder;
        my $problem = port_problem($fw->{address}, $fw->{host_port}, \$holder);
        if ($problem) {
            $problem .= '; choose another port with --host-port';
            fail("can't forward $fw->{address}:$fw->{host_port} to port $guest_port on QNX: $problem", 1,
                holder => $holder);
        }
    }
    if ($q && !$active) {
        my @before = @rules;
        if (my $why = qemu_add($q, $fw)) {
            fail("QEMU couldn't forward $fw->{address}:$fw->{host_port} to port $guest_port on QNX: $why");
        }
        if (!$fw->{host_port}) {
            # QEMU chose the port: the rule that wasn't there before.
            my ($new) = grep {
                my $r = $_;
                $r->{guest_port} == $guest_port && $r->{address} eq $address && !grep { $_->{host_port} == $r->{host_port} } @before
            } qemu_rules($q);
            fail("QEMU added the forward to port $guest_port on QNX, but didn't say which port on the Mac it chose") unless $new;
            $fw->{host_port} = $new->{host_port};
        }
        $active = 1;
    } elsif ($active && !$existing) {
        $adopted = 1;    # a rule QEMU had that the list didn't: saved now
    }
    if (!$fw->{host_port}) {
        # No VM to choose the port: choose one now, which the next vm start asks QEMU for.
        $fw->{host_port} = free_port($address) or fail("couldn't find a free port on $address");
    }
    write_list(@list, $fw) unless $existing;
    if ($q) {
        my $failed = read_failed();
        if (delete $failed->{$fw->{host_port}}) { write_failed($failed) }
    }
    close $lock;

    my $listener;
    if ($q && $vm_state eq 'running') {
        $listener = eval { guest_listener($guest_port) };
        if ($@) {
            chomp(my $why = $@);
            say_warning("couldn't ask QNX what listens on port $guest_port ($why)");
        } elsif (!defined $listener) {
            say_warning("nothing listens on port $guest_port on QNX yet; the forward is ready for when something does");
        } elsif ($listener =~ /^127\./) {
            say_warning("the program on QNX listens on port $guest_port at $listener only, which a forward can't reach: "
                . 'bind it to 0.0.0.0 (INADDR_ANY) instead');
        } elsif ($listener ne '0.0.0.0') {
            say_warning("the program on QNX listens on port $guest_port at $listener only, which a forward can't reach: "
                . "bind it to 0.0.0.0 (INADDR_ANY) or $guest_ip instead");
        }
    }
    my $e = entry($fw, $active ? 'active' : 'waiting', undef);
    my $text;
    if ($existing) {
        $text = 'qnx-mac: already ' . ($active ? 'forwarding ' : 'saved: ') . describe($e) . ': ' . url_of($fw) . "\n";
    } elsif ($active) {
        $text = 'qnx-mac: forwarding ' . describe($e) . ': ' . url_of($fw) . "\n";
    } else {
        $text = 'qnx-mac: saved ' . describe($e) . ', for when the persistent VM runs (qnx-mac vm start): '
            . url_of($fw) . "\n";
    }
    done(obj(ok => JSON::PP::true, forward => $e, already => bool($existing || $adopted), guest_listener => $listener,
        warnings => [@warnings]), $text);
}

sub cmd_list {
    my @args = @_;
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 } else { usage_error("unknown option for vm forward list: $a") }
    }
    my @list = read_list();
    my $q = vm_session();
    my ($entries, $extra) = states($q, @list);
    my $vm = $vm_state;
    my $text = '';
    if (!@$entries) {
        $text .= "No forwards; qnx-mac vm forward add <port on QNX> adds one.\n";
    } else {
        $text .= $vm eq 'running' ? "Forwards (the persistent VM is running):\n"
            : "Forwards (the persistent VM isn't running; they apply at qnx-mac vm start):\n";
        for my $e (@$entries) {
            my %e = @$e;
            my $line = sprintf "  %-21s -> QNX port %-5d %-7s %s", "$e{address}:$e{host_port}", $e{guest_port}, $e{state}, $e{url};
            $line .= "\n      $e{error}" if defined $e{error};
            $text .= "$line\n";
        }
    }
    if (@$extra) {
        $text .= "In QEMU but not saved (qnx-mac vm forward rm <port on the Mac> removes one):\n";
        for my $x (@$extra) {
            my %x = @$x;
            $text .= sprintf "  %-21s -> QNX port %d\n", "$x{address}:$x{host_port}", $x{guest_port};
        }
    }
    done(obj(ok => JSON::PP::true, vm => $vm, forwards => $entries, extra => $extra, warnings => [@warnings]), $text);
}

sub cmd_rm {
    my @args = @_;
    my ($all, @ports) = (0);
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 }
        elsif ($a eq '--all') { $all = 1 }
        elsif ($a =~ /^-/) { usage_error("unknown option for vm forward rm: $a") }
        else { push @ports, parse_port($a, 'a port on the Mac', 1) }
    }
    usage_error('usage: qnx-mac vm forward rm [--json] <port on the Mac>... | --all') unless $all xor @ports;
    my $lock = lock_list();
    my @list = read_list();
    my $q = vm_session();
    my @rules = $q ? qemu_rules($q) : ();
    my @extra = grep { my $r = $_; !grep { same_rule($_, $r) } @list } @rules;
    my (@gone, @kept);
    if ($all) {
        @gone = (@list, @extra);
    } else {
        my %wanted = map { $_ => 1 } @ports;
        for my $port (sort { $a <=> $b } keys %wanted) {
            next if grep { $_->{host_port} == $port } @list, @extra;
            fail("port $port on the Mac isn't forwarded (qnx-mac vm forward list shows the forwards)");
        }
        @gone = grep { $wanted{$_->{host_port}} } @list, @extra;
        @kept = grep { !$wanted{$_->{host_port}} } @list;
    }
    my @removed;
    for my $fw (@gone) {
        my $was_active = $q && grep { same_rule($fw, $_) } @rules;
        qemu_remove($q, $fw) if $was_active;
        push @removed, entry({ %$fw, proto => $fw->{proto} // 'tcp' }, 'removed', undef);
    }
    write_list(@kept);
    close $lock;
    my $text = '';
    $text .= 'qnx-mac: removed the forward from ' . describe($_) . "\n" for @removed;
    $text ||= "qnx-mac: there were no forwards\n";
    done(obj(ok => JSON::PP::true, removed => \@removed, warnings => [@warnings]), $text);
}

# vm start: adds every saved forward to the new QEMU. One that can't listen is failed, with the
# reason, and the others still apply. Prints the forwards as a JSON array, and a line on standard
# error for each that failed.
sub cmd_apply {
    my $lock = lock_list();
    my @list = read_list();
    my $q = qmp_open();
    unless ($q) {
        print STDERR "qnx-mac: couldn't apply the forwards: $@\n" if @list && $@ ne 'absent';
        print encode([map { entry($_, 'waiting', undef) } @list]), "\n";
        return;
    }
    my @rules = qemu_rules($q);
    my %failed;
    for my $fw (@list) {
        next if grep { same_rule($fw, $_) } @rules;
        my $holder;
        my $why = port_problem($fw->{address}, $fw->{host_port}, \$holder) // qemu_add($q, $fw);
        next unless defined $why;
        $failed{$fw->{host_port}} = $why;
        print STDERR "qnx-mac: couldn't forward $fw->{address}:$fw->{host_port} to port $fw->{guest_port} on QNX: $why\n";
    }
    write_failed(\%failed);
    my ($entries) = states($q, @list);
    close $lock;
    print encode($entries), "\n";
}

# vm status: the forwards, as a JSON array, or as one line of text (nothing if there are none).
sub cmd_status {
    my @args = @_;
    $json = grep { $_ eq '--json' } @args;
    my @list = read_list();
    # The warning about an older VM is vm forward's to give; status only says waiting.
    my $q = ($vm_state eq 'running' || $vm_state eq 'starting') ? qmp_open() : undef;
    my ($entries) = states($q, @list);
    if ($json) {
        print encode($entries), "\n";
        return;
    }
    return unless @$entries;
    my %count;
    for my $e (@$entries) { my %e = @$e; $count{$e{state}}++ }
    printf "forwards: %d (%s) (qnx-mac vm forward list)\n", scalar @$entries,
        join(', ', map { "$count{$_} $_" } grep { $count{$_} } qw(active waiting failed));
}

my %commands = (add => \&cmd_add, list => \&cmd_list, rm => \&cmd_rm, apply => \&cmd_apply, status => \&cmd_status);
my $command = shift @ARGV // '';
$json = 1 if grep { $_ eq '--json' } @ARGV;
my $run = $commands{$command} or usage_error("unknown vm forward command: $command (try qnx-mac help)");
$run->(@ARGV);
exit 0;
