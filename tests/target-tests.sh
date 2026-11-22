#!/bin/bash
# Build the tests/gonogo programs natively with qnx-mac, run each on QNX 8.0 in QEMU with `qnx-mac
# run`, check that a program has sockets, that run --log brings back its system log entries and that
# run --coverage brings back its profiles (tests/coverage.sh --target), run the
# CMake and Rust projects and the qnx-mac new templates on QNX (tests/cmake.sh, tests/cargo.sh and
# tests/new.sh with --target), and exit 0 only if
# every check passes. Passes with or
# without a persistent VM (`qnx-mac vm start`), which makes it much faster.
set -euo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests"
mkdir -p "$out"
# Tests never write to the person's core store: a crash here is kept in a store of this test's own,
# and the person's is checked to be unchanged at the end.
user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null || true)"
export QNX_MAC_CORE_STORE="$out/target-tests-cores"
rm -rf "$QNX_MAC_CORE_STORE"

"$root/bin/qnx-mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/gonogo.c" -o "$out/gonogo-c" -lm
"$root/bin/qnx-mac" build -std=gnu++17 -D_QNX_SOURCE -O2 -Wall -Wextra "$root/tests/gonogo.cpp" -o "$out/gonogo-cpp"
"$root/bin/qnx-mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/sockets.c" -o "$out/sockets" -lsocket

# Shared libraries, built both ways CMake and Makefiles do: -shared with a source, and from -fPIC
# objects. The libraries are installed next to the program with --file.
build_shared() {
  local suffix="$1" driver="$2" source="$3" std="$4" extra=("${@:5}")
  local flags=(-std="$std" -O2 -Wall -Wextra ${extra[@]+"${extra[@]}"})
  "$root/bin/$driver" "${flags[@]}" -shared -DGONOGO_LIBRARY "$source" \
    -Wl,-soname,"libgonogo-shared-$suffix.so.1" -o "$out/libgonogo-shared-$suffix.so.1"
  "$root/bin/$driver" "${flags[@]}" -fPIC -DGONOGO_PLUGIN -c "$source" -o "$out/plugin-$suffix.o"
  "$root/bin/$driver" -shared "$out/plugin-$suffix.o" "$out/libgonogo-shared-$suffix.so.1" \
    -o "$out/libgonogo-plugin-$suffix.so"
  "$root/bin/$driver" "${flags[@]}" "$source" "$out/libgonogo-shared-$suffix.so.1" -o "$out/gonogo-shared-$suffix"
}
build_shared c qnx-clang "$root/tests/gonogo-shared.c" gnu17
build_shared cpp qnx-clang++ "$root/tests/gonogo-shared.cpp" gnu++17 -D_QNX_SOURCE

# <atomic.h>: the same program built by qnx-clang (as C and as C++) and by qcc, compared on QNX.
"$root/bin/qnx-clang" -std=gnu17 -O2 -Wall -Wextra "$root/tests/gonogo-atomic.c" -o "$out/gonogo-atomic-c"
"$root/bin/qnx-clang++" -std=gnu++17 -D_QNX_SOURCE -O2 -Wall -Wextra -x c++ "$root/tests/gonogo-atomic.c" \
  -o "$out/gonogo-atomic-cpp"
(cd "$root" && bin/qnx-mac container qcc -Vgcc_ntoaarch64le -std=gnu17 -O2 -Wall -Wextra tests/gonogo-atomic.c \
  -o build/tests/gonogo-atomic-qcc)

failed=()
for program in gonogo-c gonogo-cpp; do
  if ! "$root/bin/qnx-mac" run "$out/$program"; then
    failed+=("$program")
  fi
done

for suffix in c cpp; do
  if ! "$root/bin/qnx-mac" run --file "$out/libgonogo-shared-$suffix.so.1" \
    --file "$out/libgonogo-plugin-$suffix.so" "$out/gonogo-shared-$suffix"; then
    failed+=("gonogo-shared-$suffix")
  fi
done

if ! /bin/bash "$root/tests/cmake.sh" --target; then
  failed+=("cmake")
fi

# Every qnx-mac new template, generated, built, and its tests run on QNX, and failing when broken.
if ! /bin/bash "$root/tests/new.sh" --target; then
  failed+=("new")
