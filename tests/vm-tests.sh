#!/bin/bash
# Checks the persistent VM on real QNX 8.0 in QEMU: vm start, deploy and run, exit statuses, timeouts,
# stdout and stderr, concurrent runs, vm shell, vm stop, and the fallback to a one-shot run. It starts
# and stops its own VM, so it won't run if a persistent VM is already up. Takes about a minute. Needs
# the installed SDP.
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests"
mkdir -p "$out"
qnx_mac="$root/bin/qnx-mac"
failures=0
# Tests never write to the person's core store: a crash here is kept in a store of this test's own,
# and the person's is checked to be unchanged at the end.
user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null)"
export QNX_MAC_CORE_STORE="$out/vm-tests-cores"
rm -rf "$QNX_MAC_CORE_STORE"

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}
json() {  # Usage: json <file> <field>
  perl -MJSON::PP -e 'local $/; open(my $f, "<", shift) or die; my $v = JSON::PP->new->utf8->decode(<$f>)->{$ARGV[0]};
    print defined $v ? (JSON::PP::is_bool($v) ? ($v ? "true" : "false") : $v) : "null"' "$1" "$2"
}
valid_json() {
  perl -MJSON::PP -e 'local $/; JSON::PP->new->utf8->decode(<STDIN>); print "valid"' < "$1" 2>/dev/null
}
run() {  # Runs and leaves the JSON in $result, the status in $status.
  "$qnx_mac" run --json "$@" >"$result" 2>"$out/vm-tests.err"
  status=$?
}
result="$out/vm-tests.json"
# The deploy directories in QNX's /tmp, or why they couldn't be listed (ls is in /proc/boot).
deploy_dirs() {
  local listing
  listing="$("$qnx_mac" vm shell -- /proc/boot/ls /tmp 2>&1)" || { echo "couldn't list /tmp: $listing"; return; }
  grep qnx-mac- <<< "$listing" || true
}

"$qnx_mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/vm-probe.c" -o "$out/vm-probe" || exit 1
"$qnx_mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/log-probe.c" -lslog2 -o "$out/log-probe" >/dev/null || exit 1
probe="$out/vm-probe"

# A program that needs a shared library installed next to it with --file, and loads a plugin the same way.
gonogo="$root/tests/gonogo-shared.c"
"$root/bin/qnx-clang" -std=gnu17 -O2 -shared -DGONOGO_LIBRARY "$gonogo" -Wl,-soname,libgonogo-shared-c.so.1 \
  -o "$out/libgonogo-shared-c.so.1" || exit 1
"$root/bin/qnx-clang" -std=gnu17 -O2 -fPIC -DGONOGO_PLUGIN -c "$gonogo" -o "$out/plugin-c.o" || exit 1
"$root/bin/qnx-clang" -shared "$out/plugin-c.o" "$out/libgonogo-shared-c.so.1" -o "$out/libgonogo-plugin-c.so" || exit 1
"$root/bin/qnx-clang" -std=gnu17 -O2 "$gonogo" "$out/libgonogo-shared-c.so.1" -o "$out/gonogo-shared-c" || exit 1
shared_files=(--file "$out/libgonogo-shared-c.so.1" --file "$out/libgonogo-plugin-c.so" "$out/gonogo-shared-c")

before="$("$qnx_mac" vm status --json)" || true
if [[ "$before" == *'"state":"running"'* || "$before" == *'"state":"starting"'* ]]; then
  echo "vm-tests: a persistent VM is already running; stop it first (qnx-mac vm stop)" >&2
  exit 2
fi
# The forwards the test adds are saved in QNX_MAC_HOME, which may be the person's own: a test that is
# interrupted removes them too, or every later vm start would open their ports.
test_forwards=""
cleanup() {
  local port
  for port in $test_forwards; do "$qnx_mac" vm forward rm "$port" >/dev/null 2>&1; done
  "$qnx_mac" vm stop >/dev/null 2>&1
  QNX_MAC_HOME="$out/home with space" "$qnx_mac" vm stop >/dev/null 2>&1
  # The output of the servers it ran on QNX, one per port, which would otherwise pile up run by run.
  for port in $test_forwards; do rm -f "$out/forward-serve.$port.out"; done
}
trap cleanup EXIT

# shellcheck disable=SC2012  # only compared with itself
ssh_before="$(ls -l "$HOME/.ssh" 2>/dev/null | shasum)"
"$qnx_mac" vm start --json >"$result" 2>"$out/vm-tests.err"
check "vm start succeeds" 0 "$?"
cat "$out/vm-tests.err" >&2
check "vm start: valid JSON" valid "$(valid_json "$result")"
check "vm start: state" running "$(json "$result" state)"
qemu="$(json "$result" pid)"
port="$(json "$result" ssh_port)"

"$qnx_mac" vm status --json >"$result"
check "vm status: exit 0 when running" 0 "$?"
check "vm status: healthy" true "$(json "$result" healthy)"

"$qnx_mac" vm start --json >"$result" 2>/dev/null
check "a second vm start is a no-op" true "$(json "$result" already_running)"

# Only root can log in, and only with the VM's key: mkqnximage's image has a qnxuser account whose
# password is qnxuser, and anyone on the Mac can reach the port. Prints logged-in, refused or the
# reason it couldn't tell. Usage: password_login <user> <password|keyboard-interactive>
password_login() {
  # shellcheck disable=SC2016  # Tcl variables
  LOGIN_PORT="$port" LOGIN_USER="$1" LOGIN_METHOD="$2" expect -c 'set timeout 60
    spawn ssh -F /dev/null -p $env(LOGIN_PORT) -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o PubkeyAuthentication=no -o PreferredAuthentications=$env(LOGIN_METHOD) -o NumberOfPasswordPrompts=1 \
      -o IdentityAgent=none $env(LOGIN_USER)@127.0.0.1 id
    expect {
      -nocase "password:" { sleep 0.5; send "qnxuser\r"; exp_continue }
      "uid=" { puts "\nRESULT logged-in"; exit 0 }
      "Permission denied" { puts "\nRESULT refused"; exit 0 }
      timeout { puts "\nRESULT timeout"; exit 0 }
      eof { puts "\nRESULT closed"; exit 0 }
    }' 2>&1 | sed -n 's/^RESULT //p' | tr -d '\r'
}
if command -v expect >/dev/null; then
  for method in keyboard-interactive password; do
    check "no $method login as qnxuser" refused "$(password_login qnxuser "$method")"
    check "no $method login as root" refused "$(password_login root "$method")"
  done
else
  echo "skipped: password logins (needs expect)"
fi

# The kernel lock stays with the VM's QEMU: nothing else may take the VM.
check "the VM lock is held by QEMU" "held" "$(perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; print flock($f, LOCK_EX|LOCK_NB) ? "free" : "held"' "${QNX_MAC_HOME:-$HOME/.qnx-mac}/vm/vm.lock")"

# Runs deploy into the running VM.
run "$probe" exit 0
check "run: exit 0" 0 "$status"
check "run: uses the persistent VM" persistent "$(json "$result" vm)"
check "run: boot_seconds is 0" yes "$([[ "$(json "$result" boot_seconds)" == 0* ]] && echo yes || echo no)"

run "$probe" exit 7
check "run: the program's status" 7 "$status"
check "run: JSON ok is false" false "$(json "$result" ok)"

# shellcheck disable=SC2016  # the $HOME must reach the program unexpanded
run "$probe" args "two words" "it's quoted" 'say "hi"' 'back\slash' '$HOME' ''
# shellcheck disable=SC2016  # literal
check "run: arguments with spaces and quotes" "$(printf '[two words]\n[it'"'"'s quoted]\n[say "hi"]\n[back\\slash]\n[$HOME]\n[]')" "$(json "$result" stdout)"

printf 'hello from a file\n' > "$out/note file.txt"
cp "$out/note file.txt" "$out/note.txt"
run --file "$out/note.txt" "$probe" file note.txt
check "run: --file is next to the program" "file says: hello from a file" "$(json "$result" stdout)"
run "$probe" streams
check "run: separate stderr" "to stderr" "$(json "$result" stderr)"
check "run: separate stdout" "to stdout" "$(json "$result" stdout)"
check "run: the program's status 3" 3 "$status"
check "run: output has both" "$(printf 'to stdout\nto stderr')" "$(json "$result" output)"

run "$probe" bytes
check "run: invalid UTF-8 and control characters give valid JSON" valid "$(valid_json "$result")"

run "$probe" stdin
check "run: stdin is empty" "stdin was empty" "$(json "$result" stdout)"

