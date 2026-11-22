#!/usr/bin/perl
# qnx-mac's port forwards: the commands under `qnx-mac vm forward`, which open a TCP port on the Mac's
# 127.0.0.1 that leads to a port on QNX in the persistent VM. The VM's own sshd carries them: one ssh
# connection per VM, a connection master (ControlMaster) whose control socket is in the mode-700
# control/ directory, and each forward a local forward (-L 127.0.0.1:<port>:127.0.0.1:<guest port>)
# that `ssh -O forward` adds to it and `ssh -O cancel` removes. This script keeps the list of forwards
# the user asked for, starts the master when a forward needs it, and brings what the master forwards
# into line with the list. bin/qnx-mac runs it with the VM's directory, state and ssh options in the
# environment. Only modules that come with macOS's Perl. See docs/design/forward.md.
#
# Usage: vm-forward.pl add [--json] [--host-port <port>] <guest port>
#        vm-forward.pl list [--json]
#        vm-forward.pl rm [--json] <host port>... | --all
#        vm-forward.pl apply            (vm start: applies every saved forward; prints a JSON array)
#        vm-forward.pl status [--json]  (vm status: the forwards as a JSON array, or a line of text;
#                                        it only reports, ending, starting and locking nothing)
#        vm-forward.pl stop             (vm stop and vm start: ends the master, if one runs)
#
# Files, in $QNX_MAC_HOME/vm/persistent:
#   forwards        the saved list, one forward per line of key=value words, replaced atomically
#   forwards.lock   flocked while the list or the master's forwards change
#   control/        mode 700, made by each vm start and removed by vm stop:
#     fwd.sock        the master's control socket: whoever can connect to it can use the VM's SSH
#     fwd.master      the master's process id and start time, and the VM it belongs to
#     fwd.active      the forwards given to the master, written before each is asked for
#     fwd.log         what the master says (ssh's errors)
#     forwards.failed why a forward couldn't be applied, by host port, until it is
use strict;
use warnings;
use FindBin;
use lib $FindBin::RealBin;
use B ();
use Errno qw(EADDRINUSE EACCES EINTR);
use Fcntl qw(:flock O_RDWR O_CREAT);
use File::Path qw(make_path);
use IO::Select;
use IO::Socket::INET;
use JSON::PP ();
use POSIX qw(setsid WNOHANG);
use Time::HiRes qw(time sleep);
use RunResult qw(json_string);
use VmKit ();

my $vm_dir = $ENV{QNX_MAC_FORWARD_VM_DIR} or die "vm-forward.pl: run it through qnx-mac\n";
# The VM's state as bin/qnx-mac's vm_health_quick gives it: stopped, starting, running or stopping.
my $vm_state = $ENV{QNX_MAC_FORWARD_VM} // 'stopped';
# The process id of the VM's QEMU, and its SSH port on the Mac's 127.0.0.1.
my $qemu_pid = $ENV{QNX_MAC_FORWARD_QEMU_PID} // '';
my $ssh_port = $ENV{QNX_MAC_FORWARD_SSH_PORT} // '';
my $ssh_user = $ENV{QNX_MAC_FORWARD_SSH_USER} || 'root';
# bin/qnx-mac's vm_ssh_options, one per line: the VM's key and known_hosts, and none of the user's
# own ssh setup (-F /dev/null, no agent).
my @vm_ssh_options = grep { length } split /\n/, $ENV{QNX_MAC_FORWARD_SSH_OPTIONS} // '';
my $list_file = 'forwards';
my $control = 'control';
my $master_socket = "$control/fwd.sock";
my $master_file = "$control/fwd.master";
my $active_file = "$control/fwd.active";
my $master_log = "$control/fwd.log";
my $failed_file = "$control/forwards.failed";
# Where a forward listens on the Mac, and where it connects to on QNX. The Mac side is always given
# explicitly: an empty or "*" address would open the port to the network. On QNX, 127.0.0.1 reaches
# a program bound to it or to 0.0.0.0.
my $mac_address = '127.0.0.1';
my $guest_address = '127.0.0.1';
# How long each ssh call may take before it counts as hung, in seconds.
my $control_timeout = 10;
my $check_timeout = 5;
# vm status only reports, so it waits less for a master that doesn't answer, and then leaves it.
my $status_check_timeout = 2;
my $master_start_timeout = 20;
my $guest_timeout = 15;
my $json = 0;
my @warnings;
# Whether the last netstat listed no sockets at all, which says nothing about who listens; and the
# ports a warning was given for.
my $netstat_blind = 0;
my %blind_warned;

# Socket paths are relative to the VM's directory: macOS limits a socket's path to 104 bytes, and
# QNX_MAC_HOME can be longer.
# No directory yet: no VM was ever started here, and no forward saved.
my $no_dir = !chdir $vm_dir;
# The directory itself is made as qnx-mac makes it elsewhere, with the person's umask (lock_list).
my $user_umask = umask;
# What this script writes is for this user alone: the master's log names the VM's files.
umask 077;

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
        print encode(obj(ok => JSON::PP::false, error => $message, @extra, warnings => [@warnings])), "\n";
    } else {
        print STDERR "qnx-mac: $message\n";
    }
    exit($status // 1);
}

sub usage_error { fail($_[0], 2) }

# ------------------------------------------------------------------------------------- processes

