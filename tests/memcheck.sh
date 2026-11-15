#!/bin/bash
# Checks qnx-mac run --memcheck's parser (libexec/qnx-mac/Memcheck.pm, through memcheck.pl) on the Mac
# alone: events that QNX's librcheck wrote for tests/memerr.c, recorded in tests/memcheck/, read with a
# memerr this test builds with qnx-clang -g, whose stacks must come out as its own source lines. In the
# fixtures the program's addresses are placeholders that this test fills in from its own build, so
# that a new LLVM, which lays the code out differently, doesn't break them:
#   @{line:<text>[+<n>]}   the return address of the first call on the line of tests/memerr.c that
#                          holds <text> (or n lines after it)
#   @{bl:<function>><callee>}   the return address of <function>'s call to <callee>
#   @{at:<text>><instruction>}  the address of the first <instruction> on the line that holds <text>
#                          (where a signal came)
#   @{size}                the size of the program's first segment, as librcheck reports its text
# The rest (librcheck's own frames, libc's, the blocks) is as recorded. Also checks the stderr filter,
# UBSan's report lines and the filter that the run's script applies on QNX. Needs LLVM and the target
# files. With --target, also runs tests/memerr.c and tests/ubcheck.c on QNX with qnx-mac run
# --memcheck and UBSan (tests/target-tests.sh does), in the persistent VM if one is running, else in
# one-shot boots. Exits 0 only if every check passes.
# shellcheck disable=SC2016  # the checks' Perl expressions are single-quoted on purpose
set -uo pipefail
trap 'exit 130' INT

run_on_qnx=false
[[ "${1:-}" != --target ]] || run_on_qnx=true
root="$(cd "$(dirname "$0")/.." && pwd)"
fixtures="$root/tests/memcheck"
llvm="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}"
export QNX_MAC_SYSROOT="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}

# The program, named as on QNX, in a directory of its own, as a run's copies are.
mkdir "$work/run"
(cd "$root" && bin/qnx-clang -g -O0 tests/memerr.c -o "$work/run/memerr") || { echo "FAIL: building memerr"; exit 1; }
"$llvm/bin/llvm-objdump" -d -l --no-show-raw-insn "$work/run/memerr" > "$work/objdump" || exit 1
"$llvm/bin/llvm-readelf" -l "$work/run/memerr" > "$work/segments" || exit 1

# The line of tests/memerr.c (or another file in tests/) that holds <text>.
# Usage: line_of <text> [<n> lines after [<file>]]
line_of() { echo $(( $(grep -nF -- "$1" "$root/tests/${3:-memerr.c}" | head -1 | cut -d: -f1) + ${2:-0} )); }

