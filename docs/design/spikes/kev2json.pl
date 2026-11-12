#!/usr/bin/perl
# The trace spike's converter (docs/design/trace.md): reads what the SDP's traceprinter prints for a
# .kev file with -n -p 'E %c %C %Z|%z|' (one line per event: the 64-bit cycle count in hex, the
# CPU, the class, the event, then the event's name:value parameters) and writes the Chrome Trace
# Event Format (JSON), which ui.perfetto.dev and chrome://tracing open. It reads only traceprinter's
# documented output, never the .kev file.
#
#   traceprinter -n -p 'E %c %C %Z|%z|' -f trace.kev | perl kev2json.pl > trace.json
#
# What it writes:
# - a track per thread, named after its process and thread, with one slice per thread state
#   (RUNNING, READY, MUTEX, REPLY, RECEIVE, ...) named with the thread's priority: "RUNNING 30";
# - a "CPUs" process with a track per CPU showing which thread ran;
# - flow arrows from a message's sender to its receiver, and from the reply back to the sender;
# - instants for pulses, signals, interrupts, user events (with their string) and kernel calls.
use strict;
use warnings;
no warnings "portable";    # 64-bit cycle counts in hex
use JSON::PP;

my $json = JSON::PP->new->canonical;
my ($cps, $first, %proc, %thread, %state, %oncpu, %running, %flow);
my $flows = 0;
my $kernel_calls = !grep { $_ eq '--no-kernel-calls' } @ARGV;
my $CPU_PID = 0;    # QNX process IDs start at 1, so 0 is free for the CPU tracks.

my @out;
sub emit { push @out, $_[0] }
sub us { sprintf '%.3f', ($_[0] - $first) * 1e6 / $cps }

sub params {
  my %p;
  # name:value pairs; a value is a quoted string or runs to the next space.
  while ($_[0] =~ /([\w\[\]>()-]+):("(?:[^"\\]|\\.)*"|\S+)/g) {
    my ($k, $v) = ($1, $2);
    $v =~ s/^"(.*)"$/$1/s;
    $v =~ s/,$//;
    $p{$k} = $v;
  }
  return \%p;
}

# A user event's string: traceprinter shows STR:"..." unless the string fills its words exactly,
# with no room for the terminating zero; then the words d0, d1, ... hold it, little-endian.
sub user_string {
  my ($p) = @_;
  return $p->{STR} if defined $p->{STR} && length $p->{STR};
  my $s = '';
  for (my $i = 0; defined $p->{"d$i"}; $i++) { $s .= pack 'V', hex $p->{"d$i"} }
  $s =~ s/\0.*//s;
  return $s =~ /^[[:print:]]+$/ ? $s : undef;
}

sub close_state {
  my ($key, $ts) = @_;
  my $s = delete $state{$key} or return;
  my ($pid, $tid) = split /:/, $key;
  emit({ph => 'X', pid => $pid + 0, tid => $tid + 0, ts => us($s->{start}) + 0,
    dur => (us($ts) - us($s->{start})) + 0, name => $s->{name}, cat => 'state', args => $s->{args}});
}

sub close_cpu {
  my ($cpu, $ts) = @_;
  my $s = delete $oncpu{$cpu} or return;
  emit({ph => 'X', pid => $CPU_PID, tid => $cpu + 1, ts => us($s->{start}) + 0,
    dur => (us($ts) - us($s->{start})) + 0, cat => q(cpu),
    args => {pid => $s->{pid} + 0, tid => $s->{tid} + 0}});
}