# Closes every descriptor but the standard ones, so that a child keeps none of the caller's pipes
# or locks open (vm start's lock, a $(...) waiting for this script's output).
sub close_others {
    POSIX::close($_) for 3 .. 255;
}

# Runs a command with no input and a time limit. Returns a hash of status (the exit status, or undef
# when it was killed), out, err and timed_out. Usage: run_command(<seconds>, <argv>...)
sub run_command {
    my ($seconds, @argv) = @_;
    pipe(my $out_r, my $out_w) or die "can't run $argv[0]: $!\n";
    pipe(my $err_r, my $err_w) or die "can't run $argv[0]: $!\n";
    my $pid = fork();
    die "can't run $argv[0]: $!\n" unless defined $pid;
    if ($pid == 0) {
        open(STDIN, '<', '/dev/null');
        open(STDOUT, '>&', $out_w);
        open(STDERR, '>&', $err_w);
        close_others();
        exec { $argv[0] } @argv or POSIX::_exit(127);
    }
    close $out_w;
    close $err_w;
    my %got = (out => '', err => '');
    my %name = (fileno($out_r) => 'out', fileno($err_r) => 'err');
    my $select = IO::Select->new($out_r, $err_r);
    my $end = time + $seconds;
    my $timed_out = 0;
    while ($select->count) {
        my $left = $end - time;
        if ($left <= 0) { $timed_out = 1; last }
        for my $h ($select->can_read($left)) {
            my $n = sysread($h, my $data, 65536);
            next if !defined $n && $! == EINTR;
            if ($n) { $got{$name{fileno $h}} .= $data } else { $select->remove($h); close $h }
        }
    }
    if ($timed_out) {
        kill 'KILL', $pid;
    }
    waitpid($pid, 0);
    my $status = $? & 127 ? undef : $? >> 8;
    return { status => $timed_out ? undef : $status, out => $got{out}, err => $got{err}, timed_out => $timed_out };
}

# A process's start time, which tells it from a later process that got its id; '' if it is gone.
sub started_at {
    my ($pid) = @_;
    return '' unless $pid && kill 0, $pid;
    my $r = run_command(5, '/bin/ps', '-p', $pid, '-o', 'lstart=');
    (my $started = $r->{out}) =~ s/\s+$//;
    return $started;
}