# The same output and environment as in a one-shot run (checked again below): carriage returns kept,
# and none of the variables sshd adds.
cr_output="$(printf 'a\r\nb\rc\n\r\nd\r')"
run "$probe" cr
check "run: carriage returns are kept" "$cr_output" "$(json "$result" stdout)"
run "$probe" env
check "run: no variables from sshd" "" "$(json "$result" stdout | grep -E '^(SSH_[A-Z_]*|USER|LOGNAME|SHELL|MAIL)=' || true)"
check "run: QNX's library path after the run's directory" 1 \
  "$(json "$result" stdout | grep -cE '^LD_LIBRARY_PATH=/tmp/qnx-mac-[0-9a-f]+:/proc/boot:/system/lib:/system/lib/dll$')"
# --env: the variables reach the program intact, LD_LIBRARY_PATH's after the run's directory, and a PATH
# of the program's own doesn't stop the run from reporting.
# shellcheck disable=SC2016  # the $HOME must reach the program unexpanded
env_args=(--env E1=1 --env 'E2=two words, "q" '"'"'s $HOME' --env $'E3=l1\nl2' --env LD_LIBRARY_PATH=/mine --env PATH=/nonexistent)
# shellcheck disable=SC2016  # literal
env_expected="$(printf '%s\n' E1=1 'E2=two words, "q" '"'"'s $HOME' E3=l1 l2 PATH=/nonexistent)"
# The variables' lines in the program's environment, E3's second line included, sorted.
env_lines() {
  local stdout
  stdout="$(json "$result" stdout)"
  { grep -E '^(E[12]|PATH)=' <<< "$stdout"; grep -A1 '^E3=' <<< "$stdout"; } | LC_ALL=C sort
}
run "${env_args[@]}" "$probe" env
check "run --env: the program's status" 0 "$status"
check "run --env: the variables reach the program intact" "$(LC_ALL=C sort <<< "$env_expected")" "$(env_lines)"
check "run --env LD_LIBRARY_PATH: after the run's directory" 1 \
  "$(json "$result" stdout | grep -cE '^LD_LIBRARY_PATH=/tmp/qnx-mac-[0-9a-f]+:/mine$')"

run "$probe" abort
check "run: a crash gives 128+signal" 134 "$status"
check "run: the signal is named" SIGABRT "$(json "$result" signal)"
check "run: the shell's message stays out" "" "$(json "$result" stderr)"

# A shared library installed with --file is found through the per-run directory on the library path.
run "${shared_files[@]}"
check "run: a shared library installed with --file loads" 0 "$status"
check "run: shared library, persistent VM" persistent "$(json "$result" vm)"

# A timeout kills the program on QNX and leaves the VM up.
start=$SECONDS
run --timeout 3 "$probe" sleep
check "timeout: status 124" 124 "$status"
check "timeout: JSON error" "the program didn't finish within 3s" "$(json "$result" error)"
check "timeout: returned promptly" yes "$([[ $((SECONDS - start)) -le 10 ]] && echo yes || echo no)"
sleep 1
"$qnx_mac" vm shell -- /proc/boot/pidin -f an >"$out/vm-tests.pidin" 2>&1
check "timeout: nothing left running on QNX" "" "$(grep -E 'vm-probe' "$out/vm-tests.pidin" || true)"
check "timeout: the VM stays up" 0 "$("$qnx_mac" vm status >/dev/null; echo $?)"

# A child the program leaves running in its process group is killed when the program exits. One that
# moved to a session of its own (setsid) escapes, as documented; vm stop ends it.
run "$probe" orphan
check "a child left running: the run's status" 0 "$status"
sleep 1
"$qnx_mac" vm shell -- /proc/boot/pidin -f an >"$out/vm-tests.pidin" 2>&1
check "a child left running is killed" "" "$(grep -E 'vm-probe' "$out/vm-tests.pidin" || true)"

# Ctrl-C (SIGINT to the process group, as a terminal sends it) and SIGTERM to qnx-mac alone, as a
# harness that kills its child sends it: the program and its child are killed on QNX, the run's
# directory is removed, and exactly one JSON result comes out with the signal's status.
for case in "INT group 130" "TERM process 143"; do
  read -r signal target code <<< "$case"
  perl -e 'setpgrp(0, 0); exec @ARGV' "$qnx_mac" run --json "$probe" sleep >"$result" 2>"$out/vm-tests.err" &
  runner=$!
  sleep 4  # the deploy takes under a second
  if [[ "$target" == group ]]; then kill -"$signal" -- "-$runner"; else kill -"$signal" "$runner"; fi
  wait "$runner"
  check "SIG$signal during a run: status $code" "$code" "$?"
  sleep 1
  check "SIG$signal during a run: one JSON result" "valid 1" "$(valid_json "$result") $(grep -c . "$result")"
  "$qnx_mac" vm shell -- /proc/boot/pidin -f an >"$out/vm-tests.pidin" 2>&1
  check "SIG$signal during a run: nothing left running on QNX" "" "$(grep -E 'vm-probe' "$out/vm-tests.pidin" || true)"
  check "SIG$signal during a run: its directory is removed" "" "$(deploy_dirs)"
done

# The working directory is the deploy directory, argv[0]'s: /tmp/qnx-mac-<unique>, which getcwd
# gives as /data/var/tmp/qnx-mac-<unique>, since /tmp is a link to it.
run "$probe" whereami
argv0="$(json "$result" stdout | sed -n 1p)"
deploy_dir="${argv0%/*}"
check "run: argv[0] is in a deploy directory" yes "$([[ "$deploy_dir" == /tmp/qnx-mac-* ]] && echo yes || echo "no: $argv0")"
check "run: the program's working directory is its deploy directory" "/data/var$deploy_dir" "$(json "$result" stdout | sed -n 2p)"
# Deploy directories don't pile up.
check "run: no deploy directory is left" "" "$(deploy_dirs)"

# Runs at once don't interfere.
pids=()
for i in 1 2 3 4 5 6; do
  (
    code=$((40 + i))
    "$qnx_mac" run --json "$probe" exit "$code" >"$out/vm-tests.par.$i" 2>/dev/null
    echo "$? $code" >"$out/vm-tests.par.$i.status"
  ) &
  pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done
parallel=""
for i in 1 2 3 4 5 6; do
  read -r got want < "$out/vm-tests.par.$i.status"
  [[ "$got" == "$want" ]] || parallel="$parallel $i"
done
check "concurrent runs: each gets its own result" "" "$parallel"
check "concurrent runs: no deploy directory is left" "" "$(deploy_dirs)"

# A program that a stop signal stops, by itself or from another process: QNX's shell returns from
# wait as if it had ended, with status 0. The run reports it as killed by that signal, and ends it.
for probe_case in "stop STOP 151" "stop TSTP 152" "stop TTIN 154" "stop TTOU 155" "stopped-by STOP 151" "stopped-by TTOU 155"; do
  read -r stop_mode stop_signal stop_status <<< "$probe_case"
  run --timeout 60 "$probe" "$stop_mode" "$stop_signal"
  check "a program $stop_mode SIG$stop_signal: its status, signal and source, ended at once" \
    "$stop_status false SIG$stop_signal stop no" \
    "$status $(json "$result" ok) $(json "$result" signal) $(json "$result" signal_source) $(json "$result" stdout | grep -q continued && echo continued || echo no)"
done
"$qnx_mac" run --timeout 60 "$probe" stop STOP >/dev/null 2>"$out/vm-tests.err"
check "a stopped program: the text says so" \
  "qnx-mac: the program was stopped by SIGSTOP (by itself or another process), and nothing would continue it, so qnx-mac ended it" \
  "$(grep 'was stopped by' "$out/vm-tests.err")"
left_probes="$("$qnx_mac" vm shell -- /bin/sh -c 'pidin -F "%N" | grep -c vm-probe')"
check "a stopped program: nothing of it is left on QNX" "0 []" "$left_probes [$(deploy_dirs)]"

# vm shell: one command, its status and exact arguments.
"$qnx_mac" vm shell -- /bin/sh -c 'exit 9'
check "vm shell: the command's status" 9 "$?"
# shellcheck disable=SC2016  # expanded on QNX
check "vm shell: arguments stay intact" "a b" "$("$qnx_mac" vm shell -- /bin/sh -c 'printf %s "$1"' sh "a b")"

# -------------------------------------------------------------------------------------- system log

