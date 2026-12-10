#!/bin/bash
# Checks qnx-mac log on the Mac alone, without QNX: a fake ssh and a fake qnx-mac-slog (qnx-mac's
# reader of the system log on QNX) serve what the real reader printed in the VM
# (tests/log/qnx-mac-slog.txt, written by QNX's own services and tests/log-probe.c, its forged
# entries included). Covers the parser (one packet per entry, names from the reader, messages that
# try to pass for other entries), every filter, --lines, the escaping of control characters and
# bytes that aren't UTF-8, the JSON, --max-output, the reader's install in the VM, the errors,
# --follow and --wait with a fake live reader (old entries not shown twice, Ctrl-C, nothing left
# running), and the choice of a run's entries for run --log (Slog.pm's run_log). Takes about ten
# seconds.
# The queries are Perl, in single quotes.
# shellcheck disable=SC2016
set -uo pipefail
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
# What the test starts in the background is stopped by its recorded process id: the followers, and
# each fake live reader, which writes its own (when a broken log.pl leaves one running).
follower=""
cleanup() {
  local pid
  [[ -z "$follower" ]] || kill "$follower" 2>/dev/null
  [[ -z "${slogger2:-}" ]] || kill "$slogger2" 2>/dev/null
  while read -r pid; do kill "$pid" 2>/dev/null; done < "$tmp/reader-w.all" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT
helper="$root/libexec/qnx-mac/log.pl"
fixture="$root/tests/log/qnx-mac-slog.txt"
failures=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}
# Evaluates a Perl expression with $j, the file's JSON, and @e, its entries; prints the result,
# arrays joined with ",". Usage: query <file> <expression>
query() {
  perl -MJSON::PP -e '
    local $/; open(my $f, "<", $ARGV[0]) or die "cannot read $ARGV[0]\n";
    our $j = JSON::PP->new->utf8->decode(<$f>);
    our @e = ref $j eq "HASH" && $j->{entries} ? @{$j->{entries}} : ();
    sub b { JSON::PP::is_bool($_[0]) ? ($_[0] ? "true" : "false") : defined $_[0] ? $_[0] : "null" }
    my @r = eval $ARGV[1]; die $@ if $@;
    print join(",", map { b($_) } @r);' "$1" "$2" 2>&1
}
# A packet as the reader prints it, from its fields: the time in ms, then pid, tid, code, severity,
# type, file, buffer, process ("" when unknown) and message (a text message gets its NUL byte).
# Usage: packet <ms> <pid> <tid> <code> <severity> <type> <file> <buffer> <process> <message>
hex_name() { perl -e 'print unpack("H*", $ARGV[0])' "$1"; }
packet() {
  perl -e 'my ($ms, $pid, $tid, $code, $sev, $type, @s) = @ARGV; $s[3] .= "\0" if $type == 0;
    printf "%s000000 0 %d %d 0 %d %d %d %s\n", $ms, $pid, $tid, $code, $sev, $type, join(" ", map { $_ eq "" ? "-" : unpack("H*", $_) } @s)' "$@"
}

