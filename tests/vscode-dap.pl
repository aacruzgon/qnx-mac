#!/usr/bin/perl
# A Debug Adapter Protocol client for tests/vscode-core.sh: drives the Microsoft C/C++ extension's own
# adapter (OpenDebugAD7) as VS Code does, with one launch configuration, and prints what a person would
# see as lines that the test checks.
#
# Usage: vscode-dap.pl <adapter> <configuration JSON file> <transcript file> [<seconds>]
#   The configuration is a launch.json entry with VS Code's ${...} values already resolved. The
#   transcript gets every message both ways, one per line, prefixed "->" or "<-".
# It sends initialize, launch and configurationDone, waits for a stopped event (or gives up), then
# asks for the threads, the stopped thread's stack, the scopes and the variables of the frame that is
# main, and disconnects. Standard output gets lines such as:
#   event stopped reason=exception thread=1
#   frame 1 main /path/crash.c:14
#   variable main local=7
#   disconnect ok
# Exit status 0 when it got as far as disconnecting, 1 otherwise; the checks are the test's.
use strict;
use warnings;
use IPC::Open3 ();
use IO::Select ();
use JSON::PP ();
use Symbol ();
use Time::HiRes qw(time);

my ($adapter, $config_file, $transcript_file, $seconds) = @ARGV;
die "usage: vscode-dap.pl <adapter> <configuration> <transcript> [<seconds>]\n" unless defined $transcript_file;
$seconds //= 120;
$| = 1;

my $json = JSON::PP->new->utf8->canonical;
my $config = do {
    open(my $f, '<:raw', $config_file) or die "can't read $config_file: $!\n";
    local $/;
    $json->decode(<$f>);
};
open(my $transcript, '>', $transcript_file) or die "can't write $transcript_file: $!\n";
$transcript->autoflush(1);

my $err = Symbol::gensym();
my $pid = IPC::Open3::open3(my $to, my $from, $err, $adapter);
binmode $_ for $to, $from;
$to->autoflush(1);
my $select = IO::Select->new($from, $err);
my $buffer = '';
my $seq = 0;
my @queue;    # messages read but not yet taken
my $deadline = time + $seconds;

sub send_message {
    my ($message) = @_;
    my $body = $json->encode($message);
    print $transcript "-> $body\n";
    print $to 'Content-Length: ' . length($body) . "\r\n\r\n" . $body;
}