sub label {
  my ($pid, $tid) = @_;
  my $p = $proc{$pid} // "pid $pid";
  $p =~ s{.*/}{};
  return "$p/" . ($thread{"$pid:$tid"} // "tid $tid");
}

# The thread running on a CPU, which is the one an event without a pid and tid belongs to.
sub current { my $r = $running{$_[0]}; return $r ? @$r : ($CPU_PID, $_[0] + 1) }

my %cpus;
my $last = 0;
while (my $line = <STDIN>) {
  $cps = $1 if $line =~ /TRACE_CYCLES_PER_SEC::\s*(\d+)/;
  next unless $line =~ /^E ([0-9a-f]+) (\d+) (\S+)\s*\|([^|]*)\|\s*(.*)$/;
  my ($ts, $cpu, $class, $event, $rest) = (hex $1, $2 + 0, $3, $4, $5);
  die "kev2json: no TRACE_CYCLES_PER_SEC in traceprinter's header\n" unless $cps;
  $first //= $ts;
  $last = $ts if $ts > $last;
  $cpus{$cpu} = 1;
  my $p = params($rest);
  $event =~ s/\s+$//;

  if ($class eq 'PROCESS') {
    $proc{$p->{pid}} = $p->{name} if $event =~ /^PROCCREATE_NAME/ && defined $p->{name};
    $thread{"$p->{pid}:$p->{tid}"} = $p->{name} if $event eq 'PROCTHREAD_NAME';
    next;
  }
  if ($class eq 'THREAD') {
    my $key = "$p->{pid}:$p->{tid}";
    my $st = $event =~ s/^TH//r;
    next if $st eq 'CREATE';
    close_state($key, $ts);
    next if $st eq 'DESTROY' || $st eq 'DEAD';
    my $name = defined $p->{priority} ? "$st $p->{priority}" : $st;
    $state{$key} = {start => $ts, name => $name,
      args => {cpu => $cpu, (defined $p->{priority} ? (priority => $p->{priority} + 0) : ())}};
    if ($st eq 'RUNNING') {
      close_cpu($cpu, $ts);
      $oncpu{$cpu} = {start => $ts, pid => $p->{pid}, tid => $p->{tid}};
      $running{$cpu} = [$p->{pid}, $p->{tid}];
    }
    next;
  }
  my ($pid, $tid) = current($cpu);
  if ($class eq 'COMM') {
    # SND_MESSAGE names the receiving process and the rcvid it will see; REC_MESSAGE that rcvid
    # again, in the receiver; REPLY_MESSAGE the thread the reply goes to.
    if ($event eq 'SND_MESSAGE' && defined $p->{rcvid}) {
      my $id = ++$flows;
      $flow{"rcv:$p->{rcvid}"} = $id;
      $flow{"reply:$pid:$tid"} = [$id, $p->{rcvid}];
      emit({ph => 'i', s => 't', pid => $pid + 0, tid => $tid + 0, ts => us($ts) + 0, name => 'send', cat => 'ipc', args => $p});
      emit({ph => 's', id => $id, pid => $pid + 0, tid => $tid + 0, ts => us($ts) + 0, name => 'message', cat => 'ipc'});
    } elsif ($event eq 'REC_MESSAGE' && defined(my $id = delete $flow{"rcv:$p->{rcvid}"})) {
      emit({ph => 'i', s => 't', pid => $pid + 0, tid => $tid + 0, ts => us($ts) + 0, name => 'receive', cat => 'ipc', args => $p});
      emit({ph => 'f', bp => 'e', id => $id, pid => $pid + 0, tid => $tid + 0, ts => us($ts) + 0, name => 'message', cat => 'ipc'});
    } elsif ($event eq 'REPLY_MESSAGE' && defined(my $r = delete $flow{"reply:$p->{pid}:$p->{tid}"})) {
      my $id = ++$flows;
      emit({ph => 'i', s => 't', pid => $pid + 0, tid => $tid + 0, ts => us($ts) + 0, name => 'reply', cat => 'ipc', args => $p});
      emit({ph => 's', id => $id, pid => $pid + 0, tid => $tid + 0, ts => us($ts) + 0, name => 'reply', cat => 'ipc'});
      emit({ph => 'f', bp => 'e', id => $id, pid => $p->{pid} + 0, tid => $p->{tid} + 0, ts => us($ts) + 0.001, name => 'reply', cat => 'ipc'});
    } else {
      emit({ph => 'i', s => 't', pid => $pid + 0, tid => $tid + 0, ts => us($ts) + 0, name => lc $event, cat => 'ipc', args => $p});
    }
    next;
  }
  if ($class eq 'USREVENT') {
    my ($n) = $event =~ /(\d+)/;
    my $s = user_string($p);
    emit({ph => 'i', s => 't', pid => $pid + 0, tid => $tid + 0, ts => us($ts) + 0,
      name => defined $s ? "user $n: $s" : "user $n", cat => 'user', args => $p});
    next;
  }
  if ($class eq 'INTERRUPT' || $class =~ /^INT/) {
    emit({ph => 'i', s => 't', pid => $CPU_PID, tid => $cpu + 1, ts => us($ts) + 0,
      name => "interrupt " . ($p->{intr_id} // $event), cat => 'interrupt', args => $p});
    next;
  }
  if ($class eq 'KER_CALL' && $kernel_calls) {
    emit({ph => 'i', s => 't', pid => $pid + 0, tid => $tid + 0, ts => us($ts) + 0,
      name => $event =~ s{/\d+$}{}r, cat => 'kernel', args => $p});
    next;
  }
}
die "kev2json: no events: is this traceprinter -n -p 'E %c %C %Z|%z|' output?\n" unless defined $first;
close_state($_, $last) for sort keys %state;
close_cpu($_, $last) for sort keys %oncpu;

my @meta = ({ph => 'M', pid => $CPU_PID, name => 'process_name', args => {name => 'CPUs'}},
  {ph => 'M', pid => $CPU_PID, name => 'process_sort_index', args => {sort_index => -1}});
push @meta, {ph => 'M', pid => $CPU_PID, tid => $_ + 1, name => 'thread_name', args => {name => "CPU $_"}} for sort { $a <=> $b } keys %cpus;
push @meta, {ph => 'M', pid => $_ + 0, name => 'process_name', args => {name => "$proc{$_} ($_)"}} for sort keys %proc;
for (sort keys %thread) {
  my ($pid, $tid) = split /:/;
  push @meta, {ph => 'M', pid => $pid + 0, tid => $tid + 0, name => 'thread_name', args => {name => "$thread{$_} ($tid)"}};
}
print "{\"displayTimeUnit\":\"ms\",\"traceEvents\":[\n";
# A CPU slice is named after the thread when the trace ends: a thread names itself after it starts.
$_->{name} //= label($_->{args}{pid}, $_->{args}{tid}) for grep { $_->{cat} eq q(cpu) } @out;
print join(",\n", map { $json->encode($_) } @meta, @out), "\n]}\n";