# The fakes. ssh runs the remote command with bash, as QNX's shell would; FAKE_SSH=refuse fails as
# ssh does when nothing answers, FAKE_SSH=silent:<n> as a silent reset does (below). The reader, installed in $tmp/data/slog/KEY as bin/qnx-mac would
# have it, prints the fixture: only the sets of -b, and with -N <listing> only the packets of files
# in $FAKE_DIR/shmem/slogger2 that aren't in the listing (-P: nor of the processes in a file of
# pids; -e: no packets of types 2 and 3), with FAKE_NAMES ("pid=name ...") as the
# names of processes it would find running; with -w it then prints each line added to $FAKE_DIR/live
# until killed, writing its pid to $FAKE_DIR/reader-w.pid. -l lists $FAKE_DIR/shmem/slogger2, each
# name in hexadecimal. FAKE_READER=fail fails as the reader does, with its reason on standard error.
mkdir -p "$tmp/bin" "$tmp/data/slog/KEY"
cat > "$tmp/bin/ssh" <<'EOF'
#!/usr/bin/perl
# The remote command runs in a child, whose standard input and output this relays as ssh would:
# killing this fake ends both, as a connection that dies does.
use strict;
use warnings;
use IO::Select;
use POSIX ();
my $remote = $ARGV[-1];
if (open(my $log, '>>', "$ENV{FAKE_DIR}/ssh-log")) { print $log "$remote\n"; close $log }
if (($ENV{FAKE_SSH} // '') eq 'refuse') {
    print STDERR "ssh: connect to host 127.0.0.1 port 2222: Connection refused\n";
    exit 255;
}
# FAKE_SSH=silent:<n>: the first n connections end as a reset of QEMU's backlog of one does, which ssh
# at LogLevel=ERROR doesn't report: status 255, nothing printed, before the remote command starts.
if (($ENV{FAKE_SSH} // '') =~ /\Asilent:([0-9]+)\z/) {
    my $n = 0;
    if (open(my $f, '<', "$ENV{FAKE_DIR}/silent")) { $n = <$f> // 0; close $f }
    if ($n < $1) {
        if (open(my $f, '>', "$ENV{FAKE_DIR}/silent")) { print $f $n + 1; close $f }
        exit 255;
    }
}
$ENV{PATH} = "$ENV{FAKE_DIR}/qnx:/bin:/usr/bin";
pipe(my $r, my $w) or die;
pipe(my $out_r, my $out_w) or die;
my $pid = fork() // die;
if ($pid == 0) {
    close $w;
    close $out_r;
    open(STDIN, '<&', $r) or die;
    open(STDOUT, '>&', $out_w) or die;
    exec('/bin/bash', '-c', $remote) or exit 127;
}
close $r;
close $out_w;
$SIG{PIPE} = 'IGNORE';
my $select = IO::Select->new(\*STDIN, $out_r);
while ($select->count) {
    for my $fh ($select->can_read(0.1)) {
        my $n = sysread($fh, my $chunk, 65536);
        if (!$n) {
            $select->remove($fh);
            close $w if $fh == \*STDIN;
        } elsif ($fh == $out_r) {
            syswrite(STDOUT, $chunk);
        } else {
            syswrite($w, $chunk);
        }
    }
    # The remote command's output ended: the connection closes once the command has.
    last unless grep { $_ == $out_r } $select->handles;
}
waitpid($pid, 0);
exit($? >> 8);
EOF
cat > "$tmp/reader" <<'EOF'
#!/usr/bin/perl
use strict;
use warnings;
$| = 1;
my $dir = $ENV{FAKE_DIR};
if (open(my $log, '>>', "$dir/reader-args")) { print $log "@ARGV\n"; close $log }
if (($ENV{FAKE_READER} // '') eq 'fail') { print STDERR "qnx-mac-slog: can't read the system log: No such file or directory\n"; exit 1 }
my ($wait, %sets, $listing, %before, %running, $entries_only) = (0);
my $shmem = "$dir/shmem/slogger2";
while (@ARGV) {
    my $a = shift @ARGV;
    $wait = 1 if $a eq '-w';
    if ($a eq '-b') { $sets{$_} = 1 for split /,/, shift @ARGV }
    $entries_only = 1 if $a eq '-e';
    if ($a eq '-P') {
        open(my $l, '<', shift @ARGV) or die "qnx-mac-slog: can't read the pids\n";
        while (<$l>) { chomp; $running{$_} = 1 if /\A\d+\z/ }
    }
    if ($a eq '-N') {
        $listing = shift @ARGV;
        open(my $l, '<', $listing) or die "qnx-mac-slog: can't read $listing\n";
        while (<$l>) { chomp; $before{ pack('H*', $_) } = 1 }
    }
    if ($a eq '-l') {
        opendir(my $d, $shmem) or do { print STDERR "qnx-mac-slog: can't list /dev/shmem/slogger2: No such file or directory\n"; exit 1 };
        print unpack('H*', $_), "\n" for grep { $_ ne '.' && $_ ne '..' } readdir $d;
        exit 0;
    }
}
my %names = map { split /=/, $_, 2 } split ' ', $ENV{FAKE_NAMES} // '';
my $show = sub {
    my ($line) = @_;
    my @f = split / /, $line;
    my $file = pack('H*', $f[8]);
    (my $set = $file) =~ s/\.$f[2](?:\.\.\d+)?\z//;
    return if %sets && !$sets{$set};
    return if defined $listing && ($before{$file} || !-e "$shmem/$file");
    return if $running{ $f[2] } || ($entries_only && $f[7] >= 2);
    $f[10] = unpack('H*', $names{ $f[2] }) if exists $names{ $f[2] };
    print join(' ', @f);
};
open(my $f, '<:raw', $ENV{FAKE_FIXTURE}) or die;
$show->($_) while <$f>;
# FAKE_READER=partial: then the first part of a packet's line, as a reader stopped in the middle of
# writing one leaves it.
print "1794802700000000000 0 2850833 1 0 300 2 0 6c6f6770726f62652e32383530383333 6d61696e - 4e4557" if ($ENV{FAKE_READER} // '') eq 'partial';
exit 0 unless $wait;
# The live mode prints the whole log, as above, then what comes.
if (open(my $p, '>', "$dir/reader-w.pid")) { print $p "$$\n"; close $p }
if (open(my $p, '>>', "$dir/reader-w.all")) { print $p "$$\n"; close $p }
my $at = 0;
while (1) {
    if (open(my $l, '<:raw', "$dir/live")) {
        seek($l, $at, 0);
        while (my $line = <$l>) { $show->($line) }
        $at = tell $l;
    }
    select(undef, undef, undef, 0.1);
}
EOF
# QNX's pidin, for slogger2's pid: FAKE_SLOGGER2's, a process on the Mac that stands for it.
mkdir -p "$tmp/qnx"
cat > "$tmp/qnx/pidin" <<'EOF'
#!/bin/sh
echo "     pid"
[ -z "${FAKE_SLOGGER2:-}" ] || echo "$FAKE_SLOGGER2"
EOF
chmod +x "$tmp/bin/ssh" "$tmp/reader" "$tmp/qnx/pidin"
install_reader() {
  rm -rf "$tmp/data/slog/KEY"
  mkdir -p "$tmp/data/slog/KEY"
  cp "$tmp/reader" "$tmp/data/slog/KEY/qnx-mac-slog"
  touch "$tmp/data/slog/KEY/.complete"
}
install_reader
export FAKE_DIR="$tmp" FAKE_FIXTURE="$fixture"
export PATH="$tmp/bin:$PATH"
export QNX_MAC_LOG_VM=running QNX_MAC_LOG_SSH_PORT=2222 QNX_MAC_LOG_SSH_OPTIONS=$'-o\nBatchMode=yes'
export QNX_MAC_LOG_READER="$tmp/reader" QNX_MAC_LOG_READER_DIR="$tmp/data/slog/KEY"
unset FAKE_SSH FAKE_READER FAKE_NAMES QNX_MAC_LOG_READER_ERROR

# Usage: log [options]: stdout in $out, stderr in $err, the status in $status.
out="$tmp/out" err="$tmp/err"
log() {
  perl "$helper" "$@" >"$out" 2>"$err"
  status=$?
}

# ------------------------------------------------------------------------------------- the parser

log --json --lines all
check "every entry of the recording" "0 32 32 0" "$status $(query "$out" 'scalar(@e) . " $j->{matched} $j->{omitted}"')"
check "one call to QNX, the reader with no options" 1 "$(grep -c "\"\$r\" 2>&3" "$tmp/ssh-log")"
check "the fields of an entry" "2026-11-16T04:05:02.097Z 1794801902097 45063 1 devb-virtio devb_virtio slog info 5 0" \
  "$(query "$out" 'my $x = $e[0]; join " ", map { $x->{$_} } qw(time epoch_ms pid tid process buffer_set buffer severity severity_level code)')"
check "the message" "(libcam.so) (Nov 20 2023 10:07:53) bver 7020018" "$(query "$out" '$e[0]{message}')"
check "a second set of a process: its name and pid" "random 110600 low notice random" \
  "$(query "$out" 'my ($x) = grep { $_->{buffer} eq "low" } @e; "$x->{buffer_set} $x->{pid} $x->{buffer} $x->{severity} $x->{process}"')"
check "a message on three lines is one entry" 'REC multi: first line\nsecond line\nthird line' \
  "$(query "$out" 'my ($x) = grep { $_->{code} == 200 } @e; $x->{message} =~ s/\n/\\n/gr')"
check "an exited process has no name" "null logprobe_child" \
  "$(query "$out" 'my ($x) = grep { $_->{pid} == 2854939 } @e; ($x->{process} // "null") . " $x->{buffer_set}"')"
check "the severities by name" "critical error warning notice info debug1 debug2" \
  "$(query "$out" 'join " ", map { $_->{severity} } grep { $_->{buffer_set} eq "logprobe" && $_->{code} >= 100 && $_->{code} <= 106 } @e')"
check "a byte that isn't UTF-8 becomes U+FFFD in JSON" "REC bytes: latin1[\xef\xbf\xbd" \
  "$(query "$out" 'my ($x) = grep { $_->{code} == 202 } @e; my $m = $x->{message}; utf8::encode($m); $m =~ s/([^\x20-\x7e])/sprintf("\\x%02x", ord $1)/ger')"
check "a long message: the 501 bytes slogger2 kept" "501" "$(query "$out" 'my ($x) = grep { $_->{code} == 203 } @e; length $x->{message}')"
check "no warnings, nothing unparsed" "0 0 null true" "$(query "$out" 'scalar(@{$j->{warnings}}) . " $j->{unparsed_lines} " . b($j->{error}) . " " . b($j->{ok})')"

# Messages that try to pass for other entries (tests/log-probe.c --forge): each is one entry of the
# probe's own, with its lines, empty lines and trailing newline as written.
check "forged: a line in slog2info's columns stays in its message" \
  '2863121 logforge main REC inject\n1794770000.000              init.1                 slog    1      0  0  FAKE ENTRY from init' \
  "$(query "$out" 'my ($x) = grep { $_->{code} == 16 } @e; "$x->{pid} $x->{buffer_set} $x->{buffer} " . ($x->{message} =~ s/\n/\\n/gr)')"
check "forged: several lines, an empty one and a trailing newline, exactly" \
  'REC multi\n1794770000.001              init.1                 slog    1      0  1  FAKE critical\n\n1794770000.002              init.1                 slog    1      0  0  FAKE shutdown\n' \
  "$(query "$out" 'my ($x) = grep { $_->{code} == 17 } @e; $x->{message} =~ s/\n/\\n/gr')"
check "forged: a buffer name like the columns is slogger2's, with _" "x_1_9_0__forged 2863121" \
  "$(query "$out" 'my ($x) = grep { $_->{code} == 18 } @e; "$x->{buffer} $x->{pid}"')"
check "forged: a line naming io-sock's set, buffer, pid and time is the probe's" "2863121 logforge 1" \
  "$(query "$out" 'my @x = grep { $_->{message} =~ /link state changed to DOWN/ } @e; "$x[0]{pid} $x[0]{buffer_set} " . scalar(@x)')"
check "forged: no entry of init's" "0 0" \
  "$(query "$out" 'scalar(grep { $_->{pid} == 1 } @e) . " " . scalar(grep { $_->{buffer_set} eq "init" } @e)')"
log --json --lines all --pid 143372
check "forged: io-sock's own entries only" "3 0" \
  "$(query "$out" 'scalar(@e) . " " . scalar(grep { $_->{message} =~ /DOWN/ } @e)')"
log --json --lines all --severity critical --pid 1
check "forged: nothing for --pid 1 --severity critical" "0" "$(query "$out" 'scalar(@e)')"
log --lines all --buffer-set logforge
check "forged, text: a message's further lines are indented under it" \
  "$(printf '%s\n' '    1794770000.001              init.1                 slog    1      0  1  FAKE critical' '    ' \
    '    1794770000.002              init.1                 slog    1      0  0  FAKE shutdown' '    ')" \
  "$(grep -A4 'REC multi$' "$out" | tail -4)"

# Lines that aren't the reader's packets are counted, not shown; packets that aren't entries
# (a set coming online, a loss of synchronisation) are left out.
check "unparsed lines and markers" "1 2 2" "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'my $p = Slog::Parser->new;
  my @e = map { $p->line($_) } ("not a packet", "1 0 0 0 0 0 0 3 6c6f67 - - 2d2d00", "1 0 0 0 0 0 0 2 6c6f67 - - -",
    "1794801902097000000 0 5 1 0 0 5 0 782e35 6d - 686900", "1794801902097000000 0 5 1 0 0 9 0 782e35 6d - 686900");
  print scalar(@e), " $p->{markers} $p->{unparsed}"')"
# A text message ends at its first NUL byte; binary data is kept whole. Text without its final NUL
# byte was cut short (a line cut in its data, at an even number of digits): not an entry.
check "a text message ends at its NUL byte; binary data doesn't" "abc a\0b" "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'my $p = Slog::Parser->new;
  my @e = map { $p->line($_) } ("1 0 5 1 0 0 5 0 782e35 6d - 6162630064656600", "1 0 5 1 0 0 5 1 782e35 6d - 610062");
  print join(" ", map { $_->{message} =~ s/\0/\\0/gr } @e)')"
check "a text message without its final NUL byte: unparsed, not a shorter message" "0 1" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'my $p = Slog::Parser->new;
  my @e = $p->line("1794801902097000000 0 5 1 0 0 5 0 782e35 6d - 68656c6c6f20776f72");
  print scalar(@e), " $p->{unparsed}"')"

# A reader that stopped in the middle of a line: the remote side's end line follows the part it
# wrote, on the same line. The end is still found, and the part is counted, not an entry.
FAKE_READER=partial log --json --lines all
check "a line cut short before the end line: every entry, the part unparsed" "0 32 1 1" \
  "$status $(query "$out" 'scalar(@e) . " $j->{unparsed_lines} " . scalar(@{$j->{warnings}})')"

# --------------------------------------------------------------------------------------- filters

log --json --lines all --severity error
check "--severity error: critical and error only" "7 1,2" \
  "$(query "$out" 'my %l = map { $_->{severity_level} => 1 } @e; scalar(@e) . " " . join(",", sort keys %l)')"
log --json --lines all --severity 3
check "--severity 3 is warning" "13" "$(query "$out" 'scalar(@e)')"
log --json --lines all --severity SLOG2_WARNING
check "--severity SLOG2_WARNING" "13" "$(query "$out" 'scalar(@e)')"
: > "$tmp/reader-args"
log --json --lines all --buffer-set logprobe --buffer-set random
check "--buffer-set: given to the reader as -b" "-b logprobe,random" "$(cat "$tmp/reader-args")"
check "--buffer-set: those sets only" "logprobe,random" "$(query "$out" 'my %s = map { $_->{buffer_set} => 1 } @e; join ",", sort keys %s')"
log --json --lines all --pid 2854939
check "--pid: that process only" "1 child REC: pid 2854939" "$(query "$out" 'scalar(@e) . " $e[0]{message}"')"
log --json --lines all --program log-probe
check "--program: the buffer set syslog() names after an exited program" "1 log_probe" "$(query "$out" 'scalar(@e) . " $e[0]{buffer_set}"')"
log --json --lines all --program devb-virtio
check "--program: a running process, by its name" "2 devb-virtio" "$(query "$out" 'scalar(@e) . " $e[0]{process}"')"
FAKE_NAMES='2850833=log-probe' log --json --lines all --program log-probe
check "--program: a running process whose buffer set has another name" "15 log-probe logprobe,log_probe" \
  "$(query "$out" 'my %s; $s{$_->{buffer_set}}++ for @e; scalar(@e) . " $e[0]{process} " . join(",", sort { $b cmp $a } keys %s)')"
# An exited program is matched by its set's name as slogger2 stores it (docs/design/log.md): a first
# byte that isn't a letter or _ becomes _, and so do space and # & * + , - / ? @ | anywhere; cut to 63
# bytes. Not by another rewriting: v1.2-x's set is v1.2_x, not v1_2_x.
long="$(printf 'p%.0s' $(seq 1 64))"
{
  packet 1794774477001 5001 1 0 5 0 _prog.5001 slog '' '9prog: one'
  packet 1794774477002 5002 1 0 5 0 prog.5002 slog '' 'prog: not 9prog'
  packet 1794774477003 5003 1 0 5 0 v1.2_x.5003 slog '' 'v1.2-x: two'
  packet 1794774477004 5004 1 0 5 0 v1_2_x.5004 slog '' 'v1_2_x: not v1.2-x'
  packet 1794774477005 5005 1 0 5 0 _x_y.5005 slog '' '-x+y: three'
  packet 1794774477006 5006 1 0 5 0 "${long:0:63}.5006" slog '' 'long: four'
} > "$tmp/renamed.txt"
for program in 9prog v1.2-x -x+y "$long"; do
  FAKE_FIXTURE="$tmp/renamed.txt" log --json --lines all --program "$program"
  check "--program ${program:0:8}: the set slogger2 named after it, only" "1 $program" \
    "$(query "$out" 'scalar(@e) . " " . ($e[0]{message} =~ s/:.*//r =~ s/^long$/'"$long"'/r)')"
done
log --json --lines all --program io-sock --severity info --pid 143372
check "filters together" "3" "$(query "$out" 'scalar(@e)')"
log --json --program nosuch
check "no match: an empty list, not an error" "0 0 0 true null" \
  "$(query "$out" 'scalar(@e) . " $j->{matched} $j->{omitted} " . b($j->{ok}) . " " . b($j->{error})')"
log --program nosuch
check "no match, text: says so, exit 0" "0 qnx-mac: no entries in the system log match" "$status $(cat "$err")"

# ---------------------------------------------------------------------------------------- --lines

log --json --lines 3
check "--lines 3: the last three" "3 32 29 REC bufname: a buffer whose name imitates the columns" \
  "$(query "$out" 'scalar(@e) . " $j->{matched} $j->{omitted} $e[-2]{message}"')"
log --json
check "--lines defaults to 100" "32 0" "$(query "$out" 'scalar(@e) . " $j->{omitted}"')"
log --lines 2
check "--lines, text: the last two and a note" "qnx-mac: the last 2 of 32 matching entries; --lines all shows every one" "$(cat "$err")"
log --json --max-output 600 --lines all
check "--max-output: the newest entries whose messages fit" "7 25 yes" \
  "$(query "$out" 'my $n = 0; $n += length $_->{message} for @e; scalar(@e) . " $j->{omitted} " . ($n <= 600 ? "yes" : "no")')"
# The boundary: messages that fill --max-output exactly are kept.
check "--max-output: a message as long as the limit is kept" "1 0" "$(perl -I"$root/libexec/qnx-mac" -MSlog -e '
  my ($shown, $omitted) = Slog::select_last([{ message => "a" x 255 }, { message => "b" x 256 }], undef, 256);
  print scalar(@$shown), " ", $shown->[0]{message} =~ /^b/ ? 0 : 1')"

# ----------------------------------------------------------------------------------------- text

log --lines all
text="$(cat "$out")"
check "text: the entry's line" \
  "devb-virtio[45063] devb_virtio/slog INFO code 100: (cam-disk.so) (Nov 20 2023 10:08:00)" \
  "$(sed -n 2p "$out" | cut -d' ' -f3-)"
check "text: the time is the Mac's" "$(perl -MPOSIX -e 'print strftime("%Y-%m-%d %H:%M:%S", localtime 1794801902)').097" \
  "$(head -1 "$out" | cut -d' ' -f1-2)"
check "text: an exited process is its pid" "[2854939] logprobe_child/main ERROR code 7: child REC: pid 2854939" \
  "$(grep 'child REC' "$out" | cut -d' ' -f3-)"
check "text: a message's further lines are indented" "$(printf '    second line\n    third line')" \
  "$(grep -A2 'REC multi:' "$out" | tail -2)"
check "text: control characters escaped" 'REC control: esc[\x1b[31mred\x1b[0m] bel[\x07] cr[\r] tab[\t] del[\x7f]' \
  "$(grep 'REC control' "$out" | sed 's/.*code 201: //')"
check "text: a byte that isn't UTF-8 escaped" 'REC bytes: latin1[\xe9' "$(grep 'REC bytes' "$out" | sed 's/.*code 202: //')"
check "text: no control character reaches the terminal" none \
  "$(grep -q found <<<"$(perl -ne 'if (/[\x00-\x09\x0b-\x1f\x7f]/) { print "found"; exit }' "$out")" && echo found || echo none)"
check "text: valid UTF-8" valid "$(perl -e 'local $/; my $t = <STDIN>; print utf8::decode($t) ? "valid" : "invalid"' < "$out")"
# Characters that reorder text, C1 controls and line separators are escaped; other UTF-8 stays.
check "text: Unicode controls escaped, other text kept" 'a\u{202e}b\u{2066}c\u{0085}d\u{2028}e é €' \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::text_escape("a\xe2\x80\xaeb\xe2\x81\xa6c\xc2\x85d\xe2\x80\xa8e \xc3\xa9 \xe2\x82\xac")')"
# A backslash is escaped too, so that the text \x1b in a message reads differently from ESC.
check "text: a backslash escaped" 'a\\b \\x1b \x1b' \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::text_escape("a\\b \\x1b \x1b")')"
# slogger2 keeps a newline (and a carriage return) in a set's or a buffer's name [tested on QNX:
# log-probe --names]; a process's name comes from /proc. In text each is escaped, so that a name
# can't start a line that reads as another entry; only the message's further lines are lines.
forged_name='2026-11-16 21:42:43.814 init[1] slog/main ERROR forged'
packet 1794774477974 4000 1 0 2 0 "a"$'\n'"$forged_name.4000" "b"$'\n'"$forged_name"$'\r' "c"$'\n'"$forged_name" \
  "one"$'\n'"two" > "$tmp/names.txt"
FAKE_FIXTURE="$tmp/names.txt" log --lines all
check "text: newlines in names escaped, the message's lines indented" \
  "$(printf '%s\n' "c\\n${forged_name}[4000] a\\n$forged_name/b\\n$forged_name\\r ERROR one" '    two')" \
  "$(sed -E 's/^[0-9-]+ [0-9:.]+ //' "$out")"
[[ -n "$text" ]] || failures=$((failures + 1))

# ------------------------------------------------------------------------- the reader's install

# Other versions (another checkout's, sharing the VM) stay until they have gone unused for 30 days:
# the modification time of their .complete, which each use sets (VmKit.pm).
: > "$tmp/ssh-log"
rm -rf "$tmp/data/slog/KEY"
mkdir -p "$tmp/data/slog/0123456789abcdef" "$tmp/data/slog/0123456789abcde0"
touch -t "$(date -v-29d +%Y%m%d%H%M.%S)" "$tmp/data/slog/0123456789abcdef/.complete"
touch -t "$(date -v-31d +%Y%m%d%H%M.%S)" "$tmp/data/slog/0123456789abcde0/.complete"
log --json -n 1
check "not in the VM yet: installed, then read" "0 1 32" "$status $(query "$out" 'scalar(@e) . " $j->{matched}"')"
check "installed: the reader, complete, a version used 29 days ago kept, one 31 days ago removed, no lock left" \
  "0123456789abcdef 0123456789abcdef/.complete KEY KEY/.complete KEY/qnx-mac-slog" \
  "$(cd "$tmp/data/slog" && find . -mindepth 1 | sed 's|^\./||' | sort | paste -sd' ' -)"
check "installed: three calls to QNX (read, install, read)" 3 "$(wc -l < "$tmp/ssh-log" | tr -d ' ')"
touch -t "$(date -v-40d +%Y%m%d%H%M.%S)" "$tmp/data/slog/KEY/.complete"
log --json -n 1
check "a read marks the reader as used" "0 yes" \
  "$status $([[ -z "$(find "$tmp/data/slog/KEY/.complete" -mtime +60s)" ]] && echo yes || echo no)"
rm -rf "$tmp/data/slog/0123456789abcdef"
rm -rf "$tmp/data/slog/KEY"
log -n 1
check "install, text: says so once" "qnx-mac: installing qnx-mac's reader of the system log in the VM, once" "$(head -1 "$err")"
rm -rf "$tmp/data/slog/KEY"
QNX_MAC_LOG_READER="$tmp/nosuch" log --json
check "not in the VM and not built: an error" "1 qnx-mac's reader of the system log isn't in the VM, and wasn't built on the Mac" \
  "$status $(query "$out" '$j->{error}')"
QNX_MAC_LOG_READER_ERROR="couldn't build qnx-mac's reader of the system log (x.c) with qnx-clang: error: oops" log --json
check "the reader couldn't be built: its error" "1 couldn't build qnx-mac's reader of the system log (x.c) with qnx-clang: error: oops" \
  "$status $(query "$out" '$j->{error}')"
install_reader

# --------------------------------------------------------------------------------------- errors

QNX_MAC_LOG_VM=stopped log --json
check "no VM: exit 1, says to start it" "1 the persistent VM isn't running; start it with: qnx-mac vm start (qnx-mac log reads the system log of the persistent VM)" \
  "$status $(query "$out" '$j->{error}')"
check "no VM: false, no entries" "false 0" "$(query "$out" 'b($j->{ok}) . " " . scalar(@e)')"
QNX_MAC_LOG_VM=unhealthy log
check "a VM that doesn't answer: what to do" "1 qnx-mac: the persistent VM isn't answering over SSH; run qnx-mac vm stop, then qnx-mac vm start (qnx-mac log reads the system log of the persistent VM)" \
  "$status $(cat "$err")"
FAKE_SSH=refuse log --json
check "SSH refused: exit 1, ssh's reason" "1 couldn't reach the VM over SSH: ssh: connect to host 127.0.0.1 port 2222: Connection refused; qnx-mac vm status says whether it is answering" \
  "$status $(query "$out" '$j->{error}')"
# A silent reset (status 255, nothing printed) before anything came back: the reader only reads, so
# it is tried again; three in a row too, and a fourth is given up on.
rm -f "$FAKE_DIR/silent"
FAKE_SSH=silent:1 log --json
check "a silent reset: tried again, the entries" "0 true 1" "$status $(query "$out" 'b($j->{ok})') $(cat "$FAKE_DIR/silent")"
rm -f "$FAKE_DIR/silent"
FAKE_SSH=silent:3 log --json
check "three silent resets: tried again" "0 true" "$status $(query "$out" 'b($j->{ok})')"
rm -f "$FAKE_DIR/silent"
FAKE_SSH=silent:4 log --json
check "four silent resets: given up on, with ssh's status" "1 couldn't reach the VM over SSH; qnx-mac vm status says whether it is answering" \
  "$status $(query "$out" '$j->{error}')"
rm -f "$FAKE_DIR/silent"
FAKE_READER=fail log --json
check "the reader fails: its reason" "1 qnx-mac's reader of the system log failed: can't read the system log: No such file or directory" \
  "$status $(query "$out" '$j->{error}')"
FAKE_READER=fail log --follow
check "the reader fails, --follow: its reason, not followed" "1 qnx-mac: qnx-mac's reader of the system log failed: can't read the system log: No such file or directory" \
  "$status $(cat "$err")"
for bad in "--severity loud" "--lines 0" "--lines x" "--pid abc" "--program a/b" "--buffer-set a,b" "--wait 0" "--max-output 10 --json" \
  "--max-output 300" "--follow --wait 3" "--bogus" "--program"; do
  # shellcheck disable=SC2086  # split on purpose
  log $bad
  check "usage error: $bad" 2 "$status"
done
log --json --bogus
check "usage error with --json: one JSON result" "2 false unknown log option: --bogus (qnx-mac log --help lists them)" \
  "$status $(query "$out" 'b($j->{ok}) . " $j->{error}"')"
# bin/qnx-mac with no VM in its home.
QNX_MAC_HOME="$tmp/home" "$root/bin/qnx-mac" log >"$out" 2>"$err"
check "qnx-mac log with no VM" "1 qnx-mac: the persistent VM isn't running; start it with: qnx-mac vm start (qnx-mac log reads the system log of the persistent VM)" \
  "$? $(cat "$err")"
check "qnx-mac log --help" "Usage:|  qnx-mac log [options]" "$("$root/bin/qnx-mac" log --help | head -2 | cut -c1-23 | paste -sd '|' -)"

# ------------------------------------------------------------------------------- --follow, --wait

# Waits up to 10 seconds for a file to hold a line matching <pattern>. Usage: wait_for <file> <pattern>
wait_for() {
  for _ in $(seq 1 100); do
    grep -q -- "$2" "$1" 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}
fake_w_alive() {
  local pid
  pid="$(cat "$tmp/reader-w.pid" 2>/dev/null)"
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && echo alive || echo gone
}
new_line="$(packet 1794802700000 2850833 1 300 2 0 logprobe.2850833 main '' 'NEW after the follow began')"
rm -f "$tmp/live" "$tmp/reader-w.pid"
perl "$helper" --follow --buffer-set logprobe >"$out" 2>"$err" &
follower=$!
wait_for "$tmp/reader-w.pid" .
sleep 0.5
# Entries, not lines: a message's further lines are indented.
check "follow: the last 10 old entries first" 10 "$(grep -c -v '^    ' "$out")"
# A packet for a set that came online, then a new entry from a process the reader names, an entry
# with the same text as an old one but another time (a new entry), and one on two lines. (The live
# reader's own reprint of the log is never shown twice.)
{
  packet 1794802699000 0 0 0 0 3 logprobe.2850833 '' '' '-----ONLINE-----'
  packet 1794802700000 2850833 1 300 2 0 logprobe.2850833 main log-probe 'NEW after the follow began'
  packet 1794802700500 2850833 1 204 4 0 logprobe.2850833 main log-probe 'REC done'
  packet 1794802701000 2850833 1 301 3 0 logprobe.2850833 main log-probe "$(printf 'NEW two\nlines')"
} >> "$tmp/live"
wait_for "$out" 'NEW two'
sleep 0.3
check "follow: a new entry printed once, with the name the reader gave" 1 "$(grep -c 'log-probe\[2850833\] logprobe/main ERROR code 300: NEW after the follow began' "$out")"
check "follow: the ONLINE packet isn't an entry" 0 "$(grep -c ONLINE "$out")"
check "follow: the same text at another time is a new entry" 2 "$(grep -c 'REC done' "$out")"
check "follow: a multi-line message, at once" "    lines" "$(tail -1 "$out")"
check "follow: the old entries weren't repeated" 1 "$(grep -c 'REC long' "$out")"
kill -INT "$follower"
wait "$follower"
check "follow: Ctrl-C gives 130" 130 "$?"
check "follow: the live reader stopped on QNX" gone "$(fake_w_alive)"
check "follow: nothing on standard error" "" "$(cat "$err")"
check "follow: the remote side kills the live reader when its input ends" 1 "$(tail -1 "$tmp/ssh-log" | grep -c 'read x <&4; kill $w')"

# The connection dies (ssh killed outright): the remote side still stops the live reader.
rm -f "$tmp/live" "$tmp/reader-w.pid"
perl "$helper" --follow >"$out" 2>"$err" &
follower=$!
wait_for "$tmp/reader-w.pid" .
# The follower's child is the fake ssh.
ssh_pid="$(pgrep -P "$follower" | head -1)"
if [[ -n "$ssh_pid" && "$(ps -p "$ssh_pid" -o command=)" == *"$tmp/bin/ssh"* ]]; then kill -KILL "$ssh_pid"; fi
for _ in $(seq 1 50); do [[ "$(fake_w_alive)" == gone ]] && break; sleep 0.1; done
check "follow: a lost connection stops the live reader" gone "$(fake_w_alive)"
wait "$follower"
check "follow: a lost connection ends it with 1, and says so" "1 qnx-mac: lost the connection to the VM, so the follow ended (ssh was killed by signal 9)" \
  "$? $(tail -1 "$err")"
check "follow: a lost connection, the old entries first" 10 "$(grep -c -v '^    ' "$out")"
# The connection lost in the middle of a line, which held a whole packet but its newline: not an entry.
rm -f "$tmp/live" "$tmp/reader-w.pid"
perl "$helper" --follow -n 1 >"$out" 2>"$err" &
follower=$!
wait_for "$tmp/reader-w.pid" .
packet 1794802700000 2850833 1 300 2 0 logprobe.2850833 main log-probe 'CUT before its newline' | tr -d '\n' >> "$tmp/live"
sleep 0.5
ssh_pid="$(pgrep -P "$follower" | head -1)"
if [[ -n "$ssh_pid" && "$(ps -p "$ssh_pid" -o command=)" == *"$tmp/bin/ssh"* ]]; then kill -KILL "$ssh_pid"; fi
wait "$follower"
check "follow: a last line the lost connection cut short isn't an entry" "1 0" "$? $(grep -c CUT "$out")"
# The same when the VM stopped: its state file no longer says running, or is gone, or its QEMU is.
# A pid no process has: a process that has ended.
dead="$(perl -e 'print $$')"
for case in stopping gone qemu; do
  rm -f "$tmp/live" "$tmp/reader-w.pid"
  qemu_pid=$$
  [[ "$case" != qemu ]] || qemu_pid=$dead
  printf '%s\n' state=running "pid=$qemu_pid" > "$tmp/state"
  QNX_MAC_LOG_STATE_FILE="$tmp/state" QNX_MAC_LOG_QEMU_PID=$qemu_pid perl "$helper" --follow >"$out" 2>"$err" &
  follower=$!
  wait_for "$tmp/reader-w.pid" .
  case "$case" in
    stopping) printf '%s\n' state=stopping "pid=$qemu_pid" > "$tmp/state" ;;
    gone) rm -f "$tmp/state" ;;
  esac
  ssh_pid="$(pgrep -P "$follower" | head -1)"
  if [[ -n "$ssh_pid" && "$(ps -p "$ssh_pid" -o command=)" == *"$tmp/bin/ssh"* ]]; then kill -KILL "$ssh_pid"; fi
  wait "$follower"
  check "follow, the VM's state $case: ends with 1, says the VM stopped" \
    "1 qnx-mac: the persistent VM stopped (qnx-mac vm stop, or its QEMU ended), so the follow ended" "$? $(tail -1 "$err")"
done
# slogger2 restarting under a follow: its pid ends, the remote side stops the live reader within a
# second or two, and the follow ends with an error that says so.
perl -e 'sleep 300' &
slogger2=$!
rm -f "$tmp/live" "$tmp/reader-w.pid"
FAKE_SLOGGER2=$slogger2 perl "$helper" --follow -n 1 >"$out" 2>"$err" &
follower=$!
wait_for "$tmp/reader-w.pid" .
check "follow: slogger2 restarting, the follow still runs before" alive "$(fake_w_alive)"
kill "$slogger2"
wait "$slogger2" 2>/dev/null
started="$(perl -MTime::HiRes=time -e 'print time')"
for _ in $(seq 1 100); do kill -0 "$follower" 2>/dev/null || break; sleep 0.1; done
elapsed="$(perl -MTime::HiRes=time -e 'printf "%d", time - $ARGV[0]' "$started")"
kill -INT "$follower" 2>/dev/null
wait "$follower"
check "follow: slogger2 restarted: exit 1, says so, within 3 seconds" \
  "1 qnx-mac: slogger2 restarted, so the follow ended: the system log it held is gone; qnx-mac log reads the new one yes" \
  "$? $(tail -1 "$err") $([[ $elapsed -le 3 ]] && echo yes || echo "no (${elapsed}s)")"
check "follow: slogger2 restarted: the live reader stopped" gone "$(fake_w_alive)"
check "follow: slogger2's pid comes from pidin" 1 "$(tail -1 "$tmp/ssh-log" | grep -c "pidin -p slogger2 -F '%a'")"
# A wait the same way.
perl -e 'sleep 300' &
slogger2=$!
rm -f "$tmp/live" "$tmp/reader-w.pid"
FAKE_SLOGGER2=$slogger2 perl "$helper" --json --wait 30 >"$out" 2>"$err" &
follower=$!
wait_for "$tmp/reader-w.pid" .
kill "$slogger2"
wait "$slogger2" 2>/dev/null
wait "$follower"
check "wait: slogger2 restarted: exit 1, says so" "1 false slogger2 restarted, so the wait ended: the system log it held is gone; qnx-mac log reads the new one" \
  "$? $(query "$out" 'b($j->{ok}) . " $j->{error}"')"
follower=""
# The VM's shutdown may stop the live reader before the connection closes: the remote side's end
# line comes, and it is still the VM that stopped. A reader that stops by itself says so.
for case in vm:"the persistent VM stopped (qnx-mac vm stop, or its QEMU ended), so the follow ended" \
  reader:"qnx-mac's reader of the system log stopped (status 143), so the follow ended"; do
  rm -f "$tmp/live" "$tmp/reader-w.pid"
  printf '%s\n' state=running "pid=$$" > "$tmp/state"
  QNX_MAC_LOG_STATE_FILE="$tmp/state" QNX_MAC_LOG_QEMU_PID=$$ perl "$helper" --follow >"$out" 2>"$err" &
  follower=$!
  wait_for "$tmp/reader-w.pid" .
  [[ "${case%%:*}" != vm ]] || printf '%s\n' state=stopping "pid=$$" > "$tmp/state"
  kill "$(cat "$tmp/reader-w.pid")"
  wait "$follower"
  check "follow, the live reader stopped (${case%%:*}): ends with 1, says why" "1 qnx-mac: ${case#*:}" "$? $(tail -1 "$err")"
done
follower=""
# A wait that loses its connection says so too, and gives no result as if it had run its course.
rm -f "$tmp/live" "$tmp/reader-w.pid"
perl "$helper" --json --wait 30 >"$out" 2>"$err" &
follower=$!
wait_for "$tmp/reader-w.pid" .
ssh_pid="$(pgrep -P "$follower" | head -1)"
if [[ -n "$ssh_pid" && "$(ps -p "$ssh_pid" -o command=)" == *"$tmp/bin/ssh"* ]]; then kill -KILL "$ssh_pid"; fi
wait "$follower"
check "wait: a lost connection ends it with 1, and says so" "1 false lost the connection to the VM, so the wait ended (ssh was killed by signal 9)" \
  "$? $(query "$out" 'b($j->{ok}) . " $j->{error}"')"
follower=""

rm -f "$tmp/live" "$tmp/reader-w.pid"
perl "$helper" --follow --json -n 2 >"$out" 2>"$err" &
follower=$!
wait_for "$tmp/reader-w.pid" .
echo "$new_line" >> "$tmp/live"
wait_for "$out" NEW
sleep 0.3
kill -INT "$follower"
wait "$follower"
check "follow --json: one entry object per line" "3 valid NEW after the follow began" \
  "$(wc -l < "$out" | tr -d ' ') $(perl -MJSON::PP -ne 'my $e = eval { decode_json($_) } or do { print "invalid\n"; exit }; $m = $e->{message}; END { print "valid $m\n" }' "$out")"

rm -f "$tmp/live" "$tmp/reader-w.pid"
(sleep 1; echo "$new_line" >> "$tmp/live") &
started="$(perl -MTime::HiRes=time -e 'print time')"
log --json --wait 20 --lines 2 --buffer-set logprobe
elapsed="$(perl -MTime::HiRes=time -e 'printf "%d", time - $ARGV[0]' "$started")"
check "wait: ends soon after a new entry" "0 yes" "$status $([[ $elapsed -lt 6 ]] && echo yes || echo "no (${elapsed}s)")"
check "wait: the last 2 old entries and the new one" "3 1 REC long:,REC done,NEW after" \
  "$(query "$out" 'scalar(@e) . " $j->{new_entries} " . join(",", map { substr($_->{message}, 0, 9) } @e)')"
check "wait: the live reader stopped" gone "$(fake_w_alive)"
rm -f "$tmp/live" "$tmp/reader-w.pid"
log --json --wait 1 --pid 1
check "wait: none came" "0 0 0" "$status $(query "$out" 'scalar(@e) . " $j->{new_entries}"')"
# An interrupted wait exits as an interrupt does, with one result: what came so far, and why it ended.
for signal in INT:130:interrupted TERM:143:"interrupted by SIGTERM" HUP:129:"interrupted by SIGHUP"; do
  rm -f "$tmp/live" "$tmp/reader-w.pid"
  perl "$helper" --json --wait 30 --lines 1 --buffer-set logprobe >"$out" 2>"$err" &
  follower=$!
  wait_for "$tmp/reader-w.pid" .
  kill "-${signal%%:*}" "$follower"
  wait "$follower"
  status=$?
  rest="${signal#*:}"
  check "wait: SIG${signal%%:*} gives ${rest%%:*}, one result" "${rest%%:*} false ${rest#*:} 1 gone" \
    "$status $(query "$out" 'b($j->{ok}) . " $j->{error} " . scalar(@e)') $(fake_w_alive)"
done
follower=""
rm -f "$tmp/live" "$tmp/reader-w.pid"
perl "$helper" --wait 30 --lines 1 --buffer-set logprobe >"$out" 2>"$err" &
follower=$!
wait_for "$tmp/reader-w.pid" .
kill -INT "$follower"
wait "$follower"
check "wait, text: Ctrl-C gives 130, says so" "130 qnx-mac: interrupted" "$? $(tail -1 "$err")"
follower=""

# ---------------------------------------------------------------------------------------- run --log

# A capture as run --log's script writes it: the program (4000), a child that exited (4001), a child
# still in the program's group (4002), a daemon it started, in a session of its own (4003), sets
# that were there before, of processes that have exited since (4004, and 4006, whose name holds a
# newline), and a process that was running before the run with a new set (4005). The listing holds
# the names in hexadecimal, as the reader's -l writes them, and the reader's lines hold the sets
# listed before as a reader that didn't filter would: run --log's own filter leaves them out.
{
  packet 1794774477974 4000 1 100 2 0 prog.4000 main '' 'the program'
  packet 1794774477975 4001 1 7 3 0 prog_child.4001 main '' 'an exited child'
  packet 1794774477976 4002 1 0 5 0 grandchild.4002 main grandchild 'in the group'
  packet 1794774477977 4003 1 0 5 0 daemon.4003 main daemon 'a daemon'
  packet 1794774477978 4004 1 0 5 0 other.4004 main '' 'from before'
  packet 1794774477978 4006 1 0 5 0 $'old\nset.4006' main '' 'from before too'
  packet 1794774477979 4005 1 0 5 0 iosock.4005..0 main io-sock 'running before the run'
} > "$tmp/capture-entries"
{
  printf '%s\n' 'T before' "$(hex_name console.16387)" "$(hex_name other.4004)" "$(hex_name $'old\nset.4006')" \
    'T pids' 1 16387 4005 self 'T after' console.16387 other.4004 prog.4000 prog_child.4001 grandchild.4002 daemon.4003 iosock.4005..0
  echo "T entries $(wc -l < "$tmp/capture-entries" | tr -d ' ') $(wc -c < "$tmp/capture-entries" | tr -d ' ')"
  cat "$tmp/capture-entries"
  printf '\n%s\n' 'T stderr' 'T end 0'
} > "$tmp/capture"
check "run --log: the program, its children and a daemon it started, named while they run" \
  "prog:the program,null:an exited child,grandchild:in the group,daemon:a daemon" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'local $/; open(my $f, "<", shift) or die; my $l = Slog::run_log(<$f>, "T", 4000, "prog");
    print join(",", map { ($_->{process} // "null") . ":$_->{message}" } @{$l->{entries}})' "$tmp/capture")"
# The reader printed more than the run brings back: the complete entries within the limit are kept,
# and the rest counted, whether the cut falls inside a line, at its end, or not at all.
for p in 1 2 3; do packet "179477447797$p" 4000 1 "$p" 5 0 prog.4000 main '' "entry $p"; done > "$tmp/three"
three_bytes="$(wc -c < "$tmp/three" | tr -d ' ')"
two_bytes="$(head -2 "$tmp/three" | wc -c | tr -d ' ')"
cut_log() {  # Usage: cut_log <bytes of the reader's text that came>: prints matched, size_omitted, the last message
  { printf '%s\n' 'T before' 'T pids' 'T after' prog.4000; echo "T entries 3 $three_bytes"; head -c "$1" "$tmp/three"; echo
    printf '%s\n' 'T stderr' 'T end 0'; } > "$tmp/cut"
  perl -I"$root/libexec/qnx-mac" -MSlog -e 'local $/; open(my $f, "<", shift) or die; my $l = Slog::run_log(<$f>, "T", 4000, "prog", 4096);
    print scalar(@{$l->{entries}}), " $l->{size_omitted} ", ($l->{entries}[-1] // {})->{message} // "none", " ", $l->{error} // "null"' "$tmp/cut"
}
check "run --log, cut inside a line: the complete entries, the rest counted" "2 1 entry 2 null" "$(cut_log $((two_bytes + 20)))"
check "run --log, cut inside a line's data: not taken for a shorter entry" "2 1 entry 2 null" "$(cut_log $((three_bytes - 4)))"
check "run --log, cut at a line's end" "2 1 entry 2 null" "$(cut_log "$two_bytes")"
check "run --log, not cut" "3 0 entry 3 null" "$(cut_log "$three_bytes")"
check "run --log, cut: the text says so" \
  "qnx-mac: --log: the system log's entries passed what a run brings back (1 MB): 1 more entry was left out" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::run_log_text({ entries => [], size_omitted => 1, limit => 1048576 })' | tail -1)"
check "run --log, cut: JSON's size_omitted" '{"entries":[],"matched":0,"omitted":0,"size_omitted":7,"error":null}' \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::run_log_json({ entries => [], size_omitted => 7 }, 300)')"
check "run --log: a capture cut short" "the run's log wasn't read: the script that reads it on QNX didn't finish" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::run_log("T before\n", "T", 1, "p")->{error}')"
check "run --log: no reader on QNX" "qnx-mac's reader of the system log (qnx-mac-slog) isn't on QNX, so the log can't be read" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::run_log("T before\nT end 127\n", "T", 1, "p")->{error}')"
check "run --log: the reader failed" "qnx-mac's reader of the system log failed: can't read the system log: Bad" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::run_log("T entries\nT stderr\nqnx-mac-slog: can'"'"'t read the system log: Bad\nT end 1\n", "T", 1, "p")->{error}')"
check "run --log: JSON with --max-output" '{"entries":[],"matched":0,"omitted":0,"size_omitted":0,"error":null}' \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::run_log_json({ entries => [] }, 300)')"
check "run --log: null without it" null "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::run_log_json(undef)')"
# The capture script, run here with bash against a fake /dev/shmem/slogger2 and /proc, and the fake
# reader.
mkdir -p "$tmp/shmem/slogger2" "$tmp/proc/1" "$tmp/proc/16387"
touch "$tmp/shmem/slogger2/console.16387" "$tmp/shmem/slogger2/logprobe.1"
capture_parts="$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print join("\n#AFTER\n", Slog::run_capture_script("T", $ARGV[0], $ARGV[1], $ARGV[2]))' \
  "$tmp/run.slog" "$tmp/reader")"
capture_before="${capture_parts%%$'\n'#AFTER$'\n'*}"
capture_after="${capture_parts#*$'\n'#AFTER$'\n'}"
capture_before="${capture_before//\/dev\/shmem/$tmp/shmem}"
capture_before="${capture_before//\/proc/$tmp/proc}"
capture_after="${capture_after//\/dev\/shmem/$tmp/shmem}"
/bin/bash -c "$capture_before"
touch "$tmp/shmem/slogger2/logprobe.2850833" "$tmp/shmem/slogger2/logprobe_child.2854939" "$tmp/shmem/slogger2/log_probe.2850833" \
  "$tmp/shmem/slogger2/logprobe.2850833..0" "$tmp/shmem/slogger2/a.5.2850833"
: > "$tmp/reader-args"
/bin/bash -c "$capture_after"
check "capture: the reader asked for the files that weren't listed before, not the running processes'" \
  "-e -N $tmp/run.slog.before -P $tmp/run.slog.pids" "$(cat "$tmp/reader-args")"
check "capture: the program's entries, not an older set's of the same name" "16 null" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'local $/; open(my $f, "<", shift) or die; my $l = Slog::run_log(<$f>, "T", 2850833, "log-probe");
    print scalar(@{$l->{entries}}), " ", $l->{error} // "null"' "$tmp/run.slog")"
check "capture: its working files removed" "run.slog" "$(cd "$tmp" && ls run.slog*)"
# A capture cut short (the run's script killed while the reader runs) is never left under the
# capture's own name, which the persistent VM's helper takes for a whole capture: it is in .part,
# which the helper throws away before it makes the capture itself (vm-run.pl's fetch_log).
printf '#!/bin/bash\necho $$ > "%s/slow-reader.pid"\nsleep 30\n' "$tmp" > "$tmp/slow-reader"
chmod +x "$tmp/slow-reader"
rm -f "$tmp/shmem/slogger2/"*.2850833* "$tmp/shmem/slogger2/"*.2854939 "$tmp/slow-reader.pid"
capture_parts="$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print join("\n#AFTER\n", Slog::run_capture_script("T", $ARGV[0], $ARGV[1]))' \
  "$tmp/cut.slog" "$tmp/reader")"
capture_before="${capture_parts%%$'\n'#AFTER$'\n'*}"
capture_after="${capture_parts#*$'\n'#AFTER$'\n'}"
capture_before="${capture_before//\/dev\/shmem/$tmp/shmem}"
capture_before="${capture_before//\/proc/$tmp/proc}"
capture_after="${capture_after//\/dev\/shmem/$tmp/shmem}"
/bin/bash -c "$capture_before"
touch "$tmp/shmem/slogger2/logprobe.2850833" "$tmp/shmem/slogger2/logprobe_child.2854939" "$tmp/shmem/slogger2/log_probe.2850833"
/bin/bash -c "${capture_after//$tmp\/reader/$tmp/slow-reader}" &
cut_script=$!
wait_for "$tmp/slow-reader.pid" .
kill -KILL "$cut_script"
wait "$cut_script" 2>/dev/null
kill "$(cat "$tmp/slow-reader.pid")"
check "capture cut short: only in .part" "cut.slog.before cut.slog.entries cut.slog.err cut.slog.part cut.slog.pids" \
  "$(cd "$tmp" && echo cut.slog*)"
/bin/bash -c "[ -f '$tmp/cut.slog' ] || { rm -f '$tmp/cut.slog.part'; $capture_after }"
check "capture cut short: made again, whole" "16 null" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'local $/; open(my $f, "<", shift) or die; my $l = Slog::run_log(<$f>, "T", 2850833, "log-probe");
    print scalar(@{$l->{entries}}), " ", $l->{error} // "null"' "$tmp/cut.slog")"
# The same with a limit of 2,000 bytes, which the probe's sets pass: cut there, at a whole entry.
rm -f "$tmp/shmem/slogger2/"*.2850833* "$tmp/shmem/slogger2/"*.2854939
capture_parts="$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print join("\n#AFTER\n", Slog::run_capture_script("T", $ARGV[0], $ARGV[1], 2000))' \
  "$tmp/run.slog" "$tmp/reader")"
capture_before="${capture_parts%%$'\n'#AFTER$'\n'*}"
capture_after="${capture_parts#*$'\n'#AFTER$'\n'}"
capture_before="${capture_before//\/dev\/shmem/$tmp/shmem}"
capture_before="${capture_before//\/proc/$tmp/proc}"
capture_after="${capture_after//\/dev\/shmem/$tmp/shmem}"
/bin/bash -c "$capture_before"
touch "$tmp/shmem/slogger2/logprobe.2850833" "$tmp/shmem/slogger2/logprobe_child.2854939" "$tmp/shmem/slogger2/log_probe.2850833"
/bin/bash -c "$capture_after"
check "capture: cut at its limit, whole entries kept and the rest counted" "yes no partial" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'local $/; open(my $f, "<", shift) or die; my $l = Slog::run_log(<$f>, "T", 2850833, "log-probe", 2000);
    my $n = @{$l->{entries}}; print $n > 0 && $l->{size_omitted} > 0 && $n + $l->{size_omitted} == 16 ? "yes" : "no: $n + $l->{size_omitted}",
    " ", (grep { $_->{code} == 203 && length $_->{message} < 501 } @{$l->{entries}}) ? "partial" : "no partial"' "$tmp/run.slog")"
check "capture: cut, its working files removed" "run.slog" "$(cd "$tmp" && ls run.slog*)"
# What the run leaves out takes none of the limit and isn't counted as left out by it: a new set of a
# process that ran before the program (pid 16387), with 30 entries, and markers of sets coming online,
# all before the program's three entries, which alone fit in the limit.
rm -rf "$tmp/shmem/slogger2"
mkdir -p "$tmp/shmem/slogger2"
for i in 1 2 3; do packet "179477447798$i" 6000 1 "$i" 5 0 prog.6000 main '' "entry $i"; done > "$tmp/three"
limit=$(($(wc -c < "$tmp/three") + 10))
capture_parts="$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print join("\n#AFTER\n", Slog::run_capture_script("T", $ARGV[0], $ARGV[1], $ARGV[2]))' \
  "$tmp/run.slog" "$tmp/reader" "$limit")"
capture_before="${capture_parts%%$'\n'#AFTER$'\n'*}"
capture_after="${capture_parts#*$'\n'#AFTER$'\n'}"
capture_before="${capture_before//\/proc/$tmp/proc}"
/bin/bash -c "$capture_before"
touch "$tmp/shmem/slogger2/console.16387..0" "$tmp/shmem/slogger2/prog.6000"
{
  for i in $(seq 1 30); do packet 1794774477970 16387 1 "$i" 5 0 console.16387..0 main console "a running process's $i"; done
  for i in $(seq 1 10); do packet 1794774477971 6000 0 0 0 3 prog.6000 '' '' '-----ONLINE-----'; done
  cat "$tmp/three"
} > "$tmp/others.txt"
FAKE_FIXTURE="$tmp/others.txt" /bin/bash -c "$capture_after"
check "capture: packets the run leaves out neither use its limit nor count as left out" "3 0 entry 3" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'local $/; open(my $f, "<", shift) or die; my $l = Slog::run_log(<$f>, "T", 6000, "prog", $ARGV[0]);
    print scalar(@{$l->{entries}}), " $l->{size_omitted} ", ($l->{entries}[-1] // {})->{message} // "none"' "$tmp/run.slog" "$limit")"
check "capture: the processes running before, listed" "1 16387" "$(sed -n '/^T pids$/,/^T after$/p' "$tmp/run.slog" | grep -E '^[0-9]+$' | paste -sd' ' -)"
# Names no shell can split or cut: slogger2 keeps a newline or a tab in a set's name, and a name may
# end in a dot or hold "..2" or "..1x" [tested on QNX: tests/log-probe.c --names]; the listing
# before is in hexadecimal, and the reader compares whole names.
rm -rf "$tmp/shmem/slogger2"
mkdir -p "$tmp/shmem/slogger2"
touch "$tmp/shmem/slogger2/old.4000" "$tmp/shmem/slogger2/old.4000..0"
capture_parts="$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print join("\n#AFTER\n", Slog::run_capture_script("T", $ARGV[0], $ARGV[1], $ARGV[2]))' \
  "$tmp/run.slog" "$tmp/reader")"
capture_before="${capture_parts%%$'\n'#AFTER$'\n'*}"
capture_after="${capture_parts#*$'\n'#AFTER$'\n'}"
capture_before="${capture_before//\/proc/$tmp/proc}"
/bin/bash -c "$capture_before"
names=("nl"$'\n'"set.5000" "tab"$'\t'"set.5000" "dot..2.5000" "tr..5000" "dot..1x.5000..0" "old.4000..1")
for f in "${names[@]}" old.4000; do
  touch "$tmp/shmem/slogger2/$f"
  pid=5000
  [[ "$f" != old.* ]] || pid=4000
  packet 1794774477974 "$pid" 1 0 2 0 "$f" main '' "in $f"
done > "$tmp/names.txt"
FAKE_FIXTURE="$tmp/names.txt" /bin/bash -c "$capture_after"
check "capture: names with a newline, a tab, dots and digits, each set exactly" \
  'nl\nset tab\tset dot..2 tr. dot..1x old' \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'local $/; open(my $f, "<", shift) or die; my $l = Slog::run_log(<$f>, "T", 5000, "p");
    print join(" ", map { $_->{buffer_set} =~ s/\n/\\n/gr =~ s/\t/\\t/gr } @{$l->{entries}}), $l->{error} // ""' "$tmp/run.slog")"
check "capture: the files a run that ended early removes" "'P' 'P.part' 'P.before' 'P.pids' 'P.entries' 'P.err' 'P.nolist'" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print join(" ", Slog::run_capture_files("P"))')"

if [[ $failures -gt 0 ]]; then
  echo "$failures check(s) failed"
  exit 1
fi
echo "all checks passed"
