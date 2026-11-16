#!/bin/bash
# Checks qnx-mac log on the Mac alone, without QNX: fake ssh, slog2info and pidin commands serve the
# text that slog2info and pidin printed in the VM (tests/log/slog2info.txt, written by QNX's own
# services and tests/log-probe.c; tests/log/pidin.txt). Covers the parser (columns, a message on
# several lines, slogger2's ONLINE lines), every filter, --lines, the escaping of control characters
# and bytes that aren't UTF-8, the JSON, --max-output, the errors, --follow and --wait with a fake
# slog2info -w (old entries not shown twice, Ctrl-C, nothing left running), and the choice of a run's
# entries for run --log (Slog.pm's run_log). Takes about ten seconds.
# The queries are Perl, in single quotes.
# shellcheck disable=SC2016
set -uo pipefail
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
# What the test starts in the background is stopped by its recorded process id: the followers, and
# each fake slog2info -w, which writes its own (when a broken log.pl leaves one running).
follower=""
cleanup() {
  local pid
  [[ -z "$follower" ]] || kill "$follower" 2>/dev/null
  while read -r pid; do kill "$pid" 2>/dev/null; done < "$tmp/slog2info-w.all" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT
helper="$root/libexec/qnx-mac/log.pl"
fixture="$root/tests/log/slog2info.txt"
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

# The fakes. ssh runs the remote command with bash, as QNX's shell would, with the fake slog2info and
# pidin first on PATH; FAKE_SSH=refuse fails as ssh does when nothing answers. slog2info prints the
# fixture, only the sets of -b, and with -w then prints each line added to $FAKE_DIR/live until
# killed, writing its pid to $FAKE_DIR/slog2info-w.pid; FAKE_SLOG2INFO=fail prints only an error, as
# slog2info does with exit status 0, and missing leaves it out of PATH.
mkdir "$tmp/bin" "$tmp/qnx"
cat > "$tmp/bin/ssh" <<'EOF'
#!/usr/bin/perl
# The remote command runs in a child, whose standard input this relays as sshd would: killing this
# fake ends that input, as a connection that dies does.
use strict;
use warnings;
my $remote = $ARGV[-1];
if (open(my $log, '>>', "$ENV{FAKE_DIR}/ssh-log")) { print $log "$remote\n"; close $log }
if (($ENV{FAKE_SSH} // '') eq 'refuse') {
    print STDERR "ssh: connect to host 127.0.0.1 port 2222: Connection refused\n";
    exit 255;
}
my $dir = ($ENV{FAKE_SLOG2INFO} // '') eq 'missing' ? 'qnx-bare' : 'qnx';
$ENV{PATH} = "$ENV{FAKE_DIR}/$dir:/bin:/usr/bin";
pipe(my $r, my $w) or die;
my $pid = fork() // die;
if ($pid == 0) {
    close $w;
    open(STDIN, '<&', $r) or die;
    exec('/bin/bash', '-c', $remote) or exit 127;
}
close $r;
# Only the remote command writes the output, and the fake ends with it, as ssh does.
open(STDOUT, '>', '/dev/null');
open(STDERR, '>', '/dev/null');
$SIG{PIPE} = 'IGNORE';
use POSIX ();
my $in = 1;
while (1) {
    my $done = waitpid($pid, POSIX::WNOHANG());
    exit($? >> 8) if $done == $pid;
    if ($in) {
        my $bits = '';
        vec($bits, 0, 1) = 1;
        if (select(my $ready = $bits, undef, undef, 0.1) > 0) {
            if (sysread(STDIN, my $chunk, 4096)) { syswrite($w, $chunk) } else { close $w; $in = 0 }
        }
    } else {
        select(undef, undef, undef, 0.1);
    }
}
EOF
cat > "$tmp/qnx/slog2info" <<'EOF'
#!/usr/bin/perl
use strict;
use warnings;
$| = 1;
my $dir = $ENV{FAKE_DIR};
if (open(my $log, '>>', "$dir/slog2info-args")) { print $log "@ARGV\n"; close $log }
if (($ENV{FAKE_SLOG2INFO} // '') eq 'fail') { print STDERR "Error with argument '-x'\n"; exit 0 }
my ($wait, %sets) = (0);
while (@ARGV) {
    my $a = shift @ARGV;
    $wait = 1 if $a eq '-w';
    if ($a eq '-b') { $sets{$_} = 1 for split /,/, shift @ARGV }
}
my $keep = 1;
my $show = sub {
    my ($line) = @_;
    if ($line =~ /\A\d+\.\d{3} +(\S+)/) {
        (my $set = $1) =~ s/\.\d+(?:\.\.\d+)?\z//;
        $keep = !%sets || $sets{$set};
    }
    print $line if $keep;
};
open(my $f, '<:raw', $ENV{FAKE_FIXTURE}) or die;
$show->($_) while <$f>;
exit 0 unless $wait;
if (open(my $p, '>', "$dir/slog2info-w.pid")) { print $p "$$\n"; close $p }
if (open(my $p, '>>', "$dir/slog2info-w.all")) { print $p "$$\n"; close $p }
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
cat > "$tmp/qnx/pidin" <<'EOF'
#!/bin/bash
if [[ "$1" == -p ]]; then
  [[ -n "${FAKE_PIDIN_EXTRA:-}" && "$FAKE_PIDIN_EXTRA" == *"$2 "* ]] && printf '     pid name\n%s\n' "$FAKE_PIDIN_EXTRA"
  exit 0
fi
cat "$FAKE_PIDIN"
[[ -z "${FAKE_PIDIN_EXTRA:-}" ]] || printf '%s\n' "$FAKE_PIDIN_EXTRA"
EOF
chmod +x "$tmp/bin/ssh" "$tmp/qnx/slog2info" "$tmp/qnx/pidin"
mkdir "$tmp/qnx-bare"
cp "$tmp/qnx/pidin" "$tmp/qnx-bare/"
export FAKE_DIR="$tmp" FAKE_FIXTURE="$fixture" FAKE_PIDIN="$root/tests/log/pidin.txt"
export PATH="$tmp/bin:$PATH"
export QNX_MAC_LOG_VM=running QNX_MAC_LOG_SSH_PORT=2222 QNX_MAC_LOG_SSH_OPTIONS=$'-o\nBatchMode=yes'
unset FAKE_SSH FAKE_SLOG2INFO FAKE_PIDIN_EXTRA

# Usage: log [options]: stdout in $out, stderr in $err, the status in $status.
out="$tmp/out" err="$tmp/err"
log() {
  perl "$helper" "$@" >"$out" 2>"$err"
  status=$?
}

# ------------------------------------------------------------------------------------- the parser

log --json --lines all
check "every entry of the recording" "0 28 28 0" "$status $(query "$out" 'scalar(@e) . " $j->{matched} $j->{omitted}"')"
check "one call to QNX, with pidin and slog2info -f -t -s" 1 "$(grep -c "pidin -F '%a %n'.*slog2info -f -t -s 2>&3" "$tmp/ssh-log")"
check "nothing written on QNX: no -c, no -V" 0 "$(grep -c -e ' -c' -e ' -V' "$tmp/slog2info-args")"
check "the fields of an entry" "2026-11-15T20:20:38.095Z 1794774038095 45063 1 devb-virtio devb_virtio slog info 5 0" \
  "$(query "$out" 'my $x = $e[0]; join " ", map { $x->{$_} } qw(time epoch_ms pid tid process buffer_set buffer severity severity_level code)')"
check "the message after the columns" "(libcam.so) (Nov 20 2023 10:07:53) bver 7020018" "$(query "$out" '$e[0]{message}')"
check "a second set of a process: its name and pid" "random 110600 low notice" \
  "$(query "$out" 'my ($x) = grep { $_->{buffer} eq "low" } @e; "$x->{buffer_set} $x->{pid} $x->{buffer} $x->{severity}"')"
check "a message on three lines is one entry" 'REC multi: first line\nsecond line\nthird line' \
  "$(query "$out" 'my ($x) = grep { $_->{code} == 200 } @e; $x->{message} =~ s/\n/\\n/gr')"
check "an exited process has no name" "null logprobe_child" \
  "$(query "$out" 'my ($x) = grep { $_->{pid} == 2424859 } @e; ($x->{process} // "null") . " $x->{buffer_set}"')"
check "the severities by name" "critical error warning notice info debug1 debug2" \
  "$(query "$out" 'join " ", map { $_->{severity} } grep { $_->{buffer_set} eq "logprobe" && $_->{code} >= 100 && $_->{code} <= 106 } @e')"
check "a byte that isn't UTF-8 becomes U+FFFD in JSON" "REC bytes: latin1[\xef\xbf\xbd" \
  "$(query "$out" 'my ($x) = grep { $_->{code} == 202 } @e; my $m = $x->{message}; utf8::encode($m); $m =~ s/([^\x20-\x7e])/sprintf("\\x%02x", ord $1)/ger')"
check "no warnings, nothing unparsed" "0 0 null true" "$(query "$out" 'scalar(@{$j->{warnings}}) . " $j->{unparsed_lines} " . b($j->{error}) . " " . b($j->{ok})')"

# --------------------------------------------------------------------------------------- filters

log --json --lines all --severity error
check "--severity error: critical and error only" "5 1,2" \
  "$(query "$out" 'my %l = map { $_->{severity_level} => 1 } @e; scalar(@e) . " " . join(",", sort keys %l)')"
log --json --lines all --severity 3
check "--severity 3 is warning" "10" "$(query "$out" 'scalar(@e)')"
log --json --lines all --severity SLOG2_WARNING
check "--severity SLOG2_WARNING" "10" "$(query "$out" 'scalar(@e)')"
: > "$tmp/slog2info-args"
log --json --lines all --buffer-set logprobe --buffer-set random
check "--buffer-set: given to slog2info -b" "-f -t -s -b logprobe,random" "$(cat "$tmp/slog2info-args")"
check "--buffer-set: those sets only" "logprobe,random" "$(query "$out" 'my %s = map { $_->{buffer_set} => 1 } @e; join ",", sort keys %s')"
log --json --lines all --pid 2424859
check "--pid: that process only" "1 child REC: pid 2424859" "$(query "$out" 'scalar(@e) . " $e[0]{message}"')"
log --json --lines all --program log-probe
check "--program: the buffer set syslog() names after an exited program" "1 log_probe" "$(query "$out" 'scalar(@e) . " $e[0]{buffer_set}"')"
log --json --lines all --program devb-virtio
check "--program: a running process, by its name" "2 devb-virtio" "$(query "$out" 'scalar(@e) . " $e[0]{process}"')"
FAKE_PIDIN_EXTRA=' 2420753 tmp/qnx-mac-1/log-probe' log --json --lines all --program log-probe
check "--program: a running process whose buffer set has another name" "15 log-probe logprobe,log_probe" \
  "$(query "$out" 'my %s; $s{$_->{buffer_set}}++ for @e; scalar(@e) . " $e[0]{process} " . join(",", sort { $b cmp $a } keys %s)')"
log --json --lines all --program io-sock --severity info --pid 143372
check "filters together" "3" "$(query "$out" 'scalar(@e)')"
log --json --program nosuch
check "no match: an empty list, not an error" "0 0 0 true null" \
  "$(query "$out" 'scalar(@e) . " $j->{matched} $j->{omitted} " . b($j->{ok}) . " " . b($j->{error})')"
log --program nosuch
check "no match, text: says so, exit 0" "0 qnx-mac: no entries in the system log match" "$status $(cat "$err")"

# ---------------------------------------------------------------------------------------- --lines

log --json --lines 3
check "--lines 3: the last three" "3 28 25 REC done" "$(query "$out" 'scalar(@e) . " $j->{matched} $j->{omitted} $e[-1]{message}"')"
log --json
check "--lines defaults to 100" "28 0" "$(query "$out" 'scalar(@e) . " $j->{omitted}"')"
log --lines 2
check "--lines, text: the last two and a note" "2 qnx-mac: the last 2 of 28 matching entries; --lines all shows every one" \
  "$(wc -l < "$out" | tr -d ' ') $(cat "$err")"
log --json --max-output 600 --lines all
check "--max-output: the newest entries whose messages fit" "4 24 yes" \
  "$(query "$out" 'my $n = 0; $n += length $_->{message} for @e; scalar(@e) . " $j->{omitted} " . ($n <= 600 ? "yes" : "no")')"

# ----------------------------------------------------------------------------------------- text

log --lines all
text="$(cat "$out")"
check "text: the entry's line" \
  "devb-virtio[45063] devb_virtio/slog INFO code 100: (cam-disk.so) (Nov 20 2023 10:08:00)" \
  "$(sed -n 2p "$out" | cut -d' ' -f3-)"
check "text: the time is the Mac's" "$(perl -MPOSIX -e 'print strftime("%Y-%m-%d %H:%M:%S", localtime 1794774038)').095" \
  "$(head -1 "$out" | cut -d' ' -f1-2)"
check "text: an exited process is its pid" "[2424859] logprobe_child/main ERROR code 7: child REC: pid 2424859" \
  "$(grep 'child REC' "$out" | cut -d' ' -f3-)"
check "text: a message's further lines are indented" "$(printf '    second line\n    third line')" \
  "$(grep -A2 'REC multi' "$out" | tail -2)"
check "text: control characters escaped" 'REC control: esc[\x1b[31mred\x1b[0m] bel[\x07] cr[\r] tab[\t] del[\x7f]' \
  "$(grep 'REC control' "$out" | sed 's/.*code 201: //')"
check "text: a byte that isn't UTF-8 escaped" 'REC bytes: latin1[\xe9' "$(grep 'REC bytes' "$out" | sed 's/.*code 202: //')"
check "text: no control character reaches the terminal" none \
  "$(perl -ne 'if (/[\x00-\x09\x0b-\x1f\x7f]/) { print "found: $_"; exit } END { print "none" unless $.; }' "$out" | head -1 | sed 's/^$/none/' | grep -q found && echo found || echo none)"
check "text: valid UTF-8" valid "$(perl -e 'local $/; my $t = <STDIN>; print utf8::decode($t) ? "valid" : "invalid"' < "$out")"
# Characters that reorder text, C1 controls and line separators are escaped; other UTF-8 stays.
check "text: Unicode controls escaped, other text kept" 'a\u{202e}b\u{2066}c\u{0085}d\u{2028}e é €' \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::text_escape("a\xe2\x80\xaeb\xe2\x81\xa6c\xc2\x85d\xe2\x80\xa8e \xc3\xa9 \xe2\x82\xac")')"
# A backslash is escaped too, so that the text \x1b in a message reads differently from ESC.
check "text: a backslash escaped" 'a\\b \\x1b \x1b' \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::text_escape("a\\b \\x1b \x1b")')"
[[ -n "$text" ]] || failures=$((failures + 1))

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
FAKE_SLOG2INFO=missing log --json
check "no slog2info on QNX" "1 slog2info isn't in QNX's image, so the system log can't be read" "$status $(query "$out" '$j->{error}')"
FAKE_SLOG2INFO=fail log --json
check "slog2info fails (with exit status 0)" "1 slog2info failed: slog2info: Error with argument '-x'" "$status $(query "$out" '$j->{error}')"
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
check "qnx-mac log --help" "  qnx-mac log [options]" "$("$root/bin/qnx-mac" log --help | head -1 | cut -c1-23)"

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
  pid="$(cat "$tmp/slog2info-w.pid" 2>/dev/null)"
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && echo alive || echo gone
}
new_line='1794774500.000               logprobe.2420753                 main    1    300  2  NEW after the follow began'
rm -f "$tmp/live" "$tmp/slog2info-w.pid"
perl "$helper" --follow --buffer-set logprobe >"$out" 2>"$err" &
follower=$!
wait_for "$tmp/slog2info-w.pid" .
sleep 0.5
# Entries, not lines: a message's further lines are indented.
check "follow: the last 10 old entries first" 10 "$(grep -c -v '^    ' "$out")"
# slogger2's line for a set that came online, then a new entry, a second copy of an old one (same
# text: written again, as can happen), and a multi-line one.
{
  echo '1794774499.000               logprobe.2420753                         0      0  0  -----ONLINE-----'
  echo "$new_line"
  echo '1794774477.980               logprobe.2420753                 main    1    204  4  REC done'
  printf '%s\n%s\n' '1794774501.000               logprobe.2420753                 main    1    301  3  NEW two' 'lines'
} >> "$tmp/live"
wait_for "$out" 'NEW two'
sleep 0.6
check "follow: a new entry printed once" 1 "$(grep -c 'NEW after the follow began' "$out")"
check "follow: the ONLINE line isn't an entry" 0 "$(grep -c ONLINE "$out")"
check "follow: an old entry seen again is printed again" 2 "$(grep -c 'REC done' "$out")"
check "follow: a multi-line message, once its next line is known" "    lines" "$(tail -1 "$out")"
check "follow: the old entries weren't repeated" 1 "$(grep -c 'REC long' "$out")"
kill -INT "$follower"
wait "$follower"
check "follow: Ctrl-C gives 130" 130 "$?"
check "follow: slog2info -w stopped on QNX" gone "$(fake_w_alive)"
check "follow: nothing on standard error" "" "$(cat "$err")"
check "follow: the remote side kills slog2info when its input ends" 1 "$(grep -c 'read x <&4; kill $w' "$tmp/ssh-log")"

# The connection dies (ssh killed outright): the remote side still stops slog2info -w.
rm -f "$tmp/live" "$tmp/slog2info-w.pid"
perl "$helper" --follow >"$out" 2>"$err" &
follower=$!
wait_for "$tmp/slog2info-w.pid" .
# The follower's child is the fake ssh.
ssh_pid="$(pgrep -P "$follower" | head -1)"
if [[ -n "$ssh_pid" && "$(ps -p "$ssh_pid" -o command=)" == *"$tmp/bin/ssh"* ]]; then kill -KILL "$ssh_pid"; fi
for _ in $(seq 1 50); do [[ "$(fake_w_alive)" == gone ]] && break; sleep 0.1; done
check "follow: a lost connection stops slog2info -w" gone "$(fake_w_alive)"
kill -INT "$follower" 2>/dev/null
wait "$follower" 2>/dev/null

rm -f "$tmp/live" "$tmp/slog2info-w.pid"
perl "$helper" --follow --json -n 2 >"$out" 2>"$err" &
follower=$!
wait_for "$tmp/slog2info-w.pid" .
echo "$new_line" >> "$tmp/live"
wait_for "$out" NEW
sleep 0.5
kill -INT "$follower"
wait "$follower"
check "follow --json: one entry object per line" "3 valid NEW after the follow began" \
  "$(wc -l < "$out" | tr -d ' ') $(perl -MJSON::PP -ne 'my $e = eval { decode_json($_) } or do { print "invalid\n"; exit }; $m = $e->{message}; END { print "valid $m\n" }' "$out")"

rm -f "$tmp/live" "$tmp/slog2info-w.pid"
(sleep 1; echo "$new_line" >> "$tmp/live") &
started="$(perl -MTime::HiRes=time -e 'print time')"
log --json --wait 20 --lines 2 --buffer-set logprobe
elapsed="$(perl -MTime::HiRes=time -e 'printf "%d", time - $ARGV[0]' "$started")"
check "wait: ends soon after a new entry" "0 yes" "$status $([[ $elapsed -lt 6 ]] && echo yes || echo "no (${elapsed}s)")"
check "wait: the last 2 old entries and the new one" "3 1 REC long:,REC done,NEW after" \
  "$(query "$out" 'scalar(@e) . " $j->{new_entries} " . join(",", map { substr($_->{message} =~ s/^<11>\S+ \S+ \S+ \S+ //r, 0, 9) } @e)')"
check "wait: slog2info -w stopped" gone "$(fake_w_alive)"
rm -f "$tmp/live" "$tmp/slog2info-w.pid"
log --json --wait 1 --pid 1
check "wait: none came" "0 0 0" "$status $(query "$out" 'scalar(@e) . " $j->{new_entries}"')"

# ---------------------------------------------------------------------------------------- run --log

# A capture as run --log's script writes it: the program (4000), a child that exited (4001), a child
# still in the program's group (4002), another process that started meanwhile and still runs (4003),
# and a set that was there before (4004).
cat > "$tmp/capture" <<'EOF'
T before
console.16387
other.4004
T after
console.16387
other.4004
prog.4000
prog_child.4001
grandchild.4002
unrelated.4003
T ps
     pid  group name
   16387  16387 proc/boot/slogger2
    4002   4000 tmp/qnx-mac-1/grandchild
    4003   4003 system/bin/unrelated
T slog2info
1794774477.974                   prog.4000                 main*   1    100  2  the program
1794774477.975             prog_child.4001                 main*   1      7  3  an exited child
1794774477.976             grandchild.4002                 main*   1      0  5  in the group
1794774477.977              unrelated.4003                 main*   1      0  5  not the program's
1794774477.978                  other.4004                 main    1      0  5  from before
T end 0
EOF
check "run --log: the program, its exited child and its group, named" "prog:the program,null:an exited child,grandchild:in the group" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'local $/; open(my $f, "<", shift) or die; my $l = Slog::run_log(<$f>, "T", 4000, "prog");
    print join(",", map { ($_->{process} // "null") . ":$_->{message}" } @{$l->{entries}})' "$tmp/capture")"
check "run --log: a capture cut short" "the run's log wasn't read: the script that reads it on QNX didn't finish" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::run_log("T before\n", "T", 1, "p")->{error}')"
check "run --log: no slog2info" "slog2info isn't in QNX's image, so the system log can't be read" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::run_log("T before\nT end 127\n", "T", 1, "p")->{error}')"
check "run --log: JSON with --max-output" '{"entries":[],"matched":0,"omitted":0,"error":null}' \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::run_log_json({ entries => [] }, 300)')"
check "run --log: null without it" null "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print Slog::run_log_json(undef)')"
# The capture script, run here with bash against a fake /dev/shmem/slogger2 and pidin.
mkdir -p "$tmp/shmem/slogger2"
touch "$tmp/shmem/slogger2/console.16387"
capture_parts="$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'print join("\n#AFTER\n", Slog::run_capture_script("T", $ARGV[0]))' "$tmp/run.slog")"
capture_before="${capture_parts%%$'\n'#AFTER$'\n'*}"
capture_after="${capture_parts#*$'\n'#AFTER$'\n'}"
capture_before="${capture_before//\/dev\/shmem/$tmp/shmem}"
capture_after="${capture_after//\/dev\/shmem/$tmp/shmem}"
PATH="$tmp/qnx:$PATH" /bin/bash -c "$capture_before"
touch "$tmp/shmem/slogger2/logprobe.2420753" "$tmp/shmem/slogger2/logprobe_child.2424859" "$tmp/shmem/slogger2/log_probe.2420753" \
  "$tmp/shmem/slogger2/logprobe.2420753..0"
: > "$tmp/slog2info-args"
PATH="$tmp/qnx:$PATH" /bin/bash -c "$capture_after"
check "capture: slog2info asked for the new sets only, once each" "-f -t -s -b log_probe,logprobe,logprobe_child" \
  "$(sed 's/.* -b //' "$tmp/slog2info-args" | tr ',' '\n' | sort | paste -sd, - | sed 's/^/-f -t -s -b /')"
check "capture: the program's entries" "16 null" \
  "$(perl -I"$root/libexec/qnx-mac" -MSlog -e 'local $/; open(my $f, "<", shift) or die; my $l = Slog::run_log(<$f>, "T", 2420753, "log-probe");
    print scalar(@{$l->{entries}}), " ", $l->{error} // "null"' "$tmp/run.slog")"
check "capture: its working files removed" "run.slog" "$(cd "$tmp" && ls run.slog*)"

if [[ $failures -gt 0 ]]; then
  echo "$failures check(s) failed"
  exit 1
fi
echo "all checks passed"