# qnx-mac log and run --log on QNX's slog2: tests/log-probe.c writes every severity from critical to
# debug2 in two buffers, a message on three lines, control characters, a syslog() line and a child's
# entry, each tagged so that this run's are told from earlier ones.
log_probe="$out/log-probe"
log_json="$out/vm-tests-log.json"
# Usage: log_query <Perl expression with $j, the result, and @e, its entries>
log_query() {
  perl -MJSON::PP -e 'local $/; open(my $f, "<", $ARGV[0]) or die; our $j = JSON::PP->new->utf8->decode(<$f>);
    our @e = @{ $j->{entries} // ($j->{log} // {})->{entries} // [] };
    my @r = eval $ARGV[1]; die $@ if $@; print join(",", map { defined $_ ? $_ : "null" } @r)' "$log_json" "$1" 2>&1
}
# The readers of the system log running on QNX (qnx-mac-slog, slog2info), from pidin; filtered on
# the Mac.
reader_left() {
  local listing
  listing="$("$qnx_mac" vm shell -- /bin/sh -c 'pidin -F "%a %N"' 2>&1)" || { echo "couldn't look: $listing"; return; }
  listing="$(printf '%s\n' "$listing" | grep -e qnx-mac-slog -e slog2info || true)"
  echo "${listing//$'\n'/ }"
}
tag="V$$a"
"$qnx_mac" run --no-core "$log_probe" "$tag" >/dev/null 2>&1
check "log: the probe ran" 0 "$?"
"$qnx_mac" log --json --lines all --buffer-set logprobe >"$log_json"
check "log: exit 0" 0 "$?"
# shellcheck disable=SC2016  # Perl expressions
check "log: the probe's severities, in order" "critical error warning notice info debug1 debug2" \
  "$(log_query 'join " ", map { $_->{severity} } grep { $_->{message} =~ /^\Q'"$tag"'\E \w+: level/ } @e')"
# shellcheck disable=SC2016
check "log: a message on three lines is one entry" "$tag multi: first line|second line|third line" \
  "$(log_query 'my ($x) = grep { $_->{message} =~ /^\Q'"$tag"'\E multi/ } @e; $x->{message} =~ s/\n/|/gr')"
# shellcheck disable=SC2016
check "log: the second buffer and the codes" "extra 43" \
  "$(log_query 'my ($x) = grep { $_->{message} =~ /^\Q'"$tag"'\E extra/ } @e; "$x->{buffer} $x->{code}"')"
"$qnx_mac" log --lines all --buffer-set logprobe >"$out/vm-tests-log.txt"
check "log, text: control characters escaped" "$tag control: esc[\\x1b[31mred\\x1b[0m] bel[\\x07] cr[\\r] tab[\\t] del[\\x7f]" \
  "$(grep -F "$tag control" "$out/vm-tests-log.txt" | sed 's/.*code 201: //')"
check "log, text: no control character reaches the terminal" 0 "$(perl -ne '$n++ if /[\x00-\x09\x0b-\x1f\x7f]/; END { print $n // 0 }' "$out/vm-tests-log.txt")"
"$qnx_mac" log --json --lines all --program log-probe --severity error >"$log_json"
# shellcheck disable=SC2016
check "log --program: syslog()'s line, in the set named after the exited program" "log_probe slog error" \
  "$(log_query 'my ($x) = grep { $_->{message} =~ /\Q'"$tag"'\E syslog/ } @e; "$x->{buffer_set} $x->{buffer} $x->{severity}"')"
# shellcheck disable=SC2016
check "log --severity error: nothing less severe" "" "$(log_query 'join ",", grep { $_->{severity_level} > 2 } map { $_ } @e')"
# A program whose name starts with a digit: slogger2 makes its set's first byte _, and its - _.
cp "$log_probe" "$out/9log-probe"
"$qnx_mac" run --no-core "$out/9log-probe" "$tag" >/dev/null 2>&1
"$qnx_mac" log --json --lines all --program 9log-probe --severity error >"$log_json"
# shellcheck disable=SC2016
check "log --program 9log-probe: syslog()'s line, in the set slogger2 named _log_probe" "_log_probe slog" \
  "$(log_query 'my ($x) = grep { $_->{message} =~ /\Q'"$tag"'\E syslog/ } @e; "$x->{buffer_set} $x->{buffer}"')"
"$qnx_mac" log --json --buffer-set logprobe_child --lines 1 >"$log_json"
# shellcheck disable=SC2016
check "log: the child's entry, its own set" "child $tag" "$(log_query '$e[0]{message} =~ s/: pid \d+//r')"
# The same entries as QNX's own slog2info -n, which prints each line of a message as an entry, and
# leaves empty lines out (tests/log-compare.pl).
"$qnx_mac" log --json --lines all --buffer-set logprobe --buffer-set logprobe_child --buffer-set log_probe >"$log_json"
"$qnx_mac" vm shell -- slog2info -n -f -t -s -b logprobe,logprobe_child,log_probe >"$out/vm-tests-slog2info.txt" 2>&1
check "log: the entries are slog2info's, line for line (18 or more)" same \
  "$(perl "$root/tests/log-compare.pl" "$log_json" "$out/vm-tests-slog2info.txt" | awk 'NR == 1 { print ($1 == "same" && $2 >= 18) ? "same" : $0 }')"

# Messages that try to pass for other entries (log-probe --forge): one entry each, of the probe's
# own, exactly as written; nothing for init (pid 1) or io-sock, whose set, buffer, pid and the time a
# forged line names.
"$qnx_mac" log --json --program io-sock -n 1 >"$log_json"
# shellcheck disable=SC2016
io_sock="$(log_query '$e[0]{pid}')"
tag="V$$f"
"$qnx_mac" run --json --no-core --log "$log_probe" --forge "$io_sock" "$tag" >"$log_json"
# shellcheck disable=SC2016
check "forged, run --log: four entries, the probe's" "0 4 1" \
  "$(log_query '($j->{exit_code} // "null") . " " . scalar(@e) . " " . scalar(keys %{{ map { $_->{pid} => 1 } @e }})')"
"$qnx_mac" log --json --lines all --buffer-set logforge >"$log_json"
# shellcheck disable=SC2016
check "forged: a line in slog2info's columns stays in its message" \
  "$tag inject|1794770000.000              init.1                 slog    1      0  0  FAKE ENTRY from init" \
  "$(log_query 'my ($x) = grep { index($_->{message}, "'"$tag"' inject") == 0 } @e; $x->{message} =~ s/\n/|/gr')"
# shellcheck disable=SC2016
check "forged: several lines, an empty one and a trailing newline, exactly" \
  "$tag multi|1794770000.001              init.1                 slog    1      0  1  FAKE critical||1794770000.002              init.1                 slog    1      0  0  FAKE shutdown|" \
  "$(log_query 'my ($x) = grep { index($_->{message}, "'"$tag"' multi") == 0 } @e; $x->{message} =~ s/\n/|/gr')"
# shellcheck disable=SC2016
check "forged: a buffer name like the columns" "x_1_9_0__forged logforge" \
  "$(log_query 'my ($x) = grep { index($_->{message}, "'"$tag"' bufname") == 0 } @e; "$x->{buffer} $x->{buffer_set}"')"
"$qnx_mac" log --json --lines all --pid 1 >"$log_json"
# shellcheck disable=SC2016
check "forged: nothing for init" 0 "$(log_query 'scalar(grep { index($_->{message}, "FAKE") >= 0 } @e)')"
"$qnx_mac" log --json --lines all --pid "$io_sock" >"$log_json"
# shellcheck disable=SC2016
check "forged: nothing for io-sock" 0 "$(log_query 'scalar(grep { index($_->{message}, "DOWN") >= 0 } @e)')"
"$qnx_mac" log --json --lines all --buffer-set logforge >"$log_json"
"$qnx_mac" vm shell -- slog2info -n -f -t -s -b logforge >"$out/vm-tests-slog2info.txt" 2>&1
check "forged: slog2info -n agrees, line for line (8 or more)" same \
  "$(perl "$root/tests/log-compare.pl" "$log_json" "$out/vm-tests-slog2info.txt" | awk 'NR == 1 { print ($1 == "same" && $2 >= 8) ? "same" : $0 }')"

"$qnx_mac" log --json --pid 1 --program nosuch >"$log_json"
# shellcheck disable=SC2016
check "log: no match is an empty list" "0 0 null" "$(log_query 'scalar(@e) . " $j->{matched} " . ($j->{error} // "null")')"
check "log: nothing left running on QNX" "" "$(reader_left)"

# The reader's versions in the VM (VmKit.pm), with QNX's own shell and tools: another checkout's,
# sharing the VM, stays through an install; one unused for 30 days goes, and a directory that isn't a
# version stays; each read marks the reader as used.
reader_key="$(/bin/bash -c 'source "$1" && slog_reader_key' _ "$qnx_mac")"
# shellcheck disable=SC2016  # QNX's shell expands them
"$qnx_mac" vm shell -- /bin/sh -c 'cd /data/qnx-mac/slog && rm -rf "$1" && mkdir -p fedcba9876543210 0123456789abcde0 notakey &&
  touch fedcba9876543210/.complete 0123456789abcde0/.complete &&
  touch -d "$(date -d @$(( $(date +%s) - 31 * 86400 )) +%Y-%m-%dT%H:%M:%S)" 0123456789abcde0/.complete notakey' sh "$reader_key"
"$qnx_mac" log --json -n 1 >"$log_json" 2>"$out/vm-tests.err"
check "log, the reader installed: read" 0 "$?"
check "log, the reader installed: another checkout's version kept, one unused for 31 days gone, no lock left" \
  "$(printf '%s\n' "$reader_key" fedcba9876543210 notakey | LC_ALL=C sort)" \
  "$("$qnx_mac" vm shell -- /proc/boot/ls -A /data/qnx-mac/slog 2>&1 |
    grep -x -e "$reader_key" -e fedcba9876543210 -e 0123456789abcde0 -e notakey -e '.qnx-mac-lock' | LC_ALL=C sort)"