fi

# qnx-mac run --memcheck (QNX's librcheck) and UBSan on QNX: tests/memerr.c and tests/ubcheck.c.
if ! /bin/bash "$root/tests/memcheck.sh" --target; then
  failed+=("memcheck")
fi

# qnx-mac run --coverage on QNX: tests/coverage/covspike.c's counts, line by line; skipped without
# QNX_MAC_COVERAGE_SOURCES, from which the profile runtime is built without the network.
if ! /bin/bash "$root/tests/coverage.sh" --target; then
  failed+=("coverage")
fi

# qnx-mac run --log: what tests/log-probe.c and its child wrote to QNX's system log, in whichever
# kind of run this is (tests/vm-tests.sh checks qnx-mac log itself in the persistent VM).
"$root/bin/qnx-mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/log-probe.c" -lslog2 -o "$out/log-probe" >/dev/null
log_tag="T$$"
# With --daemon, two more children leave the program's process group (setsid(), procmgr_daemon())
# and still run at its end: they count too, named, in both kinds of run.
"$root/bin/qnx-mac" run --json --no-core --log "$out/log-probe" --daemon "$log_tag" >"$out/log-probe.json" || true
# shellcheck disable=SC2016  # a Perl expression
log_result="$(perl -MJSON::PP -e 'local $/; my $j = JSON::PP->new->utf8->decode(<STDIN>); my $l = $j->{log} or exit;
  my @mine = grep { index($_->{message}, $ARGV[0]) >= 0 } @{$l->{entries}};
  my @child = grep { $_->{buffer_set} eq "logprobe_child" } @mine;
  my @daemons = grep { $_->{buffer_set} =~ /\Alogprobe_(pm)?daemon\z/ && ($_->{process} // "") eq "log-probe" } @mine;
  print "$j->{exit_code} ", scalar(@mine), " ", scalar(@child), " ", scalar(@daemons), " ", $l->{error} // "null"' "$log_tag" < "$out/log-probe.json" 2>&1)"
if [[ "$log_result" == "0 17 1 2 null" ]]; then
  echo "target-tests: ok run --log ($(perl -MJSON::PP -e 'local $/; print JSON::PP->new->decode(<STDIN>)->{vm}' < "$out/log-probe.json"))"
else
  echo "target-tests: FAIL run --log: expected [0 17 1 2 null], got [$log_result]"
  failed+=("run-log")
fi
# More than run --log brings back (1 MB of the reader's text in a one-shot run, 16 MB in the persistent
# VM): log-probe --flood writes 6,000 entries of 200 bytes, about 2.8 MB of it. Whole entries come
# back, the rest is counted, and nothing is an error.
"$root/bin/qnx-mac" run --json --no-core --log "$out/log-probe" --flood 6000 "$log_tag" >"$out/log-flood.json" || true
# shellcheck disable=SC2016  # a Perl expression
flood_result="$(perl -MJSON::PP -e 'local $/; my $j = JSON::PP->new->utf8->decode(<STDIN>); my $l = $j->{log} or exit;
  my @mine = grep { $_->{buffer_set} eq "logflood" } @{$l->{entries}};
  my $whole = !grep { $_->{message} !~ /\A\Q$ARGV[0]\E flood \d{6} f{180}\z/ } @mine;
  my $cut = $j->{vm} eq "one-shot" ? ($l->{size_omitted} > 0 ? "limit-kept" : "not-cut") : ($l->{size_omitted} == 0 ? "limit-kept" : "cut-in-the-VM");
  print "$j->{exit_code} ", scalar(@mine) + $l->{size_omitted}, " ", ($whole ? "whole" : "broken"), " $cut ", $l->{error} // "null"' "$log_tag" < "$out/log-flood.json" 2>&1)"
if [[ "$flood_result" == "0 6000 whole limit-kept null" ]]; then
  echo "target-tests: ok run --log over its limit ($(perl -MJSON::PP -e 'local $/; my $j = JSON::PP->new->decode(<STDIN>); print "$j->{vm}: $j->{log}{matched} kept, $j->{log}{size_omitted} left out"' < "$out/log-flood.json"))"
else
  echo "target-tests: FAIL run --log over its limit: expected [0 6000 whole limit-kept null], got [$flood_result]"
  failed+=("run-log-flood")
fi

# A program that a stop signal stops, by itself or from another process (tests/vm-probe.c): QNX's
# shell takes the stop for the program's end, with status 0; the run reports it as killed by that
# signal, and ends it, in whichever kind of run this is.
"$root/bin/qnx-mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/vm-probe.c" -o "$out/vm-probe" >/dev/null
for probe_case in "stop STOP 151" "stopped-by TTOU 155"; do
  read -r stop_mode stop_signal stop_status <<< "$probe_case"
  "$root/bin/qnx-mac" run --json --no-core --timeout 120 "$out/vm-probe" "$stop_mode" "$stop_signal" >"$out/stop.json" || true
  # shellcheck disable=SC2016  # a Perl expression
  stop_result="$(perl -MJSON::PP -e 'local $/; my $j = JSON::PP->new->utf8->decode(<STDIN>);
    print join(" ", $j->{exit_code}, $j->{signal} // "null", $j->{signal_source} // "null", $j->{stdout} =~ /continued/ ? "continued" : "no")' \
    < "$out/stop.json" 2>&1)"
  if [[ "$stop_result" == "$stop_status SIG$stop_signal stop no" ]]; then
    echo "target-tests: ok a program $stop_mode SIG$stop_signal ($(perl -MJSON::PP -e 'local $/; print JSON::PP->new->decode(<STDIN>)->{vm}' < "$out/stop.json"))"
  else
    echo "target-tests: FAIL a program $stop_mode SIG$stop_signal: expected [$stop_status SIG$stop_signal stop no], got [$stop_result]"
    failed+=("stop-$stop_signal")
  fi
done

# Rust: the project in tests/rust, built with qnx-mac cargo and run and tested on QNX. Skipped without
# a Rust toolchain that has rust-src.
if ! /bin/bash "$root/tests/cargo.sh" --target; then
  failed+=("cargo")
fi

# Each build's results must pass its own checks and match qcc's line for line.
for program in gonogo-atomic-c gonogo-atomic-cpp gonogo-atomic-qcc; do
  if ! "$root/bin/qnx-mac" run "$out/$program" | tee "$out/$program.out"; then
    failed+=("$program")
  fi
done
grep '^atomic-table:' "$out/gonogo-atomic-qcc.out" > "$out/atomic-table-qcc" || true
qcc_results="$(wc -l < "$out/atomic-table-qcc" | tr -d ' ')"
for program in gonogo-atomic-c gonogo-atomic-cpp; do
  grep '^atomic-table:' "$out/$program.out" > "$out/atomic-table-$program" || true
  if [[ "$qcc_results" -ge 500 ]] && diff "$out/atomic-table-qcc" "$out/atomic-table-$program" >/dev/null; then
    echo "target-tests: ok $program results match qcc ($qcc_results lines)"
  else
    echo "target-tests: FAIL $program results differ from qcc ($qcc_results lines)"
    failed+=("$program-versus-qcc")
  fi
done

# A listener on the Mac that sockets.c must not be able to reach from QNX. It accepts connections on
# every interface, so that a VM with an open network would get through.
listener_port="$out/listener-port"
rm -f "$listener_port"
perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => "0.0.0.0", LocalPort => 0) or die $!;
  open(my $f, ">", $ARGV[0]) or die $!; print $f $s->sockport, "\n"; close $f; while (my $c = $s->accept) { close $c }' \
  "$listener_port" &
listener=$!
trap 'kill "$listener" 2>/dev/null || true' EXIT
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [[ -s "$listener_port" ]] && break
  sleep 0.2
done
if ! "$root/bin/qnx-mac" run "$out/sockets" "$(cat "$listener_port")"; then
  failed+=(sockets)
fi

if [[ "$(ls -A "$user_cores" 2>/dev/null)" != "$user_cores_before" ]]; then
  echo "FAIL: the person's core store changed: $user_cores"
  failed+=(core-store)
fi

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "target-tests: FAILED ${failed[*]}"
  exit 1
fi
echo "target-tests: PASS"
