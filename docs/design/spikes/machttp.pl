#!/usr/bin/perl
# A Mac-side HTTP service on 127.0.0.1 for the guest-to-host spike. Usage: perl machttp.pl <port> <seconds>
use IO::Socket::INET;
my $l = IO::Socket::INET->new(Listen => 5, LocalAddr => "127.0.0.1:$ARGV[0]", ReuseAddr => 1) or die "listen: $!";
$SIG{ALRM} = sub { exit 0 }; alarm $ARGV[1]; my $n = 0;
while (my $c = $l->accept) { $n++; my $req = ""; sysread($c, $req, 2048);
  my $body = "hello from the Mac, request $n from " . $c->peerhost . "\n";
  print $c "HTTP/1.0 200 OK\r\nContent-Length: " . length($body) . "\r\n\r\n$body"; close $c; }