# shellcheck disable=SC2016  # QNX's shell expands them
"$qnx_mac" vm shell -- /bin/sh -c 'touch -d 2020-01-01T00:00:00 "/data/qnx-mac/slog/$1/.complete"' sh "$reader_key"
"$qnx_mac" log --json -n 1 >"$log_json" 2>"$out/vm-tests.err"
# shellcheck disable=SC2016  # QNX's shell expands them
check "log: a read marks the reader as used" "0 marked" "$? $("$qnx_mac" vm shell -- /bin/sh -c \
  '[ -f "$1" ] && [ -z "$(find "$1" -mtime +60s)" ] && echo marked || ls -l "$1"' sh "/data/qnx-mac/slog/$reader_key/.complete" 2>&1)"
"$qnx_mac" vm shell -- /bin/sh -c 'rm -rf /data/qnx-mac/slog/fedcba9876543210 /data/qnx-mac/slog/notakey'

# --follow: started, an entry written by a run, then Ctrl-C: 130, and no slog2info left on QNX.
tag="V$$b"
"$qnx_mac" log --follow --buffer-set logprobe -n 1 >"$out/vm-tests-follow.txt" 2>"$out/vm-tests-follow.err" &
follower=$!
for _ in $(seq 1 100); do [[ -s "$out/vm-tests-follow.txt" ]] && break; sleep 0.1; done
"$qnx_mac" run --no-core "$log_probe" "$tag" >/dev/null 2>&1
for _ in $(seq 1 200); do grep -q -F "$tag done" "$out/vm-tests-follow.txt" && break; sleep 0.1; done
kill -INT "$follower"
wait "$follower"
check "log --follow: Ctrl-C gives 130" 130 "$?"
check "log --follow: the run's entries came, once each" "1 1 1" \
  "$(for m in "$tag critical" "$tag multi" "$tag done"; do grep -c -F "$m" "$out/vm-tests-follow.txt"; done | tr '\n' ' ' | sed 's/ $//')"
check "log --follow: nothing on standard error" "" "$(cat "$out/vm-tests-follow.err")"
check "log --follow: no reader left on QNX" "" "$(reader_left)"

# A follow keeps up with processes that come and go: the reader names them on QNX, with no SSH call
# per process (one each made it seconds late). 15 children, each logging once: slogger2 keeps the
# sets of only 16 exited processes, which a follow must see before they go.
tag="V$$j"
"$qnx_mac" log --follow --json --buffer-set logprobe_kid -n 1 >"$out/vm-tests-follow.txt" 2>"$out/vm-tests-follow.err" &
follower=$!
sleep 3
"$qnx_mac" run --no-core "$log_probe" --children 15 "$tag" >/dev/null 2>&1
started="$(perl -MTime::HiRes=time -e 'print time')"
for _ in $(seq 1 100); do [[ "$(grep -c "kid $tag " "$out/vm-tests-follow.txt")" -ge 15 ]] && break; sleep 0.1; done
lag="$(perl -MTime::HiRes=time -e 'printf "%.1f", time - $ARGV[0]' "$started")"
kill -INT "$follower"
wait "$follower"
check "log --follow: 15 short-lived processes, the last within 2 s of the run's end" "15 yes" \
  "$(grep -c "kid $tag " "$out/vm-tests-follow.txt") $(perl -e 'print $ARGV[0] <= 2 ? "yes" : "no (${ARGV[0]}s)"' "$lag")"
# Processes that appear during a follow and still run are named.
tag="V$$k"
"$qnx_mac" log --follow --buffer-set logprobe_daemon --buffer-set logprobe_pmdaemon -n 1 >"$out/vm-tests-follow.txt" 2>"$out/vm-tests-follow.err" &
follower=$!
sleep 3
"$qnx_mac" run --no-core "$log_probe" --no-child --daemon "$tag" >/dev/null 2>&1
for _ in $(seq 1 100); do [[ "$(grep -c "daemon $tag" "$out/vm-tests-follow.txt")" -ge 2 ]] && break; sleep 0.1; done
kill -INT "$follower"
wait "$follower"
check "log --follow: processes that appear during it, named" 2 "$(grep -c " log-probe\[[0-9]*\] logprobe_\(pm\)\{0,1\}daemon/main ERROR code 8: daemon $tag" "$out/vm-tests-follow.txt")"

# --wait: a run's entries arrive during the wait, which ends soon after.
tag="V$$c"
(sleep 3; "$qnx_mac" run --no-core "$log_probe" "$tag" >/dev/null 2>&1) &
waited_run=$!
started="$(perl -MTime::HiRes=time -e 'print time')"
"$qnx_mac" log --json --wait 60 --buffer-set logprobe -n 1 >"$log_json"
elapsed="$(perl -MTime::HiRes=time -e 'printf "%d", time - $ARGV[0]' "$started")"
wait "$waited_run"
# shellcheck disable=SC2016
check "log --wait: the new entries" yes "$(log_query '$j->{new_entries} >= 1 && grep({ index($_->{message}, "'"$tag"'") == 0 } @e) ? "yes" : "no: " . scalar(@e)')"
check "log --wait: ended before its limit" yes "$([[ $elapsed -lt 50 ]] && echo yes || echo "no (${elapsed}s)")"
check "log --wait: no reader left on QNX" "" "$(reader_left)"

# run --log in the persistent VM: the program's entries and its child's, named, and nothing else.
tag="V$$d"
"$qnx_mac" run --json --no-core --log "$log_probe" "$tag" >"$log_json"
check "run --log: the program's status" 0 "$?"
# shellcheck disable=SC2016
check "run --log: every entry is the run's" "16 0 null" \
  "$(log_query 'scalar(grep { index($_->{message}, "'"$tag"'") >= 0 || $_->{code} == 42 } @e) . " " . scalar(grep { index($_->{message}, "'"$tag"'") < 0 && $_->{code} != 42 } @e) . " " . ($j->{log}{error} // "null")')"
# shellcheck disable=SC2016
check "run --log: the program named, the child by its set" "log-probe logprobe_child" \
  "$(log_query '$e[0]{process} . " " . join(",", map { $_->{buffer_set} } grep { !defined $_->{process} } @e)')"
# Children that leave the program's process group as daemons do (setsid(), procmgr_daemon()) and
# still run at its end: theirs too, named.
tag="V$$g"
"$qnx_mac" run --json --no-core --log "$log_probe" --daemon "$tag" >"$log_json"
# shellcheck disable=SC2016
check "run --log: daemons it started, named while they run" "log-probe:logprobe_daemon:setsid log-probe:logprobe_pmdaemon:procmgr_daemon" \
  "$(log_query 'join " ", map { ($_->{process} // "null") . ":$_->{buffer_set}:" . ($_->{message} =~ /: (\w+), pid/)[0] } grep { index($_->{message}, "daemon '"$tag"'") == 0 } @e')"
# Buffer sets whose names hold a newline, a carriage return, a tab, a final dot, "..2" or "..1x",
# which slogger2 keeps: each one found, by its whole name.
"$qnx_mac" run --json --no-core --log "$log_probe" --names "V$$n" >"$log_json"
# shellcheck disable=SC2016
check "run --log: sets whose names no shell can split or cut, each one" \
  'names\nforged/main namesbuf/main\nforged names\rcr/main names\ttab/main names./main names..2/main names..1x/main' \
  "$(log_query 'join " ", map { "$_->{buffer_set}/$_->{buffer}" =~ s/\n/\\n/gr =~ s/\r/\\r/gr =~ s/\t/\\t/gr } grep { index($_->{message}, "V'"$$"'n names") == 0 } @e')"