# Writes the fixture <name> with its placeholders filled in to $work/<name>.events.
fixture() {
  perl -e '
    use strict; use warnings; no warnings "portable";
    my ($fixture, $objdump, $segments, $source) = @ARGV;
    open(my $s, "<", $source) or die; my @source = <$s>; close $s;
    my (%call_on_line, %call_to, %at, $function, $line, $size);
    open(my $d, "<", $objdump) or die;
    while (<$d>) {
      if (/^[0-9a-f]+ <([^>]+)>:/) { $function = $1; $line = undef; next }
      if (/^; .*memerr\.c:(\d+)/) { $line = $1; next }
      if (/^; /) { $line = undef; next }
      $at{"$line>$2"} //= hex($1) if defined $line && /^\s*([0-9a-f]+):\s+(\S+)/;
      next unless /^\s*([0-9a-f]+):\s+(bl|blr)\b(?:\s+\S+\s+<([^>]+)>)?/;
      my $return = hex($1) + 4;
      $call_on_line{$line} //= $return if defined $line;
      $call_to{"$function>$3"} //= $return if defined $function && defined $3;
    }
    open(my $g, "<", $segments) or die;
    while (<$g>) { if (/^\s*LOAD\s+\S+\s+\S+\s+\S+\s+\S+\s+(0x[0-9a-f]+)/) { $size = hex($1); last } }
    local $/; open(my $f, "<", $fixture) or die; my $text = <$f>;
    my ($base) = $text =~ m{file="/tmp/qnx-mac-[0-9a-f]+/memerr",text=(0x[0-9a-f]+)} or die "no program in $fixture\n";
    $base = hex $base;
    $text =~ s/\@\{size\}/$size/g;
    $text =~ s~\@\{line:([^\}]*?)(?:\+(\d+))?\}~
      my ($want, $after) = ($1, $2 // 0);
      my ($n) = grep { index($source[$_], $want) >= 0 } 0 .. $#source;
      die "no line holds $want\n" unless defined $n;
      my $at = $call_on_line{$n + 1 + $after} // die "no call on line " . ($n + 1 + $after) . "\n";
      sprintf("0x%x", $base + $at);
    ~ge;
    $text =~ s~\@\{bl:([^\}]+)\}~ sprintf("0x%x", $base + ($call_to{$1} // die "no call $1\n")) ~ge;
    $text =~ s~\@\{at:([^\}]*?)>(\w+)\}~
      my ($want, $instruction) = ($1, $2);
      my ($n) = grep { index($source[$_], $want) >= 0 } 0 .. $#source;
      die "no line holds $want\n" unless defined $n;
      sprintf("0x%x", $base + ($at{($n + 1) . ">$instruction"} // die "no $instruction on line " . ($n + 1) . "\n"));
    ~ge;
    print $text;
  ' "$fixtures/$1.events" "$work/objdump" "$work/segments" "$root/tests/memerr.c" > "$work/$1.events" ||
    { echo "FAIL: fixture $1"; failures=$((failures + 1)); }
}

# Reads a fixture's result as memcheck.pl prints it. Usage: memcheck <name> [memcheck.pl options]
memcheck() {
  local name="$1"
  shift
  perl "$root/libexec/qnx-mac/memcheck.pl" --json --dir "$work/run" "$@" "$work/$name.events" > "$work/$name.json" 2>"$work/$name.err"
  echo "$?" > "$work/$name.status"
}
# A value from the last result for <name>: a Perl expression on $r. Usage: q <name> <expression>
q() {
  perl -MJSON::PP -e 'local $/; my $r = JSON::PP->new->decode(<STDIN>); my $v = eval $ARGV[0];
    die $@ if $@; print ref $v eq "ARRAY" ? join(",", map { $_ // "null" } @$v) : JSON::PP::is_bool($v) ? ($v ? "true" : "false") : $v // "null"' \
    "$2" < "$work/$1.json" 2>&1
}
# A stack as function@file:line, comma-separated. Usage: stack <name> <perl expression for the stack>
stack() {
  q "$1" "[map { (\$_->{function} // '?') . '@' . ((\$_->{file} // '') =~ s{.*/}{}r) . ':' . (\$_->{line} // '') } @{ $2 }]"
}

for name in overflow double-free bad-free leak leak-stacks threads underflow realloc null fork ubsan; do fixture "$name"; done

# An overrun through memset: the error, its block, and the stack symbolised to memerr.c's lines.
memcheck overflow
check "overflow: memcheck.pl succeeds, says nothing on stderr" "0 " "$(cat "$work/overflow.status") $(cat "$work/overflow.err")"
check "overflow: one error, no leaks, complete" "1 0 true" "$(q overflow '"$r->{error_count} $r->{leak_count} " . ($r->{complete} ? "true" : "false")')"
check "overflow: the error" "10|pointer points to heap but not to a user writable area|memset|null|1" \
  "$(q overflow 'my $e = $r->{errors}[0]; join("|", $e->{code}, $e->{message}, $e->{function}, $e->{signal} // "null", $e->{thread})')"
check "overflow: the block, by the size asked for" "32 malloc 0x2103a609f0" \
  "$(q overflow 'my $b = $r->{errors}[0]{block}; "$b->{bytes} $b->{allocated_by} $b->{address}"')"
check "overflow: the stack, to the calls' lines" \
  "write_past@memerr.c:$(line_of 'static void write_past'),main@memerr.c:$(line_of 'write_past(p, 36)'),_start@crt1.S:80" \
  "$(stack overflow '$r->{errors}[0]{stack}')"
check "overflow: the program's frames have no library" "null,null,null" "$(q overflow '[map { $_->{library} } @{ $r->{errors}[0]{stack} }]')"
check "overflow: the source as compiled" tests/memerr.c "$(q overflow '$r->{errors}[0]{stack}[0]{file}')"
check "overflow: the fields, in order" "tool mode stacks errors leaks error_count leak_count leaked_bytes events_omitted complete truncated unparsed_events status_applied error signal ended_by_signal internal_error_count incomplete_reason warning" \
  "$(perl -e 'local $/; my $t = <STDIN>; my @k; my $d = 0; while ($t =~ /\G(?:"((?:[^"\\]|\\.)*)"(:?)|([{\[])|([}\]])|.)/gs) { if (defined $3) { $d++ } elsif (defined $4) { $d-- } elsif (defined $1 && $2 && $d == 1) { push @k, $1 } } print "@k"' < "$work/overflow.json")"
perl "$root/libexec/qnx-mac/memcheck.pl" --dir "$work/run" "$work/overflow.events" > "$work/overflow.txt"
check "overflow: the text" "$(printf '%s\n' 'qnx-mac: memcheck found 1 error' \
  '  error: in memset: pointer points to heap but not to a user writable area (a 32-byte block from malloc)' \
  "    #0 write_past at tests/memerr.c:$(line_of 'static void write_past')" "    #1 main at tests/memerr.c:$(line_of 'write_past(p, 36)')")" \
  "$(head -4 "$work/overflow.txt")"

# A double free: the block is no longer one, so it has no size or allocator.
memcheck double-free
check "double free: the error" "8 free null null" "$(q double-free 'my $e = $r->{errors}[0]; "$e->{code} $e->{function} " . ($e->{block}{bytes} // "null") . " " . ($e->{block}{allocated_by} // "null")')"
check "double free: at the second free" "main@memerr.c:$(line_of '"double-free"' 3),_start@crt1.S:80" "$(stack double-free '$r->{errors}[0]{stack}')"

# A free of an interior pointer, which also leaks the block.
memcheck bad-free
check "bad free: an error and a leak" "13 1 32" "$(q bad-free '"$r->{errors}[0]{code} $r->{leak_count} $r->{leaked_bytes}"')"
check "bad free: at the free" "main@memerr.c:$(line_of 'free(p + 8)')" "$(stack bad-free '[$r->{errors}[0]{stack}[0]]')"

# Leaks: without --memcheck-stacks they have no stack, and the text says how to get one.
memcheck leak
check "leaks: three, their sizes and the total" "3 100,101,102 303" "$(q leak '"$r->{leak_count} " . join(",", map { $_->{bytes} } @{ $r->{leaks} }) . " $r->{leaked_bytes}"')"
check "leaks: no stacks" "0,0,0" "$(q leak '[map { scalar @{ $_->{stack} } } @{ $r->{leaks} }]')"
perl "$root/libexec/qnx-mac/memcheck.pl" --dir "$work/run" "$work/leak.events" > "$work/leak.txt"
check "leaks: the text" "$(printf '%s\n' 'qnx-mac: memcheck found 3 leaks (303 bytes)' '  leak: 100 bytes from malloc (no stack: use --memcheck-stacks)')" "$(head -2 "$work/leak.txt")"
memcheck leak-stacks --stacks
check "leaks with --memcheck-stacks: the allocation's line" "main@memerr.c:$(line_of 'malloc(100 + i)'),_start@crt1.S:80" "$(stack leak-stacks '$r->{leaks}[0]{stack}')"
check "leaks with --memcheck-stacks: the per-call events are no findings" "0 3 0" "$(q leak-stacks '"$r->{error_count} $r->{leak_count} $r->{unparsed_events}"')"

# Threads: each error has its thread, and a frame in QNX's libc is symbolised from the target files.
memcheck threads
check "threads: three errors, in threads 2 to 4" "2,3,4" "$(q threads '[map { $_->{thread} } @{ $r->{errors} }]')"
check "threads: the thread's function" "write_past@memerr.c:$(line_of 'static void write_past'),overrun@memerr.c:$(line_of 'write_past(p, 20 + (size_t)arg)')" \
  "$(stack threads '[@{ $r->{errors}[0]{stack} }[0, 1]]')"
check "threads: libc's frame names its library" "/proc/boot/libc.so.6" "$(q threads '$r->{errors}[0]{stack}[2]{library}')"
if [[ -f "$QNX_MAC_SYSROOT/target/qnx/aarch64le/lib/libc.so.6" ]]; then
  check "threads: libc's frame is symbolised" __thread_entry "$(q threads '$r->{errors}[0]{stack}[2]{function}')"
fi

# A signal in libc's free (a write before a block damaged its header): the signal, where it came, and
# the program's line under it, with librcheck's frames left out. Its stack starts in libc's signal
# stub; the next frame is where the signal came. The program didn't exit normally, so no leaks.
memcheck underflow
check "underflow: the signal" "15 SIGSEGV SIGSEGV" "$(q underflow '"$r->{errors}[0]{code} $r->{errors}[0]{signal} $r->{signal}"')"
check "underflow: the stack, from the signal stub to the program's free" \
  "__signalstub@sigstub.S:58,mspace_free@malloc.c:1858,free@ptmalloc3.c:411,free@ptmalloc3.c:399,main@memerr.c:$(line_of 'p[-4] = 1;' 1),_start@crt1.S:80" \
  "$(stack underflow '$r->{errors}[0]{stack}')"
check "underflow: librcheck's frames are left out" 0 "$(q underflow 'scalar grep { ($_->{library} // "") =~ /librcheck/ } @{ $r->{errors}[0]{stack} }')"
check "underflow: not complete, and why" "false the program got SIGSEGV, and librcheck doesn't look for leaks then" \
  "$(q underflow '($r->{complete} ? "true" : "false") . " $r->{incomplete_reason}"')"

# A crash (a store through a null pointer): librcheck's handler walks the stack with libunwind, whose
# reads of ELF files librcheck reports as 53 errors of its own. They are left out and counted; the
# signal is the one error, with the program's line where it came.
memcheck null
check "null: one error, the signal, 53 of librcheck's unwinder left out" "1 15 SIGSEGV 53" \
  "$(q null '"$r->{error_count} $r->{errors}[0]{code} $r->{errors}[0]{signal} $r->{internal_error_count}"')"
check "null: where the signal came" "main@memerr.c:$(line_of '*z = 1;')" "$(stack null '[$r->{errors}[0]{stack}[1]]')"
check "null: not complete, though librcheck closed its events" "false SIGSEGV" "$(q null '($r->{complete} ? "true" : "false") . " $r->{signal}"')"
perl "$root/libexec/qnx-mac/memcheck.pl" --dir "$work/run" "$work/null.events" > "$work/null.txt"
check "null: the text" "$(printf '%s\n' 'qnx-mac: memcheck found 1 error' '  error: signal received (SIGSEGV)' \
  "    #0 __signalstub at /builds/workspace/QNXOS_805/build_aarch64/lib/c/1/aarch64/sigstub.S:58" "    #1 main at tests/memerr.c:$(line_of '*z = 1;')" \
  "    #2 _start at /builds/workspace/QNXOS_805/build_aarch64/lib/c/startup/aarch64/crt1.S:80" \
  "qnx-mac: memcheck left out 53 errors that librcheck reported in its own unwinder or UBSan's runtime, not in the program" \
  "qnx-mac: the program got SIGSEGV, and librcheck doesn't look for leaks then")" "$(cat "$work/null.txt")"
# An error of the program's own before the signal: kept, and listed after it.
main_address="$(perl -ne 'print $1 if /merrno=15.*bt=\{[^,]*,[^,]*,(0x[0-9a-f]+)\}/' "$work/null.events")"
MAIN="$main_address" perl -pe 's/bt=\{[^}]*\}/bt={$ENV{MAIN}}/ if /merrno=3,/ && !$done++' < "$work/null.events" > "$work/null-own.events"
memcheck null-own
check "null, with an error of the program's: the signal first, then it; 52 left out" "2 15 3 52" \
  "$(q null-own '"$r->{error_count} $r->{errors}[0]{code} $r->{errors}[1]{code} $r->{internal_error_count}"')"
# What the run's status becomes: librcheck ended the program with SIGABRT (134) after catching SIGSEGV.
signal_status() {
  perl -I"$root/libexec/qnx-mac" -MMemcheck -e 'my ($signo, $status) = @ARGV; my $r = { signo => $signo eq "-" ? undef : $signo };
    my ($s, $qnx) = Memcheck::signal_status($r, $status); print "$s ", $qnx // "null", " ", $r->{ended_by} // "null"' "$@"
}
check "the status: SIGSEGV caught, SIGABRT on QNX: 139" "139 SIGABRT SIGABRT" "$(signal_status 11 134)"
check "the status: a program's own abort stays 134" "134 null null" "$(signal_status 6 134)"
check "the status: another status stays" "0 null null" "$(signal_status 11 0)"
check "the status: no signal caught: 134 stays" "134 null null" "$(signal_status - 134)"

# UBSan's runtime, reporting a signed overflow (memerr built with -fsanitize=undefined): librcheck
# reports what it does looking for the program's binary as 4 errors. They are left out.
memcheck ubsan
check "UBSan's runtime: its errors left out" "0 4 null" \
  "$(q ubsan '"$r->{error_count} $r->{internal_error_count} " . ($r->{error} // "null")')"

# A forked child: its error has the program's frames (it has no LIB events of its own), and the
# program's end, not the child's, says whether leaks were looked for.
memcheck fork
check "fork: the child's error, symbolised with the program's modules" \
  "1 write_past@memerr.c:$(line_of 'static void write_past'),main@memerr.c:$(line_of 'write_past(p, 20);')" \
  "$(q fork '"$r->{error_count} "')$(stack fork '[@{ $r->{errors}[0]{stack} }[0, 1]]')"
check "fork: the child's own pid, complete" "yes true" "$(q fork '($r->{errors}[0]{pid} != 0 ? "yes" : "no") . " " . ($r->{complete} ? "true" : "false")')"
perl -e 'local $/; my $t = <STDIN>; my @end = $t =~ /^(ENDAPPSTREAM=.*)$/mg; my $last = $end[-1]; $t =~ s/^\Q$last\E\n//m; print $t' \
  < "$work/fork.events" > "$work/fork-killed.events"
memcheck fork-killed
check "fork, the program killed after its child exited: not complete" false "$(q fork-killed '$r->{complete} ? "true" : "false"')"

# A leak with neither size nor allocator is a block whose header was overwritten: an error.
perl -pe 's/(LEAK,.*dh=\{uptr=0x[0-9a-f]+),fn=\w+,sz=\d+,usz=\d+/$1/ if /LEAK/ && !$done++' < "$work/leak.events" > "$work/damaged.events"
memcheck damaged
check "a damaged block: an error, not a leak" "1 2 203 null yes" \
  "$(q damaged '"$r->{error_count} $r->{leak_count} $r->{leaked_bytes} " . ($r->{errors}[0]{code} // "null") . " " . ($r->{errors}[0]{message} =~ /\Aa damaged block: its header was overwritten/ ? "yes" : "no")')"

memcheck realloc
check "realloc of a freed block" "8 realloc main@memerr.c:$(line_of 'p = realloc(p, 64)')" \
  "$(q realloc '"$r->{errors}[0]{code} $r->{errors}[0]{function} "')$(stack realloc '[$r->{errors}[0]{stack}[0]]')"

# At most 100 errors and 100 leaks are listed; the counts are of all of them.
perl -e 'local $/; my $t = <STDIN>; my ($err) = $t =~ /^(EV=\{9,.*ERR.*)$/m or die;
  my ($leak) = $ARGV[0]; my ($end) = $t =~ /^(ENDAPPSTREAM.*)$/m; $t =~ s/^ENDAPPSTREAM.*\n?//m;
  print $t; for my $i (1 .. 150) { (my $e = $err) =~ s/^EV=\{9,/EV={1$i,/; print "$e\nE\n" }
  for my $i (1 .. 120) { print "EV={9$i,1,1,0x1,LEAK,7913489,dh={uptr=0x10,fn=malloc,sz=16,usz=8,flag={use}}}\nE\n" } print "$end\n"' \
  < "$work/overflow.events" > "$work/many.events"
memcheck many
check "many: counts of all, 100 of each listed, the rest omitted" "151 120 960 100 100 71" \
  "$(q many '"$r->{error_count} $r->{leak_count} $r->{leaked_bytes} " . scalar(@{ $r->{errors} }) . " " . scalar(@{ $r->{leaks} }) . " $r->{events_omitted}"')"
perl "$root/libexec/qnx-mac/memcheck.pl" --dir "$work/run" "$work/many.events" > "$work/many.txt"
check "many: the text says how many more" "$(printf '%s\n' '  ... and 141 more errors' '  ... and 110 more leaks')" "$(grep '^  \.\.\. and' "$work/many.txt")"

# The text of a stack: control characters escaped; when the first frame of the person's own code is
# beyond the 8 shown (a Rust allocation under std's), the frames before it but the first two go.
text_of() {
  perl -I"$root/libexec/qnx-mac" -MMemcheck -e '
    my @std = ((map { { address => "0x$_", function => "<alloc::alloc::Global>::f$_", file => "src/alloc.rs", line => $_ } } 0 .. 4),
      (map { { address => "0x$_", function => "<u8 as alloc::vec::SpecFromElem>::f$_", file => "/r/lib/rustlib/src/rust/library/alloc/src/vec/mod.rs", line => $_ } } 5 .. 9));
    my %stacks = (
      rust => [@std, { address => "0xa", function => "integration::leaks", file => "tests/integration.rs", line => 13 },
        { address => "0xb", function => "main", file => "tests/integration.rs", line => 20 }],
      escape => [{ address => "0x1", function => undef, file => undef, library => "/tmp/e\e]0;PWNED\e[31mred
q.so" }],
      long => [map { { address => "0x$_", function => "f$_", file => "a.c", line => $_ } } 0 .. 9],
    );
    print Memcheck::stack_text($stacks{$ARGV[0]}, "none")' "$1"
}
check "a stack's text: the person's first frame shown past std's" "$(printf '%s\n' '    #0 <alloc::alloc::Global>::f0 at src/alloc.rs:0' \
  '    #1 <alloc::alloc::Global>::f1 at src/alloc.rs:1' '    ... (8 frames)' '    #10 integration::leaks at tests/integration.rs:13' \
  '    #11 main at tests/integration.rs:20')" "$(text_of rust)"
check "a stack's text: at most 8 frames" "9 #7 f7 at a.c:7" "$(text_of long | wc -l | tr -d ' ') $(text_of long | sed -n 8p | sed 's/^ *//')"
check "a stack's text: control characters escaped" '    #0 0x1 in e\x1b]0;PWNED\x07\x1b[31mred\x0aq.so' "$(text_of escape)"

# --memcheck=abort without a core: no stack, and nothing about a core.
check "abort, no core: the text" "$(printf '%s\n' '  error: in memset: pointer points to heap but not to a user writable area (a 32-byte block from malloc)' '    (no stack with --memcheck=abort)')" \
  "$(perl -I"$root/libexec/qnx-mac" -MMemcheck -e 'my $r = { mode => "abort", errors => [{ code => 10, function => "memset", message => "pointer points to heap but not to a user writable area",
    block => { bytes => 32, allocated_by => "malloc" }, stack => [] }], leaks => [], error_count => 1, leak_count => 0, leaked_bytes => 0 };
    print Memcheck::report_text($r, undef)' | sed -n 2,3p)"

# The hint to build with -fno-builtin: for a report run that found no errors, and only then.
hint_in() { memcheck "$@"; q "$1" '($r->{warning} // "") =~ /-fno-builtin/ ? "yes" : "no"'; }
check "the -fno-builtin hint: report with no errors; not leaks or abort, nor with errors" "yes no no no" \
  "$(hint_in leak) $(hint_in leak --mode leaks) $(hint_in leak --mode abort) $(hint_in overflow)"
perl "$root/libexec/qnx-mac/memcheck.pl" --dir "$work/run" "$work/leak.events" > "$work/leak.txt"
check "the -fno-builtin hint: one line, last" "qnx-mac: hint: memcpy and memset of a constant size are inlined, out of librcheck's sight: build with -fno-builtin to check them" "$(tail -1 "$work/leak.txt")"
memcheck leak --mode leaks
check "--memcheck=leaks: the mode" leaks "$(q leak '$r->{mode}')"

# A file cut at the cap (the run's script sends at most its first part): the part that came is read,
# a line cut in two is left out, and the result says so.
size="$(wc -c < "$work/leak.events" | tr -d ' ')"
cut="$(perl -ne 'if (/LEAK/ && ++$n == 2) { print $pos + 40; exit } $pos += length' "$work/leak.events")"
head -c "$cut" "$work/leak.events" > "$work/cut.events"
memcheck cut --bytes "$size"
check "cut: what came is read" "1 true false 0" "$(q cut '"$r->{leak_count} " . ($r->{truncated} ? "true" : "false") . " " . ($r->{complete} ? "true" : "false") . " $r->{unparsed_events}"')"
check "cut: the error says the counts are a lower bound" yes "$(q cut '$r->{error} =~ /only the first .* were read: the counts are at least these/ ? "yes" : $r->{error}')"
memcheck leak --max 600 --bytes "$size"
check "--max: only the first part is read" "true 0" "$(q leak '($r->{truncated} ? "true" : "false") . " $r->{leak_count}"')"

# Text that isn't librcheck's: never fatal, counted, and the first line shown when nothing could be read.
printf 'EV={1,2,garbage\nEV={1,1,1,0x1,LIB,5}}}\n' > "$work/garbage.events"
memcheck garbage
check "garbage: memcheck.pl still succeeds" 0 "$(cat "$work/garbage.status")"
check "garbage: not understood, and said so" "2 yes" "$(q garbage '"$r->{unparsed_events} " . ($r->{error} =~ /couldn.t read librcheck.s events; the first was: EV=\{1,2,garbage/ ? "yes" : $r->{error})')"
{ cat "$work/overflow.events"; echo 'EV={30,1,1,0x1,NEWKIND,7913489,x={1,2}}'; } > "$work/newkind.events"
memcheck newkind
check "an event of a kind librcheck may add later is passed over" "1 0 null" "$(q newkind '"$r->{error_count} $r->{unparsed_events} " . ($r->{error} // "null")')"
: > "$work/empty.events"
memcheck empty
check "an empty file: the error says so" yes "$(q empty '$r->{error} =~ /librcheck wrote no events/ ? "yes" : $r->{error} // "null"')"

# The filter the run's script applies on QNX: the per-call events and the E lines go, everything else
# stays, the size comes first, the file is removed; no file exits 3.
cp "$fixtures/leak-stacks.events" "$work/qnx.events"
command="$(perl -I"$root/libexec/qnx-mac" -MMemcheck -e 'print Memcheck::filter_command($ARGV[0], 1048576)' "$work/qnx.events")"
/bin/sh -c "$command" > "$work/filtered"
expected="$(grep -v -e ',ALLOC,' -e ',FREE,' -e '^E$' "$fixtures/leak-stacks.events")"
check "QNX's filter: the size, then the events without the per-call ones" "$(printf '%s\n' "$expected" | wc -c | tr -d ' ')
$expected" "$(cat "$work/filtered")"
check "QNX's filter: the file is removed" gone "$([[ -e "$work/qnx.events" || -e "$work/qnx.events.k" ]] && echo there || echo gone)"
/bin/sh -c "$command" > /dev/null
check "QNX's filter: no file exits 3" 3 "$?"
cp "$fixtures/leak-stacks.events" "$work/qnx.events"
command="$(perl -I"$root/libexec/qnx-mac" -MMemcheck -e 'print Memcheck::filter_command($ARGV[0], 100)' "$work/qnx.events")"
check "QNX's filter: at most the cap" 100 "$(/bin/sh -c "$command" | tail -n +2 | wc -c | tr -d ' ')"

# librcheck's lines on standard error: exactly those, and nothing else, only with --memcheck.
lines=$'MALLOC_VERBOSE=1\nMALLOC_EVENTFILE="/tmp/x.memcheck"\ninfo: rcheck, dumping memory leaks...'
filtered() {
  QNX_MAC_MEMCHECK="$1" QNX_MAC_MEMCHECK_LINES="$lines" perl -I"$root/libexec/qnx-mac" -MMemcheck -e '
    print map { Memcheck::librcheck_line($_) ? "" : $_ } <STDIN>' <<'EOF'
MALLOC_VERBOSE=1
the program's own line
MALLOC_EVENTFILE="/tmp/x.memcheck"
MALLOC_VERBOSE=12
 MALLOC_VERBOSE=1
info: rcheck, dumping memory leaks...
info: rcheck, dumping memory leaks... and more
error: rcheck, in backtrace_populate: unw_backtrace failed to generate backtraces to originating function with errno (2) - assuming no unwind tables and disabling backtracing
error: rcheck, in backtrace_populate: unw_backtrace failed to generate backtraces to originating function with errno (22) - assuming no unwind tables and disabling backtracing
error: rcheck, in backtrace_populate: unw_backtrace failed to generate backtraces to originating function with errno (x) - assuming no unwind tables and disabling backtracing
EOF
}
check "stderr filter: librcheck's exact lines go, near misses stay" \
  "$(printf '%s\n' "the program's own line" 'MALLOC_VERBOSE=12' ' MALLOC_VERBOSE=1' 'info: rcheck, dumping memory leaks... and more' \
    'error: rcheck, in backtrace_populate: unw_backtrace failed to generate backtraces to originating function with errno (x) - assuming no unwind tables and disabling backtracing')" \
  "$(filtered report)"
check "stderr filter: nothing goes without --memcheck" 10 "$(filtered "" | wc -l | tr -d ' ')"

# UBSan's runtime reports.
# They are read only from a program that uses UBSan's runtime (QNX_MAC_UBSAN=1, from its NEEDED).
ubsan_reports() {
  QNX_MAC_UBSAN="$1" perl -I"$root/libexec/qnx-mac" -MMemcheck -e 'my $u = Memcheck::Ubsan->new; $u->line($_) for <STDIN>; print $u->to_json, " ", $u->count'
}
ubsan="$(ubsan_reports 1 <<'EOF'
ubcheck: add
src/ubcheck.c:19:54: runtime error: signed integer overflow: 2147483647 + 1 cannot be represented in type 'int'
not: a runtime error: here
/a b/c.cpp:7:3: runtime error: load of null pointer of type 'int'
[1mt.c:22:47:[1m[31m runtime error: [1m[0m[1mshift exponent 32 is too large for 32-bit type 'int'[1m[0m
EOF
)"
check "UBSan's reports, coloured on a terminal too" "[{\"file\":\"src/ubcheck.c\",\"line\":19,\"column\":54,\"message\":\"signed integer overflow: 2147483647 + 1 cannot be represented in type 'int'\"},{\"file\":\"/a b/c.cpp\",\"line\":7,\"column\":3,\"message\":\"load of null pointer of type 'int'\"},{\"file\":\"t.c\",\"line\":22,\"column\":47,\"message\":\"shift exponent 32 is too large for 32-bit type 'int'\"}] 3" "$ubsan"
check "UBSan's reports: none is null" "null" "$(perl -I"$root/libexec/qnx-mac" -MMemcheck -e 'print Memcheck::Ubsan->new->to_json')"
check "UBSan's reports: a program without UBSan's runtime has none" "null 0" "$(echo 'fake.c:12:3: runtime error: this is not UBSan' | ubsan_reports '')"
check "UBSan's reports: at most 100 listed" "100 130" "$(QNX_MAC_UBSAN=1 perl -I"$root/libexec/qnx-mac" -MMemcheck -MJSON::PP -e 'my $u = Memcheck::Ubsan->new;
  $u->line("a.c:$_:1: runtime error: x\n") for 1 .. 130; print scalar(@{ decode_json($u->to_json) }), " ", $u->count')"

# ------------------------------------------------------------------------------------------ on QNX
# With --target: qnx-mac run --memcheck and UBSan on real QNX, in whichever kind of run is current (a
# persistent VM if one is running, else a one-shot boot per run): tests/memerr.c's bugs found with
# their source lines, a core from --memcheck=abort, UBSan's runtime reports and traps, in C and C++.
# Crashes go to a core store of this test's own; the person's is checked to be unchanged.
if [[ "$run_on_qnx" == true ]]; then
  qnx_mac="$root/bin/qnx-mac"
  user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
  user_cores_before="$(ls -A "$user_cores" 2>/dev/null || true)"
  export QNX_MAC_CORE_STORE="$work/cores"
  out="$root/build/tests/memcheck"
  rm -rf "$out"
  mkdir -p "$out"
  (cd "$root" && bin/qnx-clang -g -O0 tests/memerr.c -o "$out/memerr" &&
    mkdir "$out/no-builtin" && bin/qnx-clang -g -O0 -fno-builtin tests/memerr.c -o "$out/no-builtin/memerr" &&
    bin/qnx-clang -g -O0 -fsanitize=undefined tests/ubcheck.c -o "$out/ubcheck" &&
    bin/qnx-clang -g -O2 -fsanitize=undefined,unsigned-integer-overflow,float-divide-by-zero tests/ubcheck.c -o "$out/ubcheck-more" &&
    bin/qnx-clang -g -O2 -fsanitize=undefined,unsigned-integer-overflow,float-divide-by-zero -fsanitize-trap=all tests/ubcheck.c -o "$out/ubcheck-more-trap" &&
    bin/qnx-clang -g -O0 -fsanitize=undefined -fsanitize-trap=all tests/ubcheck.c -o "$out/ubcheck-trap" &&
    bin/qnx-clang++ -g -O0 -fsanitize=undefined -x c++ tests/ubcheck.c -o "$out/ubcheck-cpp") ||
    { echo "FAIL: building the programs for QNX"; exit 1; }
  # Runs a program on QNX with --json; the result is $work/qnx.json. Usage: qrun <name> <run arguments...>
  qrun() {
    local name="$1"
    shift
    "$qnx_mac" run --json "$@" > "$work/$name.json" 2>"$work/$name.err"
    echo "$?" > "$work/$name.status"
  }
  kind="$(if "$qnx_mac" vm status >/dev/null 2>&1; then echo persistent; else echo one-shot; fi)"
  echo "memcheck on QNX: in a $kind run"

  qrun t-overflow --memcheck "$out/memerr" overflow
  check "QNX: the run" "0 $kind" "$(cat "$work/t-overflow.status") $(q t-overflow '$r->{vm}')"
  check "QNX: an overrun through memset, with its stack" \
    "1 10 memset write_past@memerr.c:$(line_of 'static void write_past'),main@memerr.c:$(line_of 'write_past(p, 36)')" \
    "$(q t-overflow '"$r->{memcheck}{error_count} $r->{memcheck}{errors}[0]{code} $r->{memcheck}{errors}[0]{function} "')$(stack t-overflow '[@{ $r->{memcheck}{errors}[0]{stack} }[0, 1]]')"
  check "QNX: librcheck's lines aren't the program's" "" "$(q t-overflow '$r->{stderr}')"
  check "QNX: the program's output is its own" "$(printf 'memerr: overflow\nmemerr: overflow: reached the end')" "$(q t-overflow '$r->{stdout}')"
  qrun t-double --memcheck "$out/memerr" double-free
  check "QNX: a double free, at the second free" "8 main@memerr.c:$(line_of '"double-free"' 3)" \
    "$(q t-double '"$r->{memcheck}{errors}[0]{code} "')$(stack t-double '[$r->{memcheck}{errors}[0]{stack}[0]]')"
  qrun t-leak --memcheck "$out/memerr" leak
  check "QNX: three leaks, the reachable block not one" "3 303 true" \
    "$(q t-leak '"$r->{memcheck}{leak_count} $r->{memcheck}{leaked_bytes} " . ($r->{memcheck}{complete} ? "true" : "false")')"
  qrun t-leak-stacks --memcheck --memcheck-stacks "$out/memerr" leak
  check "QNX: --memcheck-stacks: where the leaks were allocated" "main@memerr.c:$(line_of 'malloc(100 + i)')" \
    "$(stack t-leak-stacks '[$r->{memcheck}{leaks}[0]{stack}[0]]')"
  qrun t-threads --memcheck "$out/memerr" threads
  check "QNX: threads: an overrun in each" "3 overrun" \
    "$(q t-threads '$r->{memcheck}{error_count} . " " . $r->{memcheck}{errors}[0]{stack}[1]{function}')"
  qrun t-realloc --memcheck "$out/memerr" realloc
  check "QNX: realloc of a freed block" "8 realloc" "$(q t-realloc '"$r->{memcheck}{errors}[0]{code} $r->{memcheck}{errors}[0]{function}"')"
  # A crash: librcheck's handler catches the SIGSEGV and ends the program with SIGABRT. The run says
  # the SIGSEGV, as without --memcheck; the signal is the one error, where it came is the program's
  # line; the errors librcheck reports in its unwinder as it walks the stack are left out; the leak
  # made before isn't looked for; librcheck's lines about its unwinder aren't the program's.
  qrun t-null --memcheck --no-core "$out/memerr" null
  check "QNX: a crash under --memcheck: 139, SIGSEGV, from librcheck's event" "139 SIGSEGV memcheck SIGABRT" \
    "$(cat "$work/t-null.status") $(q t-null '"$r->{signal} $r->{signal_source} $r->{memcheck}{ended_by_signal}"')"
  check "QNX: a crash: the signal the one error, at the program's line" "1 15 SIGSEGV main@memerr.c:$(line_of '*z = 1;')" \
    "$(q t-null '"$r->{memcheck}{error_count} $r->{memcheck}{errors}[0]{code} $r->{memcheck}{errors}[0]{signal} "')$(stack t-null '[$r->{memcheck}{errors}[0]{stack}[1]]')"
  check "QNX: a crash: the unwinder's errors left out, not complete, stderr the program's" "yes false " \
    "$(q t-null '($r->{memcheck}{internal_error_count} > 0 ? "yes" : "no") . " " . ($r->{memcheck}{complete} ? "true" : "false") . " $r->{stderr}"')"
  qrun t-raise --memcheck --no-core "$out/memerr" raise
  check "QNX: raise(SIGSEGV) under --memcheck: 139, one error, stderr the program's" "139 SIGSEGV 1 15 " \
    "$(cat "$work/t-raise.status") $(q t-raise '"$r->{signal} $r->{memcheck}{error_count} $r->{memcheck}{errors}[0]{code} $r->{stderr}"')"
  qrun t-raise-plain --no-core "$out/memerr" raise
  check "QNX: raise(SIGSEGV) without --memcheck: the same status" "139 SIGSEGV" "$(cat "$work/t-raise-plain.status") $(q t-raise-plain '$r->{signal}')"
  # What librcheck can see, and what it can't (README "What librcheck finds").
  qrun t-inline --memcheck "$out/memerr" inline
  check "QNX: an inlined memcpy isn't seen, and the hint says to build with -fno-builtin" "0 yes" \
    "$(q t-inline '"$r->{memcheck}{error_count} " . ($r->{memcheck}{warning} =~ /-fno-builtin/ ? "yes" : "no")')"
  qrun t-inline-nb --memcheck "$out/no-builtin/memerr" inline
  check "QNX: the same memcpy built with -fno-builtin is found, with no hint" "1 memcpy null" \
    "$(q t-inline-nb '"$r->{memcheck}{error_count} $r->{memcheck}{errors}[0]{function} " . ($r->{memcheck}{warning} // "null")')"
  qrun t-uaf-memset --memcheck "$out/memerr" uaf-memset
  check "QNX: a use after free through memset is found" "1 memset" "$(q t-uaf-memset '"$r->{memcheck}{error_count} $r->{memcheck}{errors}[0]{function}"')"
  qrun t-store --memcheck "$out/memerr" overflow-store
  check "QNX: plain stores past a block: found only when the block they damaged is freed" "1 free" \
    "$(q t-store '"$r->{memcheck}{error_count} $r->{memcheck}{errors}[0]{function}"')"
  qrun t-big-leak --memcheck "$out/memerr" big-leak
  check "QNX: a leak of 600,000 bytes isn't reported" "0 true" "$(q t-big-leak '"$r->{memcheck}{leak_count} " . ($r->{memcheck}{complete} ? "true" : "false")')"
  # A forked child: its error has the program's frames; its leak isn't reported.
  qrun t-fork --memcheck "$out/memerr" fork
  check "QNX: a forked child's error, symbolised; its leak not reported" "1 main@memerr.c:$(line_of 'write_past(p, 20);') 0" \
    "$(q t-fork '"$r->{memcheck}{error_count} "')$(stack t-fork '[$r->{memcheck}{errors}[0]{stack}[1]]') $(q t-fork '$r->{memcheck}{leak_count}')"
  # --memcheck=leaks: the leaks, and no checks of calls.
  qrun t-leaks-mode --memcheck=leaks "$out/memerr" leak
  check "QNX: --memcheck=leaks: the three leaks" "leaks 3 303" "$(q t-leaks-mode '"$r->{memcheck}{mode} $r->{memcheck}{leak_count} $r->{memcheck}{leaked_bytes}"')"
  qrun t-leaks-mode-overflow --memcheck=leaks "$out/memerr" overflow
  check "QNX: --memcheck=leaks: an overrun isn't looked for, stderr the program's" "0 0 " \
    "$(cat "$work/t-leaks-mode-overflow.status") $(q t-leaks-mode-overflow '"$r->{memcheck}{error_count} $r->{stderr}"')"
  qrun t-clean --memcheck --memcheck-status 3 "$out/memerr" clean
  check "QNX: a clean run: nothing found, status 0" "0 0 0 true" \
    "$(cat "$work/t-clean.status") $(q t-clean '"$r->{memcheck}{error_count} $r->{memcheck}{leak_count} " . ($r->{memcheck}{complete} ? "true" : "false")')"
  qrun t-status --memcheck --memcheck-status 3 "$out/memerr" leak
  check "QNX: --memcheck-status 3 with leaks: 3" 3 "$(cat "$work/t-status.status")"
  # What librcheck can't see (docs): a use after free.
  qrun t-uaf --memcheck "$out/memerr" uaf
  check "QNX: a use after free isn't seen" "0 0" "$(q t-uaf '"$r->{memcheck}{error_count} $r->{memcheck}{leak_count}"')"
  # --memcheck=abort: the first error stops the program; its core's stack reaches the bug.
  qrun t-abort --memcheck=abort "$out/memerr" overflow
  id="$(q t-abort '$r->{core}{id}')"
  check "QNX: --memcheck=abort: SIGABRT, a core, the error" "134 SIGABRT yes 1" \
    "$(cat "$work/t-abort.status") $(q t-abort '$r->{signal}') $([[ "$id" != null ]] && echo yes || echo no) $(q t-abort '$r->{memcheck}{error_count}')"
  "$qnx_mac" core show --json "$id" > "$work/t-show.json" 2>"$work/t-show.err"
  check "QNX: --memcheck=abort: core show reaches write_past and main" "write_past@memerr.c:$(line_of 'static void write_past') main@memerr.c:$(line_of 'write_past(p, 36)')" \
    "$(q t-show 'my ($t) = grep { $_->{id} == $r->{faulting_thread} } @{ $r->{threads} }; join(" ", map { "$_->{function}\@" . ($_->{file} =~ s{.*/}{}r) . ":$_->{line}" } grep { ($_->{function} // "") =~ /\A(?:write_past|main)\z/ } @{ $t->{frames} })')"

  # UBSan's runtime: installed with the program, a report per bug, the program going on.
  for mode in add shift bounds align; do
    qrun "t-ub-$mode" "$out/ubcheck" "$mode"
    check "QNX: UBSan $mode: reported, and the program goes on" "0 yes 1" \
      "$(cat "$work/t-ub-$mode.status") $(q "t-ub-$mode" '$r->{ubsan}[0]{file} =~ /ubcheck\.c\z/ ? "yes" : "no"') $(q "t-ub-$mode" 'scalar grep { /reached the end/ } split /\n/, $r->{stdout}')"
  done
  check "QNX: UBSan add: its line and message" "$(line_of 'INT_MAX - 1 + n + 1' 0 ubcheck.c) signed integer overflow" \
    "$(q t-ub-add '"$r->{ubsan}[0]{line} " . ($r->{ubsan}[0]{message} =~ s/:.*//r)')"
  check "QNX: UBSan bounds: its line" "$(line_of 'table[3 + n]' 0 ubcheck.c)" "$(q t-ub-bounds '$r->{ubsan}[0]{line}')"
  qrun t-ub-clean "$out/ubcheck" clean
  check "QNX: UBSan, no bug: ubsan null" "0 null" "$(cat "$work/t-ub-clean.status") $(q t-ub-clean '$r->{ubsan}')"
  qrun t-ub-cpp "$out/ubcheck-cpp" add
  check "QNX: UBSan in C++: reported" "0 $(line_of 'INT_MAX - 1 + n + 1' 0 ubcheck.c)" "$(cat "$work/t-ub-cpp.status") $(q t-ub-cpp '$r->{ubsan}[0]{line}')"
  # The checks beyond undefined's, and object-size (from -O1): reported, or trapped.
  for mode in unsigned float-divide object-size; do
    qrun "t-ub-$mode" "$out/ubcheck-more" "$mode"
    check "QNX: UBSan $mode: reported at its line" "0 $(line_of "\"$mode\"" 0 ubcheck.c)" \
      "$(cat "$work/t-ub-$mode.status") $(q "t-ub-$mode" '$r->{ubsan}[0]{line}')"
    qrun "t-ub-$mode-trap" --no-core "$out/ubcheck-more-trap" "$mode"
    check "QNX: UBSan $mode, trap mode: SIGTRAP" "133 SIGTRAP" "$(cat "$work/t-ub-$mode-trap.status") $(q "t-ub-$mode-trap" '$r->{signal}')"
  done
  # UBSan's runtime with --memcheck: what librcheck reports in libubsan is left out.
  qrun t-ub-memcheck --memcheck "$out/ubcheck" add
  check "QNX: UBSan with --memcheck: the report, and no error of libubsan's" "0 1 0 yes" \
    "$(cat "$work/t-ub-memcheck.status") $(q t-ub-memcheck 'scalar(@{ $r->{ubsan} }) . " $r->{memcheck}{error_count} " . ($r->{memcheck}{internal_error_count} > 0 ? "yes" : "no")')"
  # Trap mode: SIGTRAP, and core show names the check.
  qrun t-trap "$out/ubcheck-trap" bounds
  check "QNX: UBSan trap mode: SIGTRAP, a core" "133 SIGTRAP yes" \
    "$(cat "$work/t-trap.status") $(q t-trap '$r->{signal}') $(q t-trap 'defined $r->{core}{id} ? "yes" : "no"')"
  "$qnx_mac" core show --json "$(q t-trap '$r->{core}{id}')" > "$work/t-trap-show.json" 2>"$work/t-trap-show.err"
  check "QNX: UBSan trap mode: core show names the check" "Array index out of bounds" \
    "$(q t-trap-show 'my ($t) = grep { $_->{id} == $r->{faulting_thread} } @{ $r->{threads} }; $t->{ubsan_check}')"
  qrun t-trap-clean "$out/ubcheck-trap" clean
  check "QNX: UBSan trap mode, no bug: 0" 0 "$(cat "$work/t-trap-clean.status")"

  check "QNX: the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null || true)"
fi

if [[ $failures -gt 0 ]]; then
  echo "memcheck: $failures FAILED"
  exit 1
fi
echo "memcheck: PASS"