# What ssh said, as the reason for a failure: a refused request's reason, or its last line.
sub last_line {
    my ($text) = @_;
    return $1 if ($text // '') =~ /request failed: ([^\r\n]+)/;
    my @lines = grep { /\S/ } split /\r?\n/, $text // '';
    return @lines ? $lines[-1] : '';
}

# ------------------------------------------------------------------------------------- the list

# The saved forwards, in the order they were added: hashes of proto, address, host_port, guest_port
# and created. A line that isn't one, such as one with another address, is never applied: it is
# skipped, with a warning.
sub read_list {
    my @list;
    return @list if $no_dir;
    open(my $f, '<', $list_file) or return @list;
    my $n = 0;
    while (my $line = <$f>) {
        $n++;
        next unless $line =~ /\S/;
        my %kv = map { /^([a-z_]+)=(.*)$/ ? ($1 => $2) : () } split ' ', $line;
        unless (($kv{proto} // '') eq 'tcp' && ($kv{address} // '') eq $mac_address
            && ($kv{host_port} // '') =~ /^[1-9][0-9]{0,4}$/ && $kv{host_port} <= 65535
            && ($kv{guest_port} // '') =~ /^[1-9][0-9]{0,4}$/ && $kv{guest_port} <= 65535) {
            chomp $line;
            say_warning("ignored line $n of $vm_dir/$list_file, which isn't a forward qnx-mac makes "
                . "(a forward always listens on $mac_address): $line");
            next;
        }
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
    # Made only here, once the command's arguments were accepted: a usage error writes nothing.
    if ($no_dir) {
        my $mask = umask $user_umask;
        make_path($vm_dir, { error => \my $errors });
        umask $mask;
        $no_dir = !chdir $vm_dir;
    }
    fail("can't use $vm_dir: $!") if $no_dir;
    my $lock = take_lock('forwards.lock', 30)
        or fail('another qnx-mac vm forward is still changing the forwards; try again');
    return $lock;
}

# A file of "<host port> <rest of the line>" lines, as a hash.
sub read_by_port {
    my ($file) = @_;
    my %by_port;
    open(my $f, '<', $file) or return \%by_port;
    while (my $line = <$f>) {
        chomp $line;
        $by_port{$1} = $2 if $line =~ /^([0-9]+) (.*)$/;
    }
    close $f;
    return \%by_port;
}

sub write_by_port {
    my ($file, $by_port) = @_;
    return unless -d $control;
    my $tmp = "$file.$$.tmp";
    open(my $f, '>', $tmp) or return;
    for my $port (sort { $a <=> $b } keys %$by_port) {
        (my $value = $by_port->{$port}) =~ s/[\r\n]+/ /g;
        print $f "$port $value\n";
    }
    close $f;
    chmod 0600, $tmp;
    rename $tmp, $file;
}

# Why a forward couldn't be applied, by host port; and the guest port of each forward given to the
# master, by host port.
sub read_failed { return read_by_port($failed_file) }
sub write_failed { write_by_port($failed_file, $_[0]) }
sub read_active { return read_by_port($active_file) }
sub write_active { write_by_port($active_file, $_[0]) }

# ------------------------------------------------------------------------------------ the Mac side

# Listening TCP sockets of processes lsof can see (this user's): hashes of proto (tcp4 or tcp6),
# address ("*" for any), port, pid and command. Usage: lsof_listeners([<pid>])
sub lsof_listeners {
    my ($pid) = @_;
    my $r = run_command(10, 'lsof', '-nP', defined $pid ? ('-a', '-p', $pid) : (), '-iTCP', '-sTCP:LISTEN', '-Fpctn');
    # lsof exits 1 when it finds nothing, which is an answer.
    die "lsof on the Mac failed\n" unless defined $r->{status} && $r->{status} <= 1;
    my (@found, $p, $command, $type);
    for my $line (split /\n/, $r->{out}) {
        if ($line =~ /^p([0-9]+)$/) { ($p, $command, $type) = (0 + $1, '', '') }
        elsif ($line =~ /^c(.*)$/) { $command = $1 }
        elsif ($line =~ /^t(.*)$/) { $type = $1 }
        elsif ($line =~ /^n\[?([^\]]*?)\]?:([0-9]+)$/ && defined $p) {
            # lsof doesn't tell a dual-stack socket on any address (which takes IPv4 connections too)
            # from an IPv6-only one: counted as dual-stack, so that a port is refused rather than shared.
            my ($address, $port) = ($1, 0 + $2);
            my $proto = $type ne 'IPv6' ? 'tcp4' : $address eq '*' ? 'tcp46' : 'tcp6';
            push @found, { proto => $proto, address => $address, port => $port, command => $command, pid => $p };
        }
    }
    return @found;
}

# Every listening TCP socket on the Mac that can be seen: netstat -anv's, which include other users'
# (lsof without root shows only this user's), and lsof's. macOS gives netstat an empty list, with
# exit status 0, in any process descended from an ad-hoc-signed program, such as a locally built MCP
# server: no rows at all then means that other users' listeners can't be seen, which sets
# $netstat_blind. Hashes as lsof_listeners gives.
sub mac_listeners {
    my @found = lsof_listeners();
    my $r = run_command(10, 'netstat', '-anv', '-p', 'tcp');
    die "netstat on the Mac failed\n" unless defined $r->{status} && $r->{status} == 0;
    my $rows = 0;
    for my $line (split /\n/, $r->{out}) {
        $rows++ if $line =~ /^tcp/;
        # tcp4 0 0 127.0.0.1.8080 *.* LISTEN rxbytes txbytes rhiwat shiwat command:pid state ...
        next unless $line =~ /^(tcp[46]*)\s+[0-9]+\s+[0-9]+\s+(\S+)\.([0-9]+)\s+\S+\s+LISTEN\s+[0-9]+\s+[0-9]+\s+[0-9]+\s+[0-9]+\s+(.*?):([0-9]+)\s/;
        push @found, { proto => $1, address => $2, port => 0 + $3, command => $4, pid => 0 + $5 };
    }
    $netstat_blind = !$rows;
    return \@found;
}

# Warns, once per port, that a port lsof and a bind found free may still have another user's
# listener on it, when netstat listed nothing.
sub blind_warning {
    my ($port) = @_;
    return unless $netstat_blind && !$blind_warned{$port}++;
    say_warning('netstat on the Mac listed no sockets, as macOS does in a process started from an ad-hoc-signed '
        . "program (such as a locally built MCP server), so another user's listener on port $port can't be "
        . "ruled out; lsof and a bind on $mac_address found none");
}

# The ports the master listens on at 127.0.0.1, as a hash. lsof always sees the master: it is this
# user's own process.
sub master_ports {
    my ($master) = @_;
    return { map { $_->{port} => 1 } grep { $_->{address} eq $mac_address && $_->{pid} == $master } lsof_listeners($master) };
}

# The listeners that take IPv4 connections to 127.0.0.1:<port>: on it, or on any address.
sub loopback_listeners {
    my ($listeners, $port) = @_;
    return grep {
        $_->{port} == $port && $_->{proto} =~ /4/ && ($_->{address} eq $mac_address || $_->{address} eq '*')
    } @$listeners;
}

# Why a forward can't listen on 127.0.0.1:<port> on the Mac, or undef if it can. Sets $holder to the
# process that has the port. Usage: port_problem(<listeners>, <port>, \$holder)
sub port_problem {
    my ($listeners, $port, $holder) = @_;
    $$holder = undef;
    return "port $port on the Mac is the VM's SSH port" if length $ssh_port && $port == $ssh_port;
    # ssh binds with SO_REUSEADDR, which lets a 127.0.0.1 bind succeed beside a listener on any
    # address, and then take its connections to 127.0.0.1: only netstat sees that one.
    if (my ($h) = loopback_listeners($listeners, $port)) {
        $$holder = obj(pid => $h->{pid}, command => $h->{command});
        my $where = $h->{address} eq '*' ? "*:$port" : "$h->{address}:$port";
        return "port $port on the Mac is in use by $h->{command} (process $h->{pid}, listening on $where)";
    }
    my $s = IO::Socket::INET->new(Proto => 'tcp', LocalAddr => $mac_address, LocalPort => $port, ReuseAddr => 1, Listen => 1);
    if ($s) {
        close $s;
        blind_warning($port);
        return undef;
    }
    my $errno = 0 + $!;
    return "port $port on the Mac is in use" if $errno == EADDRINUSE;
    return "macOS doesn't let an ordinary user listen on ports below 1024" if $errno == EACCES && $port < 1024;
    return "can't listen on $mac_address:$port: $!";
}

# A free port on 127.0.0.1, for a forward that asked for any.
sub free_port {
    my ($listeners, @not) = @_;
    my %not = map { $_ => 1 } @not;
    for (1 .. 20) {
        my $s = IO::Socket::INET->new(Proto => 'tcp', LocalAddr => $mac_address, LocalPort => 0, Listen => 1)
            or return undef;
        my $port = $s->sockport;
        close $s;
        next if $not{$port} || loopback_listeners($listeners, $port);
        return $port;
    }
    return undef;
}

# --------------------------------------------------------------------------------------- the master

# ssh with bin/qnx-mac's options for the VM, after <first> (ssh takes the first value it is given
# for an option), and the master's control socket unless <own> says the connection is one of its own.
# Usage: ssh_argv([<first options>...], [<own>])
sub ssh_argv {
    my ($first, $own) = @_;
    my @opts;
    for (my $i = 0; $i < @vm_ssh_options; $i++) {
        my $o = $vm_ssh_options[$i];
        if ($o eq '-o' && $i + 1 < @vm_ssh_options) {
            my $value = $vm_ssh_options[++$i];
            push @opts, '-o', $value unless $value =~ /^ControlMaster=/;
        } else {
            push @opts, $o;
        }
    }
    return ('ssh', @$first, $own ? () : ('-S', $master_socket), '-p', $ssh_port, @opts, "$ssh_user\@127.0.0.1");
}

sub read_master {
    my %m;
    open(my $f, '<', $master_file) or return \%m;
    while (my $line = <$f>) {
        chomp $line;
        $m{$1} = $2 if $line =~ /^([a-z_]+)=(.*)$/;
    }
    close $f;
    return \%m;
}

# Ends the master recorded in fwd.master, if it is still that process: asks it to exit, then kills
# it. Removes its files.
sub end_master {
    my $m = read_master();
    if (-S $master_socket && length $ssh_port) {
        run_command(5, ssh_argv(['-O', 'exit']));
    }
    if ($m->{pid} && length $m->{started}) {
        for my $signal (qw(none TERM TERM KILL)) {
            last if started_at($m->{pid}) ne $m->{started};
            kill $signal, $m->{pid} unless $signal eq 'none';
            my $end = time + 1;
            sleep 0.05 while time < $end && started_at($m->{pid}) eq $m->{started};
        }
    }
    unlink $master_socket, $master_file, $active_file;
}

# Whether this VM's master runs and answers on its control socket within <seconds>. Returns its
# process id, or undef and why not: "none" (no socket and no fwd.master), "silent" (it didn't answer
# in time), or "ended" (a socket left by a master that is gone, one of an earlier VM, one that
# fwd.master doesn't name, as while a master starts). Ends, signals and removes nothing.
# Usage: probe_master(<seconds>)
sub probe_master {
    my ($seconds) = @_;
    return (undef, 'none') unless -e $master_socket || -e $master_file;
    my $m = read_master();
    return (undef, 'ended')
        if ($m->{qemu} // '') ne $qemu_pid || ($m->{ssh_port} // '') ne $ssh_port || !-S $master_socket;
    my $r = run_command($seconds, ssh_argv(['-O', 'check']));
    return (undef, 'silent') if $r->{timed_out};
    if (defined $r->{status} && $r->{status} == 0 && $r->{err} =~ /pid=([0-9]+)/) {
        return 0 + $1 if $1 == ($m->{pid} // 0);
    }
    return (undef, 'ended');
}

# The process id of this VM's master, if one runs and answers on its control socket. A socket left
# by a master that is gone, a master that doesn't answer, and one of an earlier VM all count as none:
# the last two are ended. Only commands that hold forwards.lock call it.
sub master_pid {
    my ($pid, $why) = probe_master($check_timeout);
    return $pid if $pid;
    end_master() unless $why eq 'none';
    return undef;
}

# Starts the master's ssh, with its output in the master's log; returns its process id and start time.
sub spawn_master {
    open(my $log, '>', $master_log) or die "can't write $vm_dir/$master_log: $!\n";
    chmod 0600, $master_log;
    my @argv = ssh_argv(['-N', '-o', 'ControlMaster=yes', '-o', 'ControlPersist=no', '-o', 'ExitOnForwardFailure=yes',
        '-o', 'GatewayPorts=no', '-o', 'ServerAliveInterval=10', '-o', 'ServerAliveCountMax=3']);
    my $pid = fork();
    die "can't start ssh: $!\n" unless defined $pid;
    if ($pid == 0) {
        # A session of its own, so that a Ctrl-C meant for qnx-mac doesn't end it.
        setsid();
        open(STDIN, '<', '/dev/null');
        open(STDOUT, '>&', $log);
        open(STDERR, '>&', $log);
        close_others();
        exec { $argv[0] } @argv or POSIX::_exit(127);
    }
    close $log;
    return ($pid, started_at($pid));
}

# Starts the master and returns its process id, or dies with why it couldn't.
sub start_master {
    die "the VM's SSH port isn't known\n" unless length $ssh_port;
    end_master();
    -d $control or mkdir $control, 0700 or die "can't make $vm_dir/$control: $!\n";
    chmod 0700, $control;
    my ($pid, $started) = spawn_master();
    my $end = time + $master_start_timeout;
    my $attempt = 1;
    while (time < $end) {
        if (waitpid($pid, WNOHANG) == $pid) {
            my $status = $? & 127 ? undef : $? >> 8;
            open(my $f, '<', $master_log);
            my $said = do { local $/; $f ? <$f> // '' : '' };
            my $why = last_line($said) || 'ssh exited';
            unlink $master_socket;
            # The master runs no command (-N), so a connection that failed before it was up
            # (VmKit::ssh_retry: a reset of QEMU's backlog of one prints nothing) is opened again.
            if (VmKit::ssh_retry($status, $said) && $attempt < 4 && time + 0.5 * $attempt < $end) {
                sleep 0.5 * $attempt;
                $attempt++;
                ($pid, $started) = spawn_master();
                next;
            }
            die "couldn't open the VM's SSH connection for the forwards: $why\n";
        }
        if (-S $master_socket) {
            my $r = run_command($check_timeout, ssh_argv(['-O', 'check']));
            if (defined $r->{status} && $r->{status} == 0) {
                open(my $f, '>', "$master_file.tmp") or die "can't write $vm_dir/$master_file: $!\n";
                print $f "pid=$pid\nstarted=$started\nqemu=$qemu_pid\nssh_port=$ssh_port\n";
                close $f;
                rename "$master_file.tmp", $master_file;
                unlink $active_file;
                return $pid;
            }
        }
        sleep 0.1;
    }
    kill 'KILL', $pid;
    waitpid($pid, 0);
    unlink $master_socket;
    die "the VM's SSH didn't open a connection for the forwards within $master_start_timeout seconds\n";
}

sub spec {
    my ($host_port, $guest_port) = @_;
    return "$mac_address:$host_port:$guest_address:$guest_port";
}

# Whether the master listens on 127.0.0.1:<port>, waiting up to <seconds> for it to be <wanted>.
sub master_listens {
    my ($master, $port, $wanted, $seconds) = @_;
    my $end = time + $seconds;
    while (1) {
        my $now = master_ports($master)->{$port} ? 1 : 0;
        return $now if $now == $wanted || time >= $end;
        sleep 0.05;
    }
}

# Asks the master for a forward. Returns undef, or why it couldn't.
sub master_forward {
    my ($master, $fw) = @_;
    my $active = read_active();
    $active->{$fw->{host_port}} = $fw->{guest_port};
    write_active($active);
    my $r = run_command($control_timeout, ssh_argv(['-O', 'forward', '-L', spec($fw->{host_port}, $fw->{guest_port})]));
    return "ssh -O forward didn't answer within $control_timeout seconds" if $r->{timed_out};
    if (!defined $r->{status} || $r->{status} != 0) {
        return 'ssh: ' . (last_line($r->{err}) || 'exit status ' . ($r->{status} // 'unknown'));
    }
    return "ssh said it forwards port $fw->{host_port}, but nothing listens on $mac_address:$fw->{host_port}"
        unless master_listens($master, $fw->{host_port}, 1, 2);
    return undef;
}

# Asks the master to stop a forward and checks that its port has closed. Returns undef, or why not.
sub master_cancel {
    my ($master, $host_port, $guest_port) = @_;
    my $r = run_command($control_timeout, ssh_argv(['-O', 'cancel', '-L', spec($host_port, $guest_port)]));
    return "ssh -O cancel didn't answer within $control_timeout seconds" if $r->{timed_out};
    my $error = (!defined $r->{status} || $r->{status} != 0) ? last_line($r->{err}) : '';
    if (master_listens($master, $host_port, 0, 3)) {
        return "port $host_port on the Mac is still open" . (length $error ? " (ssh: $error)" : '');
    }
    my $active = read_active();
    delete $active->{$host_port};
    write_active($active);
    return undef;
}

# Brings the master's forwards into line with the list: starts the master if forwards need it,
# cancels forwards that aren't saved any more, and asks for the ones it lacks. Records why each that
# couldn't be applied failed. Returns the master's process id, or undef (with every forward failed).
sub reconcile {
    my (@list) = @_;
    my $failed = read_failed();
    my $master = master_pid();
    if (!$master && @list) {
        $master = eval { start_master() };
        unless ($master) {
            chomp(my $why = $@);
            $failed->{$_->{host_port}} = $why for @list;
            write_failed($failed);
            return undef;
        }
    }
    return undef unless $master;
    my %saved = map { $_->{host_port} => $_ } @list;
    my $active = read_active();
    for my $host_port (keys %$active) {
        my $fw = $saved{$host_port};
        next if $fw && $fw->{guest_port} == $active->{$host_port};
        my $why = master_cancel($master, $host_port, $active->{$host_port});
        $failed->{$host_port} = $why if $why && $fw;
    }
    my $listeners = mac_listeners();
    my $mine_ports = master_ports($master);
    $active = read_active();
    for my $fw (@list) {
        my $mine = $mine_ports->{$fw->{host_port}};
        if ($mine && ($active->{$fw->{host_port}} // '') eq $fw->{guest_port}) {
            delete $failed->{$fw->{host_port}};
            next;
        }
        my $holder;
        my $why = port_problem($listeners, $fw->{host_port}, \$holder) // master_forward($master, $fw);
        if (defined $why) {
            $failed->{$fw->{host_port}} = $why;
        } else {
            delete $failed->{$fw->{host_port}};
        }
    }
    delete $failed->{$_} for grep { !$saved{$_} } keys %$failed;
    write_failed($failed);
    return $master;
}

# ----------------------------------------------------------------------------------- the QNX side

# Where QNX listens on TCP <port>: "0.0.0.0" (any address), "127.0.0.1", another address, or undef
# when nothing does. Dies if QNX couldn't be asked.
sub guest_listener {
    my ($port) = @_;
    my @argv = ssh_argv(['-T', '-o', 'ControlMaster=no', '-o', 'ControlPath=none'], 1);
    # netstat only reads, so a connection that failed before anything came back (VmKit::ssh_retry: a
    # reset of QEMU's backlog of one prints nothing) is tried again.
    my $r;
    my $end = time + $guest_timeout;
    for my $attempt (1 .. 4) {
        $r = run_command($end - time, @argv, 'netstat -an -f inet');
        last if $r->{timed_out} || $r->{out} ne '' || !VmKit::ssh_retry($r->{status}, $r->{err}) || time + 0.5 * $attempt >= $end;
        sleep 0.5 * $attempt;
    }
    die "QNX didn't answer within $guest_timeout seconds\n" if $r->{timed_out};
    die "netstat on QNX failed\n" unless defined $r->{status} && $r->{status} == 0;
    my @addresses;
    for my $line (split /\n/, $r->{out}) {
        # tcp  0  0  *.8080  *.*  LISTEN, with the address and port joined by a dot.
        next unless $line =~ /^tcp4?\s+[0-9]+\s+[0-9]+\s+(\S+)\.([0-9]+)\s+\S+\s+LISTEN/ && $2 == $port;
        push @addresses, $1;
    }
    return undef unless @addresses;
    return '0.0.0.0' if grep { $_ eq '*' || $_ eq '0.0.0.0' } @addresses;
    return '127.0.0.1' if grep { $_ eq '127.0.0.1' } @addresses;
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

# Each saved forward's entry, as things are: waiting while the VM isn't running; active when the
# master listens on its port; failed, with why, otherwise. Also the master's forwards that aren't
# saved (a cancel that failed). <silent> says that there is no master because the one there didn't
# answer. Usage: states(<master pid or undef>, <silent>, <list>...)
sub states {
    my ($master, $silent, @list) = @_;
    my (@entries, @extra);
    unless ($vm_state eq 'running') {
        return ([map { entry($_, 'waiting', undef) } @list], []);
    }
    my $failed = read_failed();
    my $active = read_active();
    my %mine = $master ? %{master_ports($master)} : ();
    for my $fw (@list) {
        my $port = $fw->{host_port};
        if ($mine{$port} && ($active->{$port} // '') eq $fw->{guest_port}) {
            push @entries, entry($fw, 'active', undef);
        } elsif (defined $failed->{$port}) {
            push @entries, entry($fw, 'failed', $failed->{$port});
        } elsif (!$master && $silent) {
            push @entries, entry($fw, 'failed', 'the VM\'s SSH connection that carries the forwards doesn\'t answer; '
                . 'qnx-mac vm forward list opens a new one');
        } elsif (!$master) {
            push @entries, entry($fw, 'failed', 'the VM\'s SSH connection that carries the forwards has ended; '
                . 'qnx-mac vm forward list opens it again');
        } else {
            push @entries, entry($fw, 'failed', "nothing listens on $mac_address:$port on the Mac (an add or a vm start "
                . 'was interrupted); qnx-mac vm forward list applies it again');
        }
    }
    my %saved = map { $_->{host_port} => $_->{guest_port} } @list;
    for my $port (sort { $a <=> $b } keys %$active) {
        next unless $mine{$port} && ($saved{$port} // '') ne $active->{$port};
        push @extra, obj(proto => 'tcp', address => $mac_address, host_port => 0 + $port, guest_port => 0 + $active->{$port});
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
    my ($guest_port, $host_port) = (undef, undef);
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 }
        elsif ($a eq '--host-port') { $host_port = parse_port(shift @args, '--host-port', 0) }
        elsif ($a eq '--address') {
            usage_error("a forward always listens on $mac_address, so that only programs on this Mac can reach it; "
                . 'there is no option to open it to the network (docs/design/forward.md)');
        }
        elsif ($a =~ /^-/) { usage_error("unknown option for vm forward add: $a") }
        elsif (defined $guest_port) { usage_error("vm forward add takes one guest port; $a is one too many") }
        else { $guest_port = parse_port($a, 'the guest port', 1) }
    }
    usage_error('usage: qnx-mac vm forward add [--json] [--host-port <port>] <guest port>')
        unless defined $guest_port;
    my $lock = lock_list();
    my @list = read_list();
    my $running = $vm_state eq 'running';

    # The same forward again: nothing to add, only to make sure it applies. Any port on the Mac
    # (--host-port 0, or no --host-port for a guest port below 1024) is satisfied by any forward to
    # the guest port; no --host-port for one from 1024 up means the same port on the Mac.
    my $any = defined $host_port ? $host_port == 0 : $guest_port < 1024;
    my ($existing) = grep {
        $_->{guest_port} == $guest_port
            && ($any || $_->{host_port} == ($host_port // $guest_port))
    } @list;
    my $fw = $existing;
    my $listeners = mac_listeners();
    unless ($fw) {
        my $wanted = $any ? 0 : $host_port // $guest_port;
        if ($wanted) {
            my ($taken) = grep { $_->{host_port} == $wanted } @list;
            fail("port $wanted on the Mac is already forwarded, to port $taken->{guest_port} on QNX; "
                . 'choose another with --host-port, or remove that one: qnx-mac vm forward rm ' . $wanted) if $taken;
            my $holder;
            if (my $problem = port_problem($listeners, $wanted, \$holder)) {
                fail("can't forward $mac_address:$wanted to port $guest_port on QNX: $problem; choose another port "
                    . 'with --host-port', 1, holder => $holder);
            }
        } else {
            $wanted = free_port($listeners, map { $_->{host_port} } @list)
                or fail("couldn't find a free port on $mac_address");
            blind_warning($wanted);
        }
        $fw = { proto => 'tcp', address => $mac_address, host_port => $wanted, guest_port => $guest_port,
            created => int time };
        # Saved before it is applied: an add that is killed leaves a forward that the next command
        # applies, never a port open that the list doesn't know.
        write_list(@list, $fw);
        push @list, $fw;
    }
    my $state = 'waiting';
    if ($running) {
        my $master = reconcile(@list);
        my $why = read_failed()->{$fw->{host_port}};
        if (defined $why) {
            # A new forward that can't apply isn't kept; one saved earlier stays, failed.
            unless ($existing) {
                write_list(grep { $_ != $fw } @list);
                my $failed = read_failed();
                delete $failed->{$fw->{host_port}};
                write_failed($failed);
            }
            fail("couldn't forward $mac_address:$fw->{host_port} to port $guest_port on QNX: $why");
        }
        $state = 'active' if $master;
    }
    close $lock;

    my $listener;
    if ($running) {
        $listener = eval { guest_listener($guest_port) };
        if ($@) {
            chomp(my $why = $@);
            say_warning("couldn't ask QNX what listens on port $guest_port ($why)");
        } elsif (!defined $listener) {
            say_warning("nothing listens on port $guest_port on QNX yet; the forward is ready for when something does");
        } elsif ($listener ne '0.0.0.0' && $listener ne $guest_address) {
            say_warning("the program on QNX listens on port $guest_port at $listener only, which a forward can't reach: "
                . "a forward connects to $guest_address on QNX, so bind the program to 0.0.0.0 (INADDR_ANY) or $guest_address");
        }
    }
    my $e = entry($fw, $state, undef);
    my $text;
    if ($existing) {
        $text = 'qnx-mac: already ' . ($state eq 'active' ? 'forwarding ' : 'saved: ') . describe($e) . ': ' . url_of($fw) . "\n";
    } elsif ($state eq 'active') {
        $text = 'qnx-mac: forwarding ' . describe($e) . ': ' . url_of($fw) . "\n";
    } else {
        $text = 'qnx-mac: saved ' . describe($e) . ', for when the persistent VM runs (qnx-mac vm start): '
            . url_of($fw) . "\n";
    }
    done(obj(ok => JSON::PP::true, forward => $e, already => bool($existing), guest_listener => $listener,
        warnings => [@warnings]), $text);
}

sub cmd_list {
    my @args = @_;
    while (@args) {
        my $a = shift @args;
        if ($a eq '--json') { $json = 1 } else { usage_error("unknown option for vm forward list: $a") }
    }
    my $lock = $no_dir ? undef : lock_list();
    my @list = read_list();
    # A forward whose connection ended, or that an interrupted command left unapplied, is applied again.
    my $master = $vm_state eq 'running' ? reconcile(@list) : undef;
    my ($entries, $extra) = states($master, 0, @list);
    close $lock if $lock;
    my $text = '';
    if (!@$entries) {
        $text .= "No forwards; qnx-mac vm forward add <port on QNX> adds one.\n";
    } else {
        $text .= $vm_state eq 'running' ? "Forwards (the persistent VM is running):\n"
            : "Forwards (the persistent VM isn't running; they apply at qnx-mac vm start):\n";
        for my $e (@$entries) {
            my %e = @$e;
            my $line = sprintf "  %-21s -> QNX port %-5d %-7s %s", "$e{address}:$e{host_port}", $e{guest_port}, $e{state}, $e{url};
            $line .= "\n      $e{error}" if defined $e{error};
            $text .= "$line\n";
        }
    }
    if (@$extra) {
        $text .= "Forwarded but not saved (qnx-mac vm forward rm <port on the Mac> removes one):\n";
        for my $x (@$extra) {
            my %x = @$x;
            $text .= sprintf "  %-21s -> QNX port %d\n", "$x{address}:$x{host_port}", $x{guest_port};
        }
    }
    done(obj(ok => JSON::PP::true, vm => $vm_state, forwards => $entries, extra => $extra, warnings => [@warnings]), $text);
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
    my $master = $vm_state eq 'running' ? master_pid() : undef;
    my $active = $master ? read_active() : {};
    # What the master forwards but the list doesn't have, as a cancel that failed leaves.
    my %saved = map { $_->{host_port} => 1 } @list;
    my @extra = map { { proto => 'tcp', address => $mac_address, host_port => 0 + $_, guest_port => 0 + $active->{$_} } }
        grep { !$saved{$_} } sort { $a <=> $b } keys %$active;
    my @gone;
    my %wanted;
    if ($all) {
        @gone = (@list, @extra);
    } else {
        %wanted = map { $_ => 1 } @ports;
        for my $port (sort { $a <=> $b } keys %wanted) {
            next if grep { $_->{host_port} == $port } @list, @extra;
            fail("port $port on the Mac isn't forwarded (qnx-mac vm forward list shows the forwards)");
        }
        @gone = grep { $wanted{$_->{host_port}} } @list, @extra;
    }
    # The list first: an rm that is killed leaves a forward the next command closes, never one that
    # comes back.
    my %going = map { $_->{host_port} => 1 } @gone;
    write_list(grep { !$going{$_->{host_port}} } @list);
    my (@removed, @stuck, %stuck);
    for my $fw (@gone) {
        my $guest = $active->{$fw->{host_port}};
        # An error underneath (netstat, ssh) leaves the forward as it was, saved, not half removed.
        my $why = $master && defined $guest ? eval { master_cancel($master, $fw->{host_port}, $guest) } : undef;
        if ($@) {
            chomp($why = $@);
        }
        if ($why) {
            push @stuck, "couldn't remove the forward of $mac_address:$fw->{host_port}: $why";
            $stuck{$fw->{host_port}} = 1;
        } else {
            push @removed, entry($fw, 'removed', undef);
        }
    }
    # One whose port is still open is still a forward: it stays saved, as it was.
    write_list(grep { !$going{$_->{host_port}} || $stuck{$_->{host_port}} } @list) if @stuck;
    my %removed = map { my %e = @$_; ($e{host_port} => 1) } @removed;
    my $failed = read_failed();
    delete @$failed{keys %removed};
    write_failed($failed) if -e $failed_file;
    close $lock;
    fail(join('; ', @stuck) . ' (it is still saved; qnx-mac vm stop closes every forward)', 1,
        removed => \@removed) if @stuck;
    my $text = '';
    $text .= 'qnx-mac: removed the forward from ' . describe($_) . "\n" for @removed;
    $text ||= "qnx-mac: there were no forwards\n";
    done(obj(ok => JSON::PP::true, removed => \@removed, warnings => [@warnings]), $text);
}

# vm start: applies every saved forward. One that can't listen is failed, with the reason, and the
# others still apply. Prints the forwards as a JSON array, and a line on standard error for each
# that failed.
sub cmd_apply {
    # Errors die rather than fail(): vm start reads an array, which the caller below still prints.
    die "can't use $vm_dir\n" if $no_dir;
    my $lock = take_lock('forwards.lock', 30) or die "another qnx-mac vm forward is still changing the forwards\n";
    my @list = read_list();
    my $master = @list ? reconcile(@list) : undef;
    my ($entries) = states($master, 0, @list);
    close $lock;
    for my $e (@$entries) {
        my %e = @$e;
        next unless $e{state} eq 'failed';
        print STDERR "qnx-mac: couldn't forward $e{address}:$e{host_port} to port $e{guest_port} on QNX: $e{error}\n";
    }
    print encode($entries), "\n";
}

# vm status: the forwards, as a JSON array, or as one line of text (nothing if there are none). It
# only reports: it takes no lock, starts and ends no master, signals none and removes no file, so it
# can't upset an add or a vm start running beside it, however often it is called. A forward whose
# connection ended, or whose master doesn't answer, is failed until a vm forward command applies it.
sub cmd_status {
    my @args = @_;
    $json = grep { $_ eq '--json' } @args;
    my @list = read_list();
    my ($master, $why) = $vm_state eq 'running' ? probe_master($status_check_timeout) : (undef, 'none');
    my ($entries) = states($master, ($why // '') eq 'silent', @list);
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

# vm stop, and vm start before it makes control/ anew: ends the master, closing every forward's port.
sub cmd_stop {
    end_master() unless $no_dir;
}

my %commands = (add => \&cmd_add, list => \&cmd_list, rm => \&cmd_rm, apply => \&cmd_apply, status => \&cmd_status,
    stop => \&cmd_stop);
my $command = shift @ARGV // '';
$json = 1 if grep { $_ eq '--json' } @ARGV;
my $run = $commands{$command} or usage_error("unknown vm forward command: $command (try qnx-mac help)");
# Whatever goes wrong underneath (ssh, netstat, a file) ends in one result and exit status 1, never
# in Perl's own 255 with nothing on standard output.
$SIG{PIPE} = 'IGNORE';
unless (eval { $run->(@ARGV); 1 }) {
    chomp(my $why = $@);
    if ($command eq 'apply' || $command eq 'status') {
        print STDERR "qnx-mac: couldn't check the forwards: $why\n";
        print "[]\n" if $command eq 'apply' || $json;
        exit 1;
    }
    fail("vm forward $command couldn't finish: $why");
}
exit 0;