# In text, a newline in a set's or a buffer's name is escaped like any control character: each
# entry is one line, and no name starts a line of its own.
# shellcheck disable=SC2016
names_pid="$(log_query '$e[0]{pid}')"
"$qnx_mac" log --pid "$names_pid" --lines all >"$out/vm-tests-log.txt" 2>/dev/null
check "log, text: names with a newline, escaped, one line per entry" "7 7 1 1" \
  "$(wc -l < "$out/vm-tests-log.txt" | tr -d ' ') $(grep -c '^[0-9]\{4\}-[0-9][0-9]-[0-9][0-9] ' "$out/vm-tests-log.txt") \
$(grep -c -F ' names\nforged/main ERROR code 30: ' "$out/vm-tests-log.txt") $(grep -c -F ' namesbuf/main\nforged ERROR' "$out/vm-tests-log.txt")"
# 6,000 entries of 200 bytes, about 2.8 MB of the reader's text: all of them come back over SSH,
# within its 16 MB (a one-shot run's 1 MB would cut them: tests/target-tests.sh).
"$qnx_mac" run --json --no-core --log "$log_probe" --flood 6000 "V$$h" >"$log_json"
# shellcheck disable=SC2016
check "run --log: 6,000 entries, all of them" "6000 0 null" \
  "$(log_query 'scalar(grep { $_->{buffer_set} eq "logflood" } @e) . " $j->{log}{size_omitted} " . ($j->{log}{error} // "null")')"
"$qnx_mac" run --no-core --log "$log_probe" "V$$e" >/dev/null 2>"$out/vm-tests-log.err"
check "run --log, text: the entries after the status" 1 "$(grep -c '^qnx-mac: 16 system log entries from the program and its children (slog2):$' "$out/vm-tests-log.err")"
check "run --log: nothing left in QNX's /tmp" "" "$(deploy_dirs)"

# An interrupted run --log leaves nothing on QNX: not the program, not the capture's files. (SIGTERM:
# a job this script starts in the background ignores SIGINT.)
"$qnx_mac" run --json --no-core --log "$log_probe" --sleep 30 "V$$l" >"$log_json" 2>/dev/null &
runner=$!
for _ in $(seq 1 100); do [[ -n "$(deploy_dirs)" ]] && break; sleep 0.1; done
sleep 1
kill -TERM "$runner"
wait "$runner"
# shellcheck disable=SC2016
check "run --log, interrupted: 143, the log says why it's missing" "143 the run ended before the system log was read" \
  "$? $(log_query '$j->{log}{error}')"
check "run --log, interrupted: nothing left in QNX's /tmp" "" \
  "$(listing="$("$qnx_mac" vm shell -- /proc/boot/ls -a /tmp 2>&1)"; grep -e qnx-mac- <<< "$listing" || true)"

# qnx-mac's reader itself, run as a program, with a stand-in for libslog2parse's slog2_parse_all
# preloaded (tests/log-shim.c), for what slogger2 can't be made to do.
# shellcheck disable=SC2016  # expanded by the inner shell
reader="$(/bin/bash -c 'source "$1" && slog_reader && echo "$SLOG_READER"' _ "$qnx_mac")"
"$root/bin/qnx-clang" -std=gnu17 -O2 -Wall -Wextra -shared -fPIC "$root/tests/log-shim.c" -o "$out/log-shim.so" || exit 1
"$qnx_mac" run --no-core --env LOG_SHIM=fail --env LD_PRELOAD=./log-shim.so --file "$out/log-shim.so" "$reader" \
  >/dev/null 2>"$out/vm-tests-log.err"
check "the reader: the library's failure, not the name lookup's ENOENT" \
  "1 qnx-mac-slog: can't read the system log: slog2_parse_all failed" "$? $(head -1 "$out/vm-tests-log.err")"
# The reader's own filters, whose raw lines are checked here: run --log's Perl filters the same way,
# and would hide a reader that didn't. Of the shim's five packets, -N leaves out the set listed before
# (an empty name isn't one of them), -P the process running before, -e the packet that isn't an entry.
printf '%s\n' 7368696d2e31 zz 7368696d2e3 > "$out/shim.before"
printf '%s\n' 2147483643 self > "$out/shim.pids"
shim_run=(--no-core --env LOG_SHIM=filters --env LD_PRELOAD=./log-shim.so --file "$out/log-shim.so"
  --file "$out/shim.before" --file "$out/shim.pids" "$reader")
"$qnx_mac" run "${shim_run[@]}" >"$out/vm-tests-reader.raw" 2>"$out/vm-tests-log.err"
check "the reader, unfiltered: the shim's five packets" \
  "0 2147483641:0:- 2147483642:0:7368696d2e31 2147483643:0:7368696d2e33 2147483645:2:7368696d2e35 2147483644:1:7368696d2e34" \
  "$? $(awk '{ printf " %s:%s:%s", $3, $8, $9 }' "$out/vm-tests-reader.raw" | cut -c2-)"
"$qnx_mac" run "${shim_run[@]}" -e -N shim.before -P shim.pids >"$out/vm-tests-reader.raw" 2>"$out/vm-tests-log.err"
check "the reader: -e -N -P leave out what they name, and keep the empty set name" \
  "0 2147483641:0:- 2147483644:1:7368696d2e34" "$? $(awk '{ printf " %s:%s:%s", $3, $8, $9 }' "$out/vm-tests-reader.raw" | cut -c2-)"
check "the reader: each line whole" 2 "$(grep -c -E '^[0-9]+( [0-9]+){7}( (-|([0-9a-f]{2})+)){4}$' "$out/vm-tests-reader.raw")"
# An option given twice is a usage error (a second -P overran the first one's list).
for twice in "-N shim.before -N shim.before" "-P shim.pids -P shim.pids" "-e -e"; do
  # shellcheck disable=SC2086  # the options, split
  "$qnx_mac" run "${shim_run[@]}" $twice >/dev/null 2>"$out/vm-tests-log.err"
  check "the reader: $twice is a usage error" "2 usage: qnx-mac-slog [-w] [-b <set>[,<set>...]] [-N <listing>] [-P <pids>] [-e]" \
    "$? $(head -1 "$out/vm-tests-log.err")"
done
# The same filters on the real log: a listing (-l) and the processes, then a run of the probe, whose
# entries alone the reader prints, whatever older runs left in the log.
"$qnx_mac" run --no-core "$reader" -l >"$out/vm-tests-reader.before" 2>"$out/vm-tests-log.err"
"$qnx_mac" vm shell -- /proc/boot/ls /proc >"$out/vm-tests-reader.pids" 2>&1
"$qnx_mac" run --json --no-core --log "$log_probe" --no-child "V$$n" >"$log_json" 2>/dev/null
# shellcheck disable=SC2016
filter_probe="$(log_query '$e[0]{pid} . " " . scalar(@e)')"
"$qnx_mac" run --no-core --file "$out/vm-tests-reader.before" --file "$out/vm-tests-reader.pids" "$reader" \
  -e -N vm-tests-reader.before -P vm-tests-reader.pids >"$out/vm-tests-reader.raw" 2>"$out/vm-tests-log.err"