sub request {
    my ($command, $arguments) = @_;
    send_message({ seq => ++$seq, type => 'request', command => $command, arguments => $arguments // {} });
    return $seq;
}

# Reads what has arrived, waiting up to <timeout> seconds for something. Returns 0 at the adapter's end.
sub pump {
    my ($timeout) = @_;
    my @ready = $select->can_read($timeout);
    for my $fh (@ready) {
        my $n = sysread($fh, my $chunk, 65536);
        if (!$n) { $select->remove($fh); next }
        if ($fh == $err) { print $transcript "stderr: $chunk"; next }
        $buffer .= $chunk;
        while ($buffer =~ /\AContent-Length: (\d+)\r\n\r\n/ && length($buffer) >= $+[0] + $1) {
            my $body = substr($buffer, $+[0], $1);
            substr($buffer, 0, $+[0] + $1, '');
            print $transcript "<- $body\n";
            my $message = $json->decode($body);
            if ($message->{type} eq 'request') {
                # A reverse request (runInTerminal): refused, as a client without a terminal does.
                send_message({ seq => ++$seq, type => 'response', request_seq => $message->{seq},
                    command => $message->{command}, success => JSON::PP::false, message => 'not supported' });
                next;
            }
            if ($message->{type} eq 'event' && $message->{event} eq 'output') {
                my $text = $message->{body}{output} // '';
                $text =~ s/\s+\z//;
                print "output $_\n" for grep { /\S/ } split /\n/, $text;
            }
            push @queue, $message;
        }
    }
    return $select->exists($from) ? 1 : 0;
}

# Waits for the first message that <match> accepts, or until the deadline. Returns it, or undef.
sub wait_for {
    my ($match, $limit) = @_;
    my $until = $limit ? time + $limit : $deadline;
    $until = $deadline if $until > $deadline;
    while (1) {
        for my $i (0 .. $#queue) {
            if ($match->($queue[$i])) { return splice(@queue, $i, 1) }
        }
        my $left = $until - time;
        return undef if $left <= 0;
        pump($left < 0.2 ? $left : 0.2) or do { pump(0); return (grep { $match->($_) } @queue)[0] };
    }
}

sub response {
    my ($request_seq, $limit) = @_;
    my $r = wait_for(sub { $_[0]{type} eq 'response' && $_[0]{request_seq} == $request_seq }, $limit);
    if (!$r) { print "no response to request $request_seq\n"; return undef }
    if (!$r->{success}) {
        print "failed $r->{command}: " . ($r->{message} // '') . "\n";
        return undef;
    }
    return $r;
}

sub finish {
    my ($status) = @_;
    close $to;
    my $until = time + 10;
    while (time < $until) { last if waitpid($pid, POSIX::WNOHANG()) > 0; pump(0.2) }
    if (kill 0, $pid) { kill 'KILL', $pid; waitpid($pid, 0) }
    exit $status;
}
use POSIX ();

my $init = request('initialize', { clientID => 'vscode', clientName => 'Visual Studio Code', adapterID => 'cppdbg',
    pathFormat => 'path', linesStartAt1 => JSON::PP::true, columnsStartAt1 => JSON::PP::true,
    supportsVariableType => JSON::PP::true, supportsVariablePaging => JSON::PP::true,
    supportsRunInTerminalRequest => JSON::PP::false, locale => 'en' });
response($init, 30) or finish(1);
my $launch = request('launch', $config);
wait_for(sub { $_[0]{type} eq 'event' && $_[0]{event} eq 'initialized' }, 90)
    or do { print "no initialized event\n"; finish(1) };
response(request('configurationDone'), 30) or finish(1);
response($launch, 60) or finish(1);
print "launched\n";

my $stopped = wait_for(sub { $_[0]{type} eq 'event' && $_[0]{event} =~ /\A(?:stopped|terminated|exited)\z/ }, 30);
if (!$stopped || $stopped->{event} ne 'stopped') {
    print $stopped ? "event $stopped->{event}\n" : "no stopped event\n";
} else {
    my $b = $stopped->{body};
    printf "event stopped reason=%s thread=%s\n", $b->{reason} // '', $b->{threadId} // '';
    my $threads = response(request('threads'), 30);
    if ($threads) {
        printf "thread %s %s\n", $_->{id}, $_->{name} // '' for @{ $threads->{body}{threads} };
    }
    my $thread = $b->{threadId} // ($threads ? $threads->{body}{threads}[0]{id} : 1);
    my $stack = response(request('stackTrace', { threadId => $thread, startFrame => 0, levels => 20 }), 30);
    my @frames = $stack ? @{ $stack->{body}{stackFrames} } : ();
    for my $i (0 .. $#frames) {
        my $f = $frames[$i];
        (my $name = $f->{name} // '') =~ s/\(.*//s;
        printf "frame %d %s %s:%s\n", $i, $name, $f->{source} ? $f->{source}{path} // '' : '', $f->{line} // '';
    }
    my ($main) = grep { ($_->{name} // '') =~ /\Amain\b/ } @frames;
    if ($main) {
        my $scopes = response(request('scopes', { frameId => $main->{id} }), 30);
        for my $scope ($scopes ? @{ $scopes->{body}{scopes} } : ()) {
            my $vars = response(request('variables', { variablesReference => $scope->{variablesReference} }), 30) or next;
            printf "variable main %s=%s\n", $_->{name}, $_->{value} for @{ $vars->{body}{variables} };
        }
    }
}
my $disconnect = response(request('disconnect', { restart => JSON::PP::false, terminateDebuggee => JSON::PP::true }), 60);
print $disconnect ? "disconnect ok\n" : "disconnect failed\n";
finish($disconnect ? 0 : 1);