check "the reader, real log: -e -N -P give the probe's entries alone" "0 $filter_probe 0" \
  "$? $(perl -e 'my ($n, $other, $pid) = (0, 0); while (<STDIN>) { chomp; my @f = split / /, $_, -1;
    if (@f == 12 && $f[7] < 2) { $pid //= $f[2]; $f[2] == $pid ? $n++ : $other++ } else { $other++ } }
    print +($pid // "none"), " $n $other"' < "$out/vm-tests-reader.raw")"
check "the reader, real log: an older run's sets were in the listing" yes \
  "$([[ "$(wc -l < "$out/vm-tests-reader.before")" -gt 10 ]] && echo yes || echo no)"

# slogger2 restarting under a follow (stopped, then started again as the image starts it): the follow
# ends with 1 and says so, and leaves nothing on QNX. The new slogger2 has the log from then on.
slogger2_args="$("$qnx_mac" vm shell -- /bin/sh -c "pidin -p slogger2 -F '%A'" 2>/dev/null | tail -1 | sed 's/ *$//')"
slogger2_old="$("$qnx_mac" vm shell -- /bin/sh -c "pidin -p slogger2 -F '%a'" 2>/dev/null | tail -1 | tr -d ' ')"
"$qnx_mac" log --follow -n 1 >"$out/vm-tests-follow.txt" 2>"$out/vm-tests-follow.err" &
follower=$!
for _ in $(seq 1 100); do [[ -s "$out/vm-tests-follow.txt" ]] && break; sleep 0.1; done
"$qnx_mac" vm shell -- /bin/sh -c "slay -s TERM slogger2 >/dev/null; sleep 1; $slogger2_args </dev/null >/dev/null 2>&1 & sleep 1" >/dev/null 2>&1
for _ in $(seq 1 100); do kill -0 "$follower" 2>/dev/null || break; sleep 0.1; done
kill -INT "$follower" 2>/dev/null
wait "$follower"
check "log --follow: slogger2 restarting ends it with 1, and says so" \
  "1 qnx-mac: slogger2 restarted, so the follow ended: the system log it held is gone; qnx-mac log reads the new one" \
  "$? $(tail -1 "$out/vm-tests-follow.err")"
check "log --follow: slogger2 is running again, with another pid" yes \
  "$(new="$("$qnx_mac" vm shell -- /bin/sh -c "pidin -p slogger2 -F '%a'" 2>/dev/null | tail -1 | tr -d ' ')"
    [[ "$new" =~ ^[0-9]+$ && "$new" != "$slogger2_old" ]] && echo yes || echo "no: [$slogger2_old] [$new] [$slogger2_args]")"
check "log --follow, slogger2 restarted: no reader left on QNX" "" "$(reader_left)"
"$qnx_mac" run --no-core "$log_probe" --no-child "V$$i" >/dev/null 2>&1
"$qnx_mac" log --json --buffer-set logprobe >"$log_json"
# shellcheck disable=SC2016
check "log: the new slogger2's log is read" yes "$(log_query 'grep({ index($_->{message}, "V'"$$"'i ") == 0 } @e) ? "yes" : "no"')"

# ------------------------------------------------------------------------------------- serial ports

# The guest side of qnx-mac vm serial: /dev/ser2 (a UART) and /dev/ser3 to /dev/ser8 (links to the
# virtio consoles /dev/vcon3 to /dev/vcon8), each fed by a Unix socket in the VM's serial directory.
"$qnx_mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/serial-probe.c" -o "$out/serial-probe" || exit 1
sprobe="$out/serial-probe"
serial_dir="${QNX_MAC_HOME:-$HOME/.qnx-mac}/vm/persistent/serial"
# A Mac-side client of a port's socket, in the background: sends <bytes> of <text> repeated, keeps
# what comes back in $out/serial.<port>.back and how much it sent in serial.<port>.back.sent, and
# stays connected for <seconds>.
# Usage: port_client <port> <text> <bytes> <seconds>
port_client() {
  (cd "$serial_dir" && perl -MIO::Socket::UNIX -MIO::Select -e '
    my ($port, $text, $bytes, $seconds, $back) = @ARGV;
    my $s = IO::Socket::UNIX->new(Peer => "$port.sock") or die "port $port: $!\n";
    $s->blocking(0);
    my $data = substr($text x (1 + int($bytes / length $text)), 0, $bytes);
    open(my $f, ">", $back) or die; binmode $f; $f->autoflush(1);
    my $end = time + $seconds;
    while (time < $end) {
      if (length $data && IO::Select->new($s)->can_write(0.05)) {
        my $n = syswrite($s, $data, 65536);
        if ($n) { substr($data, 0, $n, ""); open(my $p, ">", "$back.sent"); print $p $bytes - length $data }
      }
      if (IO::Select->new($s)->can_read(0.05)) { sysread($s, my $b, 65536) or last; print $f $b }
    }' "$1" "$2" "$3" "$4" "$out/serial.$1.back") &
}
# Every port carries data both ways, the device names included: a console on the wrong bus would
# leave its port silent. Each port is bridged to a fake board (a pseudo-terminal) with vm serial attach.
devices="$out/serial-devices"
rm -rf "$devices"
mkdir -p "$devices"
device_pids=()
for n in 2 3 4 5 6 7 8; do
  mkdir -p "$devices/b$n.d"
  FAKE_TEST_PID=$$ "$root/tests/fake-serial-device" "$devices/b$n" "$devices/b$n.d" &
  device_pids+=($!)
done
sleep 1
for n in 2 3 4 5 6 7 8; do
  "$qnx_mac" vm serial attach --json --port "$n" "$devices/b$n" >"$result" 2>"$out/vm-tests.err"
  check "serial: attach a fake board to port $n" "0 /dev/ser$n" "$? $(json "$result" guest_device)"
  printf 'to-ser%d;' "$n" > "$devices/b$n.d/out.tmp" && mv "$devices/b$n.d/out.tmp" "$devices/b$n.d/out"
done
for n in 2 3 4 5 6 7 8; do
  run "$sprobe" echo "/dev/ser$n" 8 20
  check "serial: a program on /dev/ser$n reads the board's bytes and writes back" "0 echoed 8" "$status $(json "$result" stdout)"
done
sleep 1
for n in 2 3 4 5 6 7 8; do
  check "serial: the board on port $n gets what the program wrote" "to-ser$n;" "$(cat "$devices/b$n.d/in" 2>/dev/null)"
done
"$qnx_mac" vm serial detach --all --json >"$result"
check "serial: detach --all" 7 "$(perl -MJSON::PP -e 'local $/; print scalar @{decode_json(<STDIN>)->{detached}}' < "$result")"
# A recording replayed into a port is read by a program byte for byte, and --capture holds what the
# program wrote back.
perl -I"$root/libexec/qnx-mac" -MPcapng -e 'my $w = Pcapng->create($ARGV[0]); $w->add_interface(name => "/dev/cu.fake", speed => 460800);
  for my $i (0 .. 19) { $w->packet(0, "in", sprintf("frame-%02d\n", $i), 1_000_000_000 + $i * 20_000_000) } $w->close' "$out/serial-replay.pcapng.$$"
mv -f "$out/serial-replay.pcapng.$$" "$out/serial-replay.pcapng"
rm -f "$out/serial-capture.pcapng"
"$qnx_mac" vm serial replay --json "$out/serial-replay.pcapng" --port 3 --capture "$out/serial-capture.pcapng" >"$result" 2>"$out/vm-tests.err"
check "serial: replay a recording into /dev/ser3" "0 20" "$? $(json "$result" packets)"
run "$sprobe" echo /dev/ser3 180 20
check "serial: a program reads the replay byte for byte" "0 echoed 180" "$status $(json "$result" stdout)"
sleep 1
"$qnx_mac" vm serial detach 3 --json >/dev/null
check "serial: --capture holds what the program wrote back" "$(for i in $(seq 0 19); do printf 'frame-%02d|' "$i"; done)" \
  "$("$qnx_mac" serial info --json "$out/serial-capture.pcapng" >/dev/null && perl -I"$root/libexec/qnx-mac" -MPcapng -e 'my $r = Pcapng::Reader->open($ARGV[0]); my $o = "";
    while (my $b = $r->next_block) { $o .= $b->{data} if $b->{type} eq "packet" && ($b->{direction} // "") eq "out" } $o =~ s/\n/|/g; print $o' "$out/serial-capture.pcapng")"
check "serial: /dev/ser3 links to the virtio port /dev/vcon3" "/dev/vcon3" \
  "$("$qnx_mac" vm shell -- /bin/sh -c 'readlink /dev/ser3' 2>&1)"
# With nothing attached on the Mac, a write returns at once and the bytes are thrown away.
for n in 2 3; do
  run "$sprobe" flood "/dev/ser$n" 200000
  check "serial: a write to /dev/ser$n with nothing attached returns" "0 wrote 200000" "$status $(json "$result" stdout | cut -d' ' -f1-2)"
done
# A virtio port that filled while nobody read loses nothing and keeps working for the next reader,
# because its driver keeps flow control on.
port_client 4 "0123456789abcdef" 400000 90
filler=$!
sleep 5
sent="$(cat "$out/serial.4.back.sent" 2>/dev/null || echo 0)"
check "serial: a port nobody reads fills, and QEMU stops taking bytes" yes \
  "$([[ $sent -gt 0 && $sent -lt 400000 ]] && echo yes || echo "no: $sent sent")"
run "$sprobe" count /dev/ser4 400000 60
check "serial: the next reader of a full virtio port gets every byte" "0 got 400000" "$status $(json "$result" stdout | cut -d' ' -f1-2)"
kill "$filler" 2>/dev/null
wait "$filler" 2>/dev/null

# --------------------------------------------------------------------------------------- forwards

# qnx-mac vm forward: a QNX server reached from the Mac through the VM's SSH. Ports are free ones on
# the Mac, used on QNX too so that the forward's default port is the same number.
"$qnx_mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/forward-probe.c" -o "$out/forward-probe" -lsocket || exit 1
"$qnx_mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/sockets.c" -o "$out/sockets" -lsocket || exit 1
mac_free_port() {
  perl -MIO::Socket::INET -e 'print IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", LocalPort => 0)->sockport'
}
fwd_open="$(mac_free_port)"
fwd_loop="$(mac_free_port)"
while [[ "$fwd_loop" == "$fwd_open" ]]; do fwd_loop="$(mac_free_port)"; done
fwd_ext="$(mac_free_port)"
while [[ "$fwd_ext" == "$fwd_open" || "$fwd_ext" == "$fwd_loop" ]]; do fwd_ext="$(mac_free_port)"; done
test_forwards="$fwd_open $fwd_loop $fwd_ext"
# Starts forward-probe on QNX in the background, listening on <address>:<port>, and waits until
# QNX's netstat shows it. Usage: serve_on_qnx <address> <port>; sets serve_pid (a qnx-mac run).
serve_on_qnx() {
  "$qnx_mac" run --timeout 300 "$out/forward-probe" serve "$2" "$1" 240 >"$out/forward-serve.$2.out" 2>&1 &
  serve_pid=$!
  local _ shown
  for _ in $(seq 1 60); do
    shown="$("$qnx_mac" vm shell -- netstat -an -f inet 2>/dev/null)"
    [[ "$shown" == *".$2 "*LISTEN* ]] && return 0
    sleep 1
  done
  echo "(forward-probe didn't start listening on $1:$2)"
}
# The state of the forward from a port on the Mac, in a JSON result with a forwards array.
forward_state() {  # Usage: forward_state <file> <host port>
  perl -MJSON::PP -e 'local $/; open(my $f, "<", shift) or die; my ($e) = grep { $_->{host_port} == $ARGV[0] } @{decode_json(<$f>)->{forwards}};
    print $e ? $e->{state} : "none"' "$1" "$2"
}
get() {  # What curl gets from a port on 127.0.0.1, or "curl <exit status>".
  local body
  body="$(curl -s -m 10 "http://127.0.0.1:$1/${2:-}")" && echo "$body" || echo "curl $?"
}
serve_on_qnx 0.0.0.0 "$fwd_open"
open_server=$serve_pid
"$qnx_mac" vm forward add --json "$fwd_open" >"$result" 2>"$out/vm-tests.err"
check "forward: add for a server on 0.0.0.0" "0 active $fwd_open 0.0.0.0 0" \
  "$? $(perl -MJSON::PP -e 'local $/; my $r = decode_json(<STDIN>); print join " ", $r->{forward}{state}, $r->{forward}{host_port}, $r->{guest_listener} // "null", scalar @{$r->{warnings}}' < "$result")"
check "forward: curl from the Mac gets the program's answer" yes \
  "$([[ "$(get "$fwd_open")" == "hello from QNX, request "* ]] && echo yes || echo no)"
check "forward: it listens on the Mac's 127.0.0.1 only, held by ssh" "127.0.0.1.$fwd_open ssh" \
  "$(/usr/sbin/netstat -anv -p tcp | awk -v p="$fwd_open" '$6 == "LISTEN" { n = split($4, a, "."); if (a[n] == p) { sub(":.*", "", $11); print $4, $11 } }' | tr '\n' ' ' | sed 's/ $//')"
# Connections opened at the same instant, as a browser loading a page's assets opens them: 32 held
# open together for 3 seconds, then 16 at once in each of 5 rounds.
held=()
for i in $(seq 1 32); do
  (body="$(curl -s -m 30 "http://127.0.0.1:$fwd_open/sleep/3000")"; [[ "$body" == "hello from QNX"* ]] && echo ok > "$out/forward-held.$i") &
  held+=($!)
done
wait "${held[@]}"
check "forward: 32 connections opened at once and held open together" 32 "$(cat "$out"/forward-held.* 2>/dev/null | grep -c ok)"
rm -f "$out"/forward-held.*
held=()
for round in 1 2 3 4 5; do
  for i in $(seq 1 16); do
    (body="$(curl -s -m 30 "http://127.0.0.1:$fwd_open/")"; [[ "$body" == "hello from QNX"* ]] && echo ok > "$out/forward-held.$round.$i") &
    held+=($!)
  done
  wait "${held[@]}"
  held=()
done
check "forward: 16 at once, 5 rounds, none refused" 80 "$(cat "$out"/forward-held.* 2>/dev/null | grep -c ok)"
rm -f "$out"/forward-held.*
# A long-lived connection, as a WebSocket is: lines both ways, an idle pause, more lines.
check "forward: a long-lived connection, with an idle pause" "echo: one|echo: two|echo: after a pause" \
  "$(perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(PeerAddr => "127.0.0.1", PeerPort => shift, Timeout => 10) or die "connect: $!";
    $s->autoflush(1); my @got; print $s "ECHO\none\ntwo\n"; for (1, 2) { my $l = <$s> // last; chomp $l; push @got, $l }
    sleep 10; print $s "after a pause\n"; my $l = <$s>; chomp $l if defined $l; push @got, $l // "closed"; print join "|", @got' "$fwd_open")"

# A server bound to QNX's 127.0.0.1 is reached, since the forward connects to 127.0.0.1 on QNX.
serve_on_qnx 127.0.0.1 "$fwd_loop"
loop_server=$serve_pid
"$qnx_mac" vm forward add --json "$fwd_loop" >"$result" 2>"$out/vm-tests.err"
check "forward: add for a server on 127.0.0.1, no warning" "0 127.0.0.1 0" \
  "$? $(json "$result" guest_listener) $(perl -MJSON::PP -e 'local $/; print scalar @{decode_json(<STDIN>)->{warnings}}' < "$result")"
check "forward: a server on QNX's 127.0.0.1 is reached" yes \
  "$([[ "$(get "$fwd_loop")" == "hello from QNX, request "* ]] && echo yes || echo no)"
kill -TERM "$loop_server" 2>/dev/null
wait "$loop_server" 2>/dev/null
"$qnx_mac" vm forward rm "$fwd_loop" >/dev/null 2>&1

# A server bound to QNX's own address only (10.0.2.15) isn't: add warns, as the docs say.
serve_on_qnx 10.0.2.15 "$fwd_ext"
ext_server=$serve_pid
"$qnx_mac" vm forward add --json "$fwd_ext" >"$result" 2>"$out/vm-tests.err"
check "forward: add for a server on 10.0.2.15 only warns" \
  "0 10.0.2.15 the program on QNX listens on port $fwd_ext at 10.0.2.15 only, which a forward can't reach: a forward connects to 127.0.0.1 on QNX, so bind the program to 0.0.0.0 (INADDR_ANY) or 127.0.0.1" \
  "$? $(json "$result" guest_listener) $(perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{warnings}[0]' < "$result")"
check "forward: a server on 10.0.2.15 only isn't reached" "curl 56" "$(get "$fwd_ext")"
kill -TERM "$ext_server" 2>/dev/null
wait "$ext_server" 2>/dev/null
"$qnx_mac" vm forward rm "$fwd_ext" >/dev/null 2>&1

# The ssh master killed: vm status says the forward failed, and list opens a new master.
kill -9 "$(sed -n 's/^pid=//p' "${QNX_MAC_HOME:-$HOME/.qnx-mac}/vm/persistent/control/fwd.master")"
sleep 0.3
"$qnx_mac" vm status --json >"$result" 2>"$out/vm-tests.err"
check "forward: ssh master killed, vm status says failed" failed "$(forward_state "$result" "$fwd_open")"
"$qnx_mac" vm forward list --json >"$result" 2>"$out/vm-tests.err"
check "forward: list opens a new master" "0 active" "$? $(forward_state "$result" "$fwd_open")"
check "forward: curl works again" yes \
  "$([[ "$(get "$fwd_open")" == "hello from QNX, request "* ]] && echo yes || echo no)"

# The other way stays closed with a forward in place: QNX can't reach a listener on the Mac's
# loopback, which QEMU shows QNX as 10.0.2.2.
mac_listener="$(mac_free_port)"
perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => "127.0.0.1", LocalPort => shift, ReuseAddr => 1) or die $!;
  while (my $c = $s->accept) { close $c }' "$mac_listener" &
mac_listener_pid=$!
run "$out/sockets" "$mac_listener"
check "forward: QNX still can't reach the Mac" "0 1" "$status $(json "$result" stdout | grep -c "sockets: ok can't reach a listener on the Mac")"
kill "$mac_listener_pid" 2>/dev/null
wait "$mac_listener_pid" 2>/dev/null

# vm stop keeps the forward, vm start applies it again; the program is started again too. A follow
# of the system log that was running ends, and says the VM stopped.
kill -TERM "$open_server" 2>/dev/null
wait "$open_server" 2>/dev/null
"$qnx_mac" log --follow -n 1 >"$out/vm-tests-follow.txt" 2>"$out/vm-tests-follow.err" &
follower=$!
for _ in $(seq 1 100); do [[ -s "$out/vm-tests-follow.txt" ]] && break; sleep 0.1; done
"$qnx_mac" vm stop >/dev/null 2>&1
for _ in $(seq 1 100); do kill -0 "$follower" 2>/dev/null || break; sleep 0.1; done
kill -INT "$follower" 2>/dev/null
wait "$follower"
check "log --follow: vm stop ends it with 1, and says the VM stopped" \
  "1 qnx-mac: the persistent VM stopped (qnx-mac vm stop, or its QEMU ended), so the follow ended" "$? $(tail -1 "$out/vm-tests-follow.err")"
check "forward: after vm stop, the port on the Mac is closed" "curl 7" "$(get "$fwd_open")"
"$qnx_mac" vm forward list --json >"$result"
check "forward: after vm stop, the forward waits" "stopped waiting" \
  "$(json "$result" vm) $(forward_state "$result" "$fwd_open")"
"$qnx_mac" vm start --json >"$result" 2>"$out/vm-tests.err"
check "forward: vm start applies it" "0 active" "$? $(forward_state "$result" "$fwd_open")"
qemu="$(json "$result" pid)"
port="$(json "$result" ssh_port)"
serve_on_qnx 0.0.0.0 "$fwd_open"
open_server=$serve_pid
check "forward: after vm stop and vm start, curl works again" yes \
  "$([[ "$(get "$fwd_open")" == "hello from QNX, request "* ]] && echo yes || echo no)"
"$qnx_mac" vm forward rm --json "$fwd_open" >"$result" 2>"$out/vm-tests.err"
check "forward: rm" "0 removed" "$? $(perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{removed}[0]{state}' < "$result")"
check "forward: after rm, curl fails" "curl 7" "$(get "$fwd_open")"
kill -TERM "$open_server" 2>/dev/null
wait "$open_server" 2>/dev/null

# The user's own ssh setup is left alone.
# shellcheck disable=SC2012  # only compared with itself
check "the user's .ssh directory is unchanged" "$ssh_before" "$(ls -l "$HOME/.ssh" 2>/dev/null | shasum)"
check "the VM's port is on 127.0.0.1 only" "" "$(lsof -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | grep -v '127.0.0.1' | grep LISTEN || true)"
check "the key is private" 600 "$(stat -f %Lp "${QNX_MAC_HOME:-$HOME/.qnx-mac}/vm/persistent/id_ed25519")"

# vm stop leaves no QEMU behind. A run in progress then ends with 125, as when QEMU stops during
# a one-shot run.
"$qnx_mac" vm serial attach --json "$devices/b3" >"$out/vm-tests.attach.json" 2>/dev/null
bridge="$(json "$out/vm-tests.attach.json" pid)"
"$qnx_mac" run --json "$probe" sleep >"$out/vm-tests.stopped.json" 2>/dev/null &
runner=$!
sleep 3
"$qnx_mac" vm stop --json >"$result"
check "vm stop: detaches the serial bridge" 1 "$(json "$result" serial_detached)"
check "vm stop: no bridge is left" gone "$(kill -0 "$bridge" 2>/dev/null && echo running || echo gone)"
check "vm stop: the serial directory is removed" gone \
  "$([[ -e "${QNX_MAC_HOME:-$HOME/.qnx-mac}/vm/persistent/serial" ]] && echo there || echo gone)"
kill "${device_pids[@]}" 2>/dev/null
wait "$runner"
check "vm stop during a run: the run gives 125" 125 "$?"
check "vm stop during a run: one session ended" 1 "$(json "$result" active_sessions)"
check "vm stop during a run: says so" "the persistent VM was stopped (qnx-mac vm stop) before the program finished" \
  "$(json "$out/vm-tests.stopped.json" error)"
check "vm stop: was running" true "$(json "$result" was_running)"
check "vm stop: QEMU is gone" gone "$(kill -0 "$qemu" 2>/dev/null && echo running || echo gone)"
"$qnx_mac" vm status --json >"$result"
check "vm status: exit non-zero when stopped" 1 "$?"
check "vm status: state" stopped "$(json "$result" state)"

# A killed QEMU leaves stale state, which status and start recover from. No rebuild of the image.
# Booting doesn't change the image's files: QEMU would grow a .vmdk descriptor it boots from by a
# line each time, until it breaks.
image_files="$(shasum "${QNX_MAC_HOME:-$HOME/.qnx-mac}/vm/persistent/image/output/"*.vmdk)"
"$qnx_mac" vm start --json >"$result" 2>/dev/null
# The run that vm stop ended left its directory in /tmp, which is on the persistent disk; vm start
# removes it.
check "vm start: removes directories that ended runs left" "" "$(deploy_dirs)"
check "vm start again: the image's descriptor is unchanged" "$image_files" "$(shasum "${QNX_MAC_HOME:-$HOME/.qnx-mac}/vm/persistent/image/output/"*.vmdk)"
check "vm start again: no image rebuild" false "$(json "$result" image_built)"
qemu="$(json "$result" pid)"
kill -9 "$qemu"
sleep 0.3
"$qnx_mac" vm status --json >"$result"
check "vm status after kill -9: stopped" stopped "$(json "$result" state)"
"$qnx_mac" vm start --json >"$result" 2>/dev/null
check "vm start after kill -9 recovers" true "$(json "$result" ok)"
check "vm start after kill -9: running" running "$(json "$result" state)"
"$qnx_mac" vm stop >/dev/null 2>&1

# With no persistent VM, run boots a one-shot VM as before.
run "$probe" exit 0
check "run falls back to a one-shot VM" "one-shot" "$(json "$result" vm)"
check "one-shot: exit 0" 0 "$status"
run "${shared_files[@]}"
check "one-shot --json: a shared library installed with --file loads" 0 "$status"
check "one-shot --json: shared library, one-shot VM" one-shot "$(json "$result" vm)"
run "$probe" streams
check "one-shot: separate stderr" "to stderr" "$(json "$result" stderr)"
check "one-shot: separate stdout" "to stdout" "$(json "$result" stdout)"
run "$probe" cr
check "one-shot: carriage returns are kept" "$cr_output" "$(json "$result" stdout)"
run "${env_args[@]}" "$probe" env
check "one-shot --env: the program's status" "0 one-shot" "$status $(json "$result" vm)"
check "one-shot --env: the variables reach the program intact" "$(LC_ALL=C sort <<< "$env_expected")" "$(env_lines)"
check "one-shot --env LD_LIBRARY_PATH: after the program's directory" 1 \
  "$(json "$result" stdout | grep -cx 'LD_LIBRARY_PATH=/system/qnx-mac:/mine')"
run "$probe" abort
check "one-shot: a crash gives 128+signal" 134 "$status"
check "one-shot: the shell's message stays out" "" "$(json "$result" stderr)"

# A space in QNX_MAC_HOME, with the real image builds: mkqnximage can't build in such a directory.
spaced="$out/home with space"
rm -rf "$spaced"
mkdir -p "$spaced"
QNX_MAC_HOME="$spaced" "$qnx_mac" run --json "$probe" exit 5 >"$result" 2>"$out/vm-tests.err"
check "a space in QNX_MAC_HOME: a one-shot run" "5 one-shot" "$? $(json "$result" vm)"
QNX_MAC_HOME="$spaced" "$qnx_mac" vm start --json >"$result" 2>"$out/vm-tests.err"
check "a space in QNX_MAC_HOME: vm start" true "$(json "$result" ok)"
QNX_MAC_HOME="$spaced" "$qnx_mac" run --json "$probe" exit 6 >"$result" 2>"$out/vm-tests.err"
check "a space in QNX_MAC_HOME: a run in the persistent VM" "6 persistent" "$? $(json "$result" vm)"
QNX_MAC_HOME="$spaced" "$qnx_mac" vm stop >/dev/null 2>&1
rm -rf "$spaced"
check "the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null)"

if [[ $failures -gt 0 ]]; then
  echo "vm-tests: $failures FAILED"
  exit 1
fi
echo "vm-tests: PASS"
