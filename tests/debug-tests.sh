#!/bin/bash
# Checks qnx-mac debug on real QNX 8.0 in QEMU, with the SDP's GDB in the container. Starts its own persistent
# VM (and won't run if one is up): a two-thread C++ program, breakpoints, backtraces, locals, stepping,
# attach, a core file on QNX and on the Mac, a shared library, a source path with a space, MI and DAP
# as an editor speaks them, two sessions at once, --env, a Rust program built with qnx-mac cargo, and
# that nothing is left behind however a session ends. Needs the installed SDP. Takes a few minutes.
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests/debug"
qnx_mac="$root/bin/qnx-mac"
failures=0
# Tests never write to the person's core store: a crash here is kept in a store of this test's own,
# and the person's is checked to be unchanged at the end.
user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null)"
export QNX_MAC_CORE_STORE="$root/build/tests/debug-cores"
rm -rf "$QNX_MAC_CORE_STORE"

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}
contains() {  # Usage: contains <name> <text> <file>
  if grep -qF -- "$2" "$3"; then
    echo "ok: $1"
  else
    echo "FAIL: $1: no [$2] in $3:"
    sed 's/^/    /' "$3" | tail -30
    failures=$((failures + 1))
  fi
}
vm_quiet() { "$qnx_mac" vm shell -- /bin/sh -c "$1" 2>/dev/null; }
# The SDP's GDB crashes now and then with an internal error in a session that steps through threads
# (README, "When GDB crashes"; tests/debug-stress.sh measures how often). qnx-mac can't fix that, so a
# session whose GDB reported one in its MI stream runs once more, and counts as a GDB flake, not a pass.
# Only that internal error: a crash as GDB ends the session is never retried (tests/debug-flake.py).
flakes=0
gdb_crash() {  # Usage: gdb_crash <debug-protocol.py result>: GDB's internal error, if the session is a flake
  python3 "$root/tests/debug-flake.py" "$1"
}
# Runs an editor's session; after a GDB crash, once more. Leaves its status in $protocol_status.
# Usage: protocol <name> <result file> <command...>
protocol() {
  local name="$1" file="$2" crash
  shift 2
  "$@" >"$file" 2>&1
  protocol_status=$?
  [[ $protocol_status != 0 ]] || return 0
  crash="$(gdb_crash "$file")"
  [[ -n "$crash" ]] || return 0
  flakes=$((flakes + 1))
  echo "FLAKE: $name: GDB crashed ($crash); running it once more (the first result: ${file%.json}.flake.json)"
  mv "$file" "${file%.json}.flake.json"
  "$@" >"$file" 2>&1
  protocol_status=$?
}
vm_key="${QNX_MAC_HOME:-$HOME/.qnx-mac}/vm/persistent/id_ed25519"
# Processes on the Mac that use this VM's key, such as a forward or the connection a session holds:
# ssh with the key anywhere in its command line. The key's path is matched as fixed text.
key_users() {
  ps -axo pid=,command= | awk -v key="$vm_key" -v me="$$" 'index($0, key) && $1 != me && !/awk -v key/ { print }'
}
# TCP ports listening on the Mac that belong to a process using this VM's key: a forward to pdebug
# would be one, and any local process could connect to it first.
key_listeners() {
  local pid
  for pid in $(lsof -nP -t -iTCP -sTCP:LISTEN 2>/dev/null | sort -u); do
    ps -p "$pid" -o command= 2>/dev/null | awk -v key="$vm_key" 'index($0, key) { found = 1 } END { exit !found }' &&
      lsof -nP -a -p "$pid" -iTCP -sTCP:LISTEN 2>/dev/null | tail -n +2
  done
}
# Waits for a session to have nothing left: no pdebug, no deploy directory, no container, and no
# ssh with the VM's key on the Mac. The watchdog after a kill -9 takes a moment to notice.
nothing_left() {  # Usage: nothing_left <name>
  local i left="" containers="" ssh="" own_home
  # This home's debug containers only, by their label: another home's sessions (another checkout's
  # tests, say) may run at the same time.
  own_home="$(cd "${QNX_MAC_HOME:-$HOME/.qnx-mac}" && pwd -P)"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    left="$(vm_quiet 'pidin -F "%a %A" | grep -E "[p]debug|/tmp/[q]nx-mac-"; ls /tmp | grep qnx-mac-' || true)"
    containers="$(docker ps -a --filter "label=qnx-mac.home=$own_home" --format '{{.Names}}' | grep qnx-mac-debug || true)"
    ssh="$(key_users)"
    [[ -z "$left$containers$ssh" ]] && break
    sleep 1
  done
  check "$1: nothing left on QNX" "" "$left"
  check "$1: no container" "" "$containers"
  check "$1: no ssh with the VM's key on the Mac" "" "$ssh"
}

rm -rf "$out"
space="$out/debug sources"
mkdir -p "$space"
cp "$root/tests/debug/threads.cpp" "$root/tests/debug/shared-lib.c" "$root/tests/debug/shared-main.c" "$root/tests/debug/env.c" "$root/tests/debug/together.c" \
  "$root/tests/debug/race.c" "$space/"
# Built in their own directory, so that DWARF records the path with the space in it.
(
  cd "$space" || exit 1
  "$root/bin/qnx-clang++" -g -O0 threads.cpp -o threads || exit 1
  "$root/bin/qnx-clang" -g -O0 -fPIC -shared -Wl,-soname,libtwice.so.1 shared-lib.c -o libtwice.so.1 || exit 1
  "$root/bin/qnx-clang" -g -O0 shared-main.c libtwice.so.1 -o shared || exit 1
  "$root/bin/qnx-clang" -g -O0 env.c -o env || exit 1
  "$root/bin/qnx-clang" -g -O0 together.c -o together || exit 1
  "$root/bin/qnx-clang" -g -O0 race.c -o race || exit 1
) || exit 1
threads="$space/threads"
compute_line=22

before="$("$qnx_mac" vm status --json)" || true
if [[ "$before" == *'"state":"running"'* || "$before" == *'"state":"starting"'* ]]; then
  echo "debug-tests: a persistent VM is already running; stop it first (qnx-mac vm stop)" >&2
  exit 2
fi

# No VM: a clear failure that doesn't start one.
"$qnx_mac" debug "$threads" </dev/null >"$out/novm.out" 2>"$out/novm.err"
check "no VM: exit 126" 126 "$?"
contains "no VM: names vm start" "qnx-mac vm start" "$out/novm.err"
check "no VM: nothing on stdout" "" "$(cat "$out/novm.out")"
check "no VM: none was started" "$(echo "$before" | grep -c '"state":"stopped"')" "$("$qnx_mac" vm status --json | grep -c '"state":"stopped"')"

trap '"$qnx_mac" vm stop >/dev/null 2>&1' EXIT
"$qnx_mac" vm start --json >"$out/vm.json" 2>&1
check "vm start" 0 "$?"

# ---------------------------------------------------------------- interactive session, driven from stdin
cat > "$out/session.gdb" <<'GDB'
info sharedlibrary
break compute
continue
bt
info threads
info locals
up
print job->label
down
next
print value
list 20,24
info source
quit
GDB
start=$SECONDS
"$qnx_mac" debug "$threads" <"$out/session.gdb" >"$out/session.out" 2>"$out/session.err"
check "session: GDB's status" 0 "$?"
echo "session: took $((SECONDS - start))s"
contains "session: stops at main" 'main (argc=' "$out/session.out"
contains "session: libraries from the target files resolve" 'Yes         /home/qnxdev/qnx800/target/qnx/aarch64le/lib/libc.so.6' "$out/session.out"
contains "session: breakpoint in a thread" "hit Breakpoint" "$out/session.out"
contains "session: backtrace through worker" "in worker (arg=" "$out/session.out"
contains "session: info threads" "pid " "$out/session.out"
contains "session: locals" "value = " "$out/session.out"
contains "session: step" "value *= 2" "$out/session.out"
contains "session: a std::string local has its text" "alpha" "$out/session.out"
contains "session: the source is found, in a path with a space" "long value = id * 100 + step" "$out/session.out"
contains "session: the source path" "$space/threads.cpp" "$out/session.out"
nothing_left "session"

# Sources through a link to a directory out of the project (vendor -> ../many), more of them than
# qnx-mac mounts one file at a time (256): the directory is mounted, so GDB finds the last of them too.
vendored="$out/vendored"
mkdir -p "$vendored/proj" "$vendored/many"
ln -s ../many "$vendored/proj/manyl"
for i in $(seq 1 300); do
  printf 'int v%d = %d;\n' "$i" "$i" > "$vendored/many/f$i.c"
  printf '#include "manyl/f%d.c"\n' "$i"
done > "$vendored/proj/main.c"
printf 'int main(void) { return v1 + v300; }\n' >> "$vendored/proj/main.c"
(cd "$vendored/proj" && "$root/bin/qnx-clang" -g -O0 main.c -o prog) || exit 1
(cd "$vendored/proj" && "$qnx_mac" debug "$vendored/proj/prog" <<<$'list f99.c:1,1\nlist f300.c:1,1\nlist f1.c:1,1\nquit') \
  >"$out/vendored.out" 2>"$out/vendored.err"
check "300 sources through a link: GDB's status" 0 "$?"
contains "300 sources through a link: f99.c, which a copy for each lost" "int v99 = 99;" "$out/vendored.out"
contains "300 sources through a link: the last one" "int v300 = 300;" "$out/vendored.out"
contains "300 sources through a link: the first one" "int v1 = 1;" "$out/vendored.out"
check "300 sources through a link: no warning" "" "$(grep 'qnx-mac: warning' "$out/vendored.err")"
nothing_left "300 sources through a link"

# Arguments reach the program exactly as qnx-mac run passes them: spaces, quotes, backslashes, a tab,
# shell characters, UTF-8, and < or > inside a word or after a space or a digit other than 2.
# The program's output comes through GDB, on its standard error when that isn't a terminal.
# shellcheck disable=SC2016,SC1003  # passed as they are
args=("two words" 'say "hi"' 'a\b' 'c\\d' 'e\' $'t\tb' '$HOME' '`id`' '*' ';' 'é' 'x<y' '1>x' ' <c' "it's" '2')
"$qnx_mac" debug "$threads" args "${args[@]}" <<<$'continue\nquit' >"$out/args.out" 2>&1
"$qnx_mac" run "$threads" args "${args[@]}" >"$out/args-run.out" 2>&1
contains "args: two words" 'arg 0 [two words]' "$out/args.out"
contains "args: quotes" 'arg 1 [say "hi"]' "$out/args.out"
# GDB gives the program a terminal, so its lines end in \r\n.
check "args: all of them as qnx-mac run passes them" "$(grep '^arg ' "$out/args-run.out")" "$(grep '^arg ' "$out/args.out" | tr -d '\r')"
check "args: all of them" "${#args[@]}" "$(grep -c '^arg ' "$out/args.out")"
nothing_left "args"
# An empty argument, and one that starts with <, > or 2>, can't be passed as they are: refused.
for bad in "" "<in" ">out" "2>err"; do
  "$qnx_mac" debug "$threads" args first "$bad" last </dev/null >"$out/args-bad.out" 2>&1
  check "args: [$bad] is refused" 126 "$?"
done

# --env: the variables reach the program through pdebug, intact, and GDB's own environment in the
# container (QNX_HOST, which the SDP's script sets) doesn't.
# shellcheck disable=SC2016  # passed as it is
"$qnx_mac" debug --env E1=1 --env 'E2=two words, "q" $HOME' --env LD_LIBRARY_PATH=/mine "$space/env" E1 E2 QNX_HOST LD_LIBRARY_PATH \
  <<<$'continue\nquit' >"$out/env.out" 2>&1
check "--env: GDB's status" 0 "$?"
contains "--env: a plain value" 'env E1 [1]' "$out/env.out"
# shellcheck disable=SC2016  # literal
contains "--env: a value with spaces, quotes and \$" 'env E2 [two words, "q" $HOME]' "$out/env.out"
contains "--env: nothing from GDB's environment" 'env QNX_HOST [(unset)]' "$out/env.out"
check "--env LD_LIBRARY_PATH: after the session's directory" 1 "$(tr -d '\r' < "$out/env.out" | grep -cE '^env LD_LIBRARY_PATH \[/tmp/qnx-mac-[0-9a-f]+:/mine\]$')"
nothing_left "--env"

# GDB's status is the session's status, whatever it is: quit with a code.
"$qnx_mac" debug "$threads" <<<'quit 7' >/dev/null 2>"$out/status.err"
check "qnx-mac debug exits with GDB's status" 7 "$?"
nothing_left "status"

# A crash of GDB, raised here from GDB's own shell (whose parent is GDB). GDB isn't the container's
# first process, so the crash ends it with 128 + the signal, as a shell reports it (not 127, which
# PID 1 gets from abort(), or never, after a SIGSEGV it raises itself), and qnx-mac says so.
# shellcheck disable=SC2016  # expanded by GDB's shell
"$qnx_mac" debug "$threads" <<<'shell kill -ABRT $PPID' >"$out/gdb-crash.out" 2>"$out/gdb-crash.err"
check "GDB crashed: 128 + SIGABRT" 134 "$?"
contains "GDB crashed: says so" "qnx-mac: GDB crashed (signal 6, SIGABRT)" "$out/gdb-crash.err"
nothing_left "GDB crashed"
# With MI: a SIGSEGV, with GDB's last lines. The time limit is for a GDB that is the first process.
# shellcheck disable=SC2016  # expanded by GDB's shell
printf '%s\n' '-interpreter-exec console "shell kill -SEGV $PPID"' |
  perl -e 'alarm 120; exec @ARGV' "$qnx_mac" debug --interpreter mi2 "$threads" >"$out/gdb-crash-mi.out" 2>"$out/gdb-crash-mi.err"
check "GDB crashed, MI: 128 + SIGSEGV" 139 "$?"
contains "GDB crashed, MI: says so" "qnx-mac: GDB crashed (signal 11, SIGSEGV)" "$out/gdb-crash-mi.err"
contains "GDB crashed, MI: with GDB's last lines" "qnx-mac: the last of what GDB wrote:" "$out/gdb-crash-mi.err"
check "GDB crashed, MI: standard output is the protocol alone" "" \
  "$(grep -vE '^[0-9]*[*=+~@&^]|^\(gdb\) ?$' "$out/gdb-crash-mi.out" || true)"
nothing_left "GDB crashed, MI"
# GDB's own internal error, set off at will (tests/debug-crash.py): the editor sends nothing after
# -exec-run and keeps its side open, so a GDB that stays after crashing would wait for ever. The
# session ends by itself, with the crash's status, says so on standard error and in the editor's
# console, and leaves nothing behind. GDB hardly ever goes a minute without the crash; if it does,
# the session is run again, at most three times.
crash_json() {  # Usage: crash_json <field>: a field of debug-crash.py's result
  python3 -c 'import json, sys; r = json.load(open(sys.argv[1])); v = r.get(sys.argv[2]); print(json.dumps(v) if isinstance(v, (list, dict)) else v)' "$out/gdb-internal.json" "$1" 2>/dev/null
}
for attempt in 1 2 3; do
  perl -e 'alarm 300; exec @ARGV' python3 "$root/tests/debug-crash.py" "$qnx_mac" "$space/race" 60 >"$out/gdb-internal.json" 2>&1
  [[ "$(crash_json crashed)" == True ]] && break
  echo "GDB's internal error: no crash in a minute (attempt $attempt of 3)"
  nothing_left "GDB's internal error, no crash"
done
check "GDB's internal error: GDB crashed" True "$(crash_json crashed)"
check "GDB's internal error: the session ended by itself, with 128 + the signal" yes \
  "$(status="$(crash_json status)"; [[ "$status" == 134 || "$status" == 139 ]] && echo yes || echo "no: status $status")"
check "GDB's internal error: soon after the crash" yes \
  "$(python3 -c 'import sys; s = sys.argv[1]; print("yes" if s not in ("", "None") and float(s) <= 20 else "no: " + s)' "$(crash_json seconds)")"
check "GDB's internal error: says so" "qnx-mac: GDB crashed (signal" \
  "$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["stderr"][0][:28])' "$out/gdb-internal.json" 2>/dev/null)"
contains "GDB's internal error: and in the editor's console" '~\"qnx-mac: GDB crashed (signal' "$out/gdb-internal.json"
contains "GDB's internal error: with GDB's words there" "~\\\"qnx-mac: GDB's message: internal-error: " "$out/gdb-internal.json"
check "GDB's internal error: standard output is the protocol alone" "[]" "$(crash_json stray)"
nothing_left "GDB's internal error"

# ---------------------------------------------------------------- shared library installed with --file
cat > "$out/shared.gdb" <<'GDB'
break libtwice
continue
info sharedlibrary
bt
info source
finish
quit
GDB
"$qnx_mac" debug --file "$space/libtwice.so.1" "$space/shared" <"$out/shared.gdb" >"$out/shared.out" 2>"$out/shared.err"
check "shared library: GDB's status" 0 "$?"
contains "shared library: the --file library's symbols are read" "Yes         $space/libtwice.so.1" "$out/shared.out"
contains "shared library: breakpoint in it" "libtwice (value=21)" "$out/shared.out"
contains "shared library: its source is found" "shared-lib.c" "$out/shared.out"
nothing_left "shared library"

# ---------------------------------------------------------------- attach
"$qnx_mac" run --timeout 60 "$threads" wait >"$out/attach.run" 2>/dev/null &
runner=$!
for _ in $(seq 1 60); do
  grep -q 'waiting pid=' "$out/attach.run" 2>/dev/null && break
  sleep 1
done
pid="$(sed -n 's/^waiting pid=//p' "$out/attach.run")"
check "attach: the program is running" yes "$([[ -n "$pid" ]] && echo yes || echo no)"
cat > "$out/attach.gdb" <<'GDB'
bt
detach
quit
GDB
"$qnx_mac" debug --attach "$pid" "$threads" <"$out/attach.gdb" >"$out/attach.out" 2>"$out/attach.err"
check "attach: GDB's status" 0 "$?"
contains "attach: a backtrace into main" "main (argc=" "$out/attach.out"
check "attach: the program goes on running" alive "$(vm_quiet "kill -0 $pid && echo alive")"
vm_quiet "kill -KILL $pid" >/dev/null
wait "$runner" 2>/dev/null
nothing_left "attach"

# ---------------------------------------------------------------- core files
# A crash in run keeps its core in the store with the binary, removed from QNX: QNX's dumper was
# restarted at boot with -I (the pid in the name) and -H. Every core this test keeps is removed again.
store="$QNX_MAC_CORE_STORE"
field() {  # Usage: field <JSON file> <path, such as core.id>
  python3 -c 'import json, sys
v = json.load(open(sys.argv[1]))
for k in sys.argv[2].split("."):
    v = v[int(k)] if isinstance(v, list) else (v or {}).get(k)
print("null" if v is None else str(v).lower() if isinstance(v, bool) else v)' "$1" "$2" 2>/dev/null
}
kept=()
check "core: dumper runs with -I and -H 128M, its own options kept" yes \
  "$(grep -q -- '-U 30:30 -d /data/var/dumper -M 1000 -D cores -I -H 128M' <<<"$(vm_quiet 'pidin -p dumper -F "%A"')" && echo yes || echo no)"
"$qnx_mac" run --json "$threads" crash >"$out/crash.json" 2>/dev/null
check "core: the crash gives SIGSEGV" 139 "$?"
check "core: a core confirms the signal" "SIGSEGV core" "$(field "$out/crash.json" signal) $(field "$out/crash.json" signal_source)"
id="$(field "$out/crash.json" core.id)"
kept+=("$id")
check "core: kept in the store" yes "$([[ -f "$store/$id/core" && -f "$store/$id/program/threads" ]] && echo yes || echo no)"
check "core: the build ID is the program's" "$("${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/llvm-readelf" -n "$threads" | sed -n 's/^ *Build ID: *//p')" \
  "$(field "$out/crash.json" core.build_id)"
check "core: nothing left in /data/var/dumper" "" "$(vm_quiet 'ls /data/var/dumper')"
"$qnx_mac" core show --json "$id" >"$out/core-show.json" 2>"$out/core-show.err"
check "core show: exit 0" 0 "$?"
check "core show: the thread that crashed" 1 "$(field "$out/core-show.json" faulting_thread)"
check "core show: main in its frames" main "$(field "$out/core-show.json" threads.0.frames.1.function)"
check "core show: the line" "threads.cpp 49" "$(basename "$(field "$out/core-show.json" threads.0.frames.1.file)") $(field "$out/core-show.json" threads.0.frames.1.line)"
check "core show: the binary is the one that crashed" true "$(field "$out/core-show.json" build_id_match)"
check "core show: no warnings" "[]" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["warnings"])' "$out/core-show.json")"
"$qnx_mac" core show "${id:0:12}" >"$out/core-show.txt" 2>&1
contains "core show: an abbreviated id, a readable backtrace" "main (argc=2" "$out/core-show.txt"
cat > "$out/core.gdb" <<'GDB'
bt
frame 1
info locals
quit
GDB
"$qnx_mac" core debug "$id" <"$out/core.gdb" >"$out/core.out" 2>"$out/core.err"
check "core debug: GDB's status" 0 "$?"
contains "core debug: the backtrace" "main (argc=" "$out/core.out"
contains "core debug: the crash's line" "raise(SIGSEGV)" "$out/core.out"
# Another build of the program: its build ID differs, so the core is refused with it.
(cd "$space" && "$root/bin/qnx-clang++" -g -O1 threads.cpp -o threads-o1) || exit 1
"$qnx_mac" debug --core "$store/$id/core" "$space/threads-o1" <"$out/core.gdb" >"$out/core-o1.out" 2>"$out/core-o1.err"
check "core, another build: refused with 126" 126 "$?"
contains "core, another build: says so" "is not the binary that crashed" "$out/core-o1.err"
"$qnx_mac" debug --force --core "$store/$id/core" "$space/threads-o1" <"$out/core.gdb" >"$out/core-o1.out" 2>"$out/core-o1.err"
check "core, another build, --force: GDB runs" 0 "$?"
contains "core, another build, --force: a warning" "opening it anyway (--force)" "$out/core-o1.err"
# A core on QNX that no run kept, as from a program started by hand: debug --core reads it from QNX,
# and core pull keeps it and removes it.
"$qnx_mac" vm shell -- /bin/sh -c 'cat > /data/var/dumper/byhand-4242.core' <"$store/$id/core" 2>/dev/null
"$qnx_mac" debug --core /data/var/dumper/byhand-4242.core "$threads" <"$out/core.gdb" >"$out/qnx-core.out" 2>"$out/qnx-core.err"
check "core on QNX: GDB's status" 0 "$?"
contains "core on QNX: a backtrace" "main (argc=" "$out/qnx-core.out"
nothing_left "core on QNX"
"$qnx_mac" core pull --json >"$out/pull.json" 2>/dev/null
check "core pull: exit 0" 0 "$?"
pulled="$(field "$out/pull.json" pulled.0.id)"
kept+=("$pulled")
check "core pull: named after the file" yes "$([[ "$pulled" == byhand-*-4242 ]] && echo yes || echo "no: $pulled")"
check "core pull: removed from QNX" "" "$(vm_quiet 'ls /data/var/dumper')"
"$qnx_mac" core debug "$pulled" "$threads" <"$out/core.gdb" >"$out/pulled.out" 2>&1
contains "core debug: a pulled core with its program" "main (argc=" "$out/pulled.out"
# The same core on the Mac, at a path with a space, needs no VM.
cp "$store/$id/core" "$out/copied core"
"$qnx_mac" debug --core "$out/copied core" "$threads" <"$out/core.gdb" >"$out/mac-core.out" 2>"$out/mac-core.err"
check "core on the Mac: GDB's status" 0 "$?"
contains "core on the Mac: a backtrace" "main (argc=" "$out/mac-core.out"
rm -f "$out/copied core"
"$qnx_mac" debug --core /data/var/dumper/no-such "$threads" </dev/null >"$out/nocore.out" 2>"$out/nocore.err"
check "a missing core file: exit 126" 126 "$?"
contains "a missing core file: says so" "core file" "$out/nocore.err"
# Two crashes of one program at once: two cores, each kept by its own run.
"$qnx_mac" run --json "$threads" crash >"$out/crash-a.json" 2>/dev/null &
first=$!
"$qnx_mac" run --json "$threads" crash >"$out/crash-b.json" 2>/dev/null
wait "$first"
a="$(field "$out/crash-a.json" core.id)" b="$(field "$out/crash-b.json" core.id)"
kept+=("$a" "$b")
check "two crashes at once: two cores" yes "$([[ "$a" != null && "$b" != null && "$a" != "$b" && -f "$store/$a/core" && -f "$store/$b/core" ]] && echo yes || echo "no: $a $b")"
check "two crashes at once: nothing left in /data/var/dumper" "" "$(vm_quiet 'ls /data/var/dumper')"
# --no-core keeps nothing and leaves nothing on QNX.
"$qnx_mac" run --json --no-core "$threads" crash >"$out/nocore.json" 2>/dev/null
check "run --no-core: skipped, nothing left on QNX" "--no-core|" "$(field "$out/nocore.json" core.skipped)|$(vm_quiet 'ls /data/var/dumper')"

# ---------------------------------------------------------------- MI and DAP, as an editor
for mode in mi2 dap; do
  protocol "$mode" "$out/$mode.json" python3 "$root/tests/debug-protocol.py" "$mode" "$qnx_mac" "$threads" "$space/threads.cpp" "$compute_line"
  check "$mode: the editor session succeeds" 0 "$protocol_status"
  grep -q '"failures": \[\]' "$out/$mode.json" || sed 's/^/    /' "$out/$mode.json" | head -30
  check "$mode: nothing else on stdout" true "$(python3 -c 'import json,sys; print(str(json.load(open(sys.argv[1]))["clean"]).lower())' "$out/$mode.json")"
done
nothing_left "protocols"
# Two threads trap at one breakpoint at once; GDB reports one, the breakpoint is deleted, and QNX reports
# the other's trap on the resume: qnx-mac's relay recognises it and resumes, so the program runs to the
# end. The program's own SIGTRAPs are still reported. It happens in most sessions, not every one.
python3 "$root/tests/debug-late-trap.py" "$qnx_mac" "$space/together" 26 >"$out/late-trap.json" 2>&1
check "MI: a breakpoint trap reported after its breakpoint was deleted is resumed; the program's own SIGTRAP is not" 0 "$?"
grep -q '"failures": \[\]' "$out/late-trap.json" || sed 's/^/    /' "$out/late-trap.json" | head -30
echo "MI: sessions that showed a late breakpoint trap: $(python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print("%d of %d" % (r.get("late_traps", 0), len(r.get("sessions", []))))' "$out/late-trap.json" 2>/dev/null)"
nothing_left "late trap"
# Zed passes the program's arguments after it in gdb_args, and none in the launch request.
protocol "dap, arguments" "$out/dap-args.json" env QNX_MAC_TEST_ARGS='["count", "a", "two words", "say \"hi\"", "\u00e9"]' \
  python3 "$root/tests/debug-protocol.py" dap "$qnx_mac" "$threads" "$space/threads.cpp" "$compute_line"
check "dap: arguments after the program reach it" 0 "$protocol_status"
grep -q '"failures": \[\]' "$out/dap-args.json" || sed 's/^/    /' "$out/dap-args.json" | head -20
# VS Code: what its C/C++ extension sends with the launch.json that qnx-mac editor --vscode writes, from
# the project directory, which has a .gdbinit that the extension passes with -x after the program.
"$qnx_mac" editor --print --vscode "$space" 2>/dev/null | awk '/^==> .vscode\/launch.json <==$/ { found = 1; next } found' >"$out/launch.json"
printf 'echo a .gdbinit that is not for the container\n' >"$space/.gdbinit"
protocol "VS Code" "$out/vscode.json" env QNX_MAC_TEST_LOG="$out/vscode.log" \
  python3 "$root/tests/debug-protocol.py" vscode "$out/launch.json" "$threads" "$space/threads.cpp" "$compute_line"
check "VS Code: the launch, a breakpoint, stack, locals, a watch, a step and the end" 0 "$protocol_status"
if ! grep -q '"failures": \[\]' "$out/vscode.json"; then
  sed 's/^/    /' "$out/vscode.json" | head -40
  echo "    the last of what qnx-mac printed ($out/vscode.log):"
  tail -15 "$out/vscode.log" | cut -c1-200 | sed 's/^/    /'
fi
# The extension reads each thread's id from its target-id, rather than making one up (-2, -3...).
check "VS Code: the threads' ids are their QNX thread ids" "main and a worker, all read" \
  "$(python3 -c '
import json, sys
ids = json.load(open(sys.argv[1])).get("thread_ids") or []
read = all(tid is not None and target == f"Thread {tid}" for target, tid in ids)
print(("main and a worker" if len(ids) >= 2 else f"{len(ids)} threads") + (", all read" if read else f": {ids}"))' "$out/vscode.json")"
# GDB sometimes leaves the program stopped after a thread ends (see README); qnx-mac resumes it.
echo "VS Code: resumed after a lost thread: $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("resumed_after_lost_thread"))' "$out/vscode.json") time(s)"
# The replay fails as the extension does for a configuration without targetArchitecture.
grep -v '"targetArchitecture"' "$out/launch.json" >"$out/launch-no-arch.json"
python3 "$root/tests/debug-protocol.py" vscode "$out/launch-no-arch.json" "$threads" "$space/threads.cpp" "$compute_line" >"$out/vscode-no-arch.json" 2>&1
check "VS Code: no targetArchitecture fails as the extension does" "1 Parameter 'arch'" \
  "$? $(grep -o "Parameter 'arch'" "$out/vscode-no-arch.json")"
protocol "VS Code, pause" "$out/pause-vscode.json" env QNX_MAC_TEST_PAUSE="wait" \
  python3 "$root/tests/debug-protocol.py" vscode "$out/launch.json" "$threads" "$space/threads.cpp" "$compute_line"
check "VS Code: Pause, a breakpoint added while running, and Stop" 0 "$protocol_status"
grep -q '"failures": \[\]' "$out/pause-vscode.json" || sed 's/^/    /' "$out/pause-vscode.json" | head -40
rm -f "$space/.gdbinit"
nothing_left "VS Code"
for mode in mi2 dap; do
  protocol "pause, $mode" "$out/pause-$mode.json" env QNX_MAC_TEST_PAUSE="wait" \
    python3 "$root/tests/debug-protocol.py" "$mode" "$qnx_mac" "$threads" "$space/threads.cpp" 0
  check "$mode: a running program: Pause (mi2) and ending the session work" 0 "$protocol_status"
  grep -q '"failures": \[\]' "$out/pause-$mode.json" || sed 's/^/    /' "$out/pause-$mode.json" | head -30
  nothing_left "pause, $mode"
done

# ---------------------------------------------------------------- the end of an MI session: qnx-mac's kill
# The SDP's GDB detaches from a program it started as an MI session ends, rather than kill it: qnx-mac
# has GDB kill it first, at -gdb-exit or the end of input, with the program running or stopped. A
# process attached to in a session that started nothing is left running. (The teardown kills a
# detached program a moment later, so only GDB's own line tells qnx-mac's kill from it.)
end_field() { python3 -c 'import json, sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]) or "")' "$1" "$2" 2>/dev/null; }
for how in exit-running exit-stopped eof-running eof-stopped; do
  python3 "$root/tests/debug-end.py" "$qnx_mac" "$threads" "$how" >"$out/end-$how.json" 2>&1
  check "MI, $how: the session ends" 0 "$?"
  check "MI, $how: GDB kills the program it started" killed "$(end_field "$out/end-$how.json" fate)"
  pid="$(end_field "$out/end-$how.json" pid)"
  check "MI, $how: the program is gone" gone "$(vm_quiet "kill -0 ${pid:-0} 2>/dev/null && echo alive || echo gone")"
  grep -q '"failures": \[\]' "$out/end-$how.json" || sed 's/^/    /' "$out/end-$how.json" | head -30
  nothing_left "MI, $how"
done
"$qnx_mac" run --timeout 60 "$threads" wait >"$out/end-attach.run" 2>"$out/end-attach.err" &
runner=$!
for _ in $(seq 1 60); do
  grep -q 'waiting pid=' "$out/end-attach.run" 2>/dev/null && break
  sleep 1
done
pid="$(sed -n 's/^waiting pid=//p' "$out/end-attach.run")"
python3 "$root/tests/debug-end.py" "$qnx_mac" "$threads" attach "${pid:-0}" >"$out/end-attach.json" 2>&1
check "MI, -target-attach in a session that started nothing: GDB detaches" detached "$(end_field "$out/end-attach.json" fate)"
[[ -n "$pid" ]] || sed 's/^/    the run: /' "$out/end-attach.err"
check "MI, -target-attach: the process goes on running" alive "$(vm_quiet "kill -0 ${pid:-0} && echo alive")"
vm_quiet "kill -KILL ${pid:-0}" >/dev/null
wait "$runner" 2>/dev/null
nothing_left "MI, -target-attach"

# ---------------------------------------------------------------- the terminal
python3 "$root/tests/debug-tty.py" "$qnx_mac" "$threads" >"$out/tty.out" 2>&1
check "a terminal: stops at main, readline completes and recalls, Ctrl-C stops the program, the hint (simulated) appears once, quit ends the session" 0 "$?"
grep -q '^EXIT: 0' "$out/tty.out" || sed 's/^/    /' "$out/tty.out" | tail -20
nothing_left "terminal"

# ---------------------------------------------------------------- two sessions at once
two_sessions() {
  for i in 1 2; do
    python3 "$root/tests/debug-protocol.py" mi2 "$qnx_mac" "$threads" "$space/threads.cpp" "$compute_line" >"$out/two-$i.json" 2>&1 &
    eval "two$i=\$!"
  done
  # shellcheck disable=SC2154  # set by eval above
  wait "$two1"; first=$?
  # shellcheck disable=SC2154
  wait "$two2"; second=$?
}
two_sessions
# Run both once more after a GDB crash, unless the other failed for another reason.
crashed="$(gdb_crash "$out/two-1.json")$(gdb_crash "$out/two-2.json")"
if [[ -n "$crashed" ]] &&
  { [[ $first == 0 || -n "$(gdb_crash "$out/two-1.json")" ]] && [[ $second == 0 || -n "$(gdb_crash "$out/two-2.json")" ]]; }; then
  flakes=$((flakes + 1))
  echo "FLAKE: two sessions at once: GDB crashed (${crashed:0:200}); running both once more"
  for i in 1 2; do mv "$out/two-$i.json" "$out/two-$i.flake.json"; done
  two_sessions
fi
check "two sessions at once: both succeed" "0 0" "$first $second"
nothing_left "two sessions"

# ---------------------------------------------------------------- however a session ends, nothing is left
# Starts a session that waits for commands forever, and prints its process id when it is at main.
begin_session() {  # Usage: begin_session <fifo>
  mkfifo "$1"
  # The descriptor keeps the FIFO open after qnx-mac reads from it, so it doesn't see end-of-file.
  exec 7<>"$1"
  # Not a process substitution: bash 3.2 can't wait for one. Input comes from the FIFO on 7.
  # A background process ignores SIGINT unless it is put back: the perl wrapper does that, as a terminal would.
  perl -e '$SIG{INT}="DEFAULT"; exec @ARGV' "$qnx_mac" debug "$threads" <&7 >"$out/kill.out" 2>"$out/kill.err" &
  session=$!
  for _ in $(seq 1 90); do
    grep -q 'main (argc=' "$out/kill.out" 2>/dev/null && break
    sleep 1
  done
  check "$2: the session is up" 1 "$(grep -c 'main (argc=' "$out/kill.out")"
}
end_session() { exec 7>&-; wait "$session" 2>/dev/null; rm -f "$1"; }
fifo="$out/session.fifo"
for sig in TERM HUP INT; do
  begin_session "$fifo" "SIG$sig"
  kill -"$sig" "$session"
  wait "$session" 2>/dev/null
  status=$?
  case "$sig" in TERM) want=143 ;; HUP) want=129 ;; INT) want=130 ;; esac
  check "SIG$sig ends the session" "$want" "$status"
  end_session "$fifo"
  nothing_left "SIG$sig"
done
begin_session "$fifo" "kill -9"
kill -9 "$session"
wait "$session" 2>/dev/null
end_session "$fifo"
nothing_left "kill -9"
# pdebug takes the first client that connects, with root's rights on QNX: nothing on the Mac may lead
# to it. During a session at main, no port listening on the Mac belongs to an ssh with the VM's key.
# (QEMU forwards only the VM's SSH port to the Mac.)
begin_session "$fifo" "pdebug out of reach"
pdebug_port="$(vm_quiet 'pidin -F "%A" | grep "^pdebug -f"' | awk '{ print $3 }' | head -1)"
check "pdebug out of reach: pdebug runs on a port of its own" yes "$([[ "$pdebug_port" =~ ^[0-9]+$ ]] && echo yes || echo no)"
check "pdebug out of reach: no port on the Mac leads to it" "" "$(key_listeners)"
echo quit >&7
end_session "$fifo"
nothing_left "pdebug out of reach"

# ---------------------------------------------------------------- Rust
# The program in tests/rust, built with qnx-mac cargo: a breakpoint in a named thread's closure, the
# threads, a symbolised backtrace into std (whose sources are shown), and a Vec printed by the
# toolchain's pretty-printers. Skipped without a Rust toolchain that has rust-src.
# It is built as cargo builds it by default, whatever the caller's environment and cargo configuration
# say: with the dev profile's full debug information (CARGO_PROFILE_DEV_DEBUG=line-tables-only, which
# a build-slot script may set, leaves out types and namespaces: GDB then names the closure
# `{closure#1}` and prints the Vec's raw fields), and with no rustc wrapper (an empty RUSTC_WRAPPER
# overrides build.rustc-wrapper: kache rewrites the paths of the program's and std's sources).
# Usage: rust_build <target directory> <log> [variable=value...]
rust_build() {
  local target="$1" log="$2" var unset_args=()
  shift 2
  while IFS= read -r var; do
    unset_args+=(-u "$var")
  done < <(env | sed -n 's/^\(CARGO_PROFILE_[A-Za-z0-9_]*\)=.*/\1/p')
  (cd "$root/tests/rust" && env ${unset_args[@]+"${unset_args[@]}"} RUSTC_WRAPPER= CARGO_TARGET_DIR="$target" "$@" \
    "$qnx_mac" cargo build --locked) >"$log" 2>&1
}
rust_target="$out/rust-target"
if rust_build "$rust_target" "$out/rust-build.log"; then
  rust_program="$rust_target/aarch64-unknown-qnx/debug/rust-check"
  rust_line="$(grep -n '// breakpoint' "$root/tests/rust/src/main.rs" | cut -d: -f1)"
  cat > "$out/rust.gdb" <<GDB
show language
break main.rs:$rust_line
continue
info threads
bt 3
print values
up
list
info auto-load python-scripts
continue
quit
GDB
  "$qnx_mac" debug "$rust_program" vec <"$out/rust.gdb" >"$out/rust.out" 2>"$out/rust.err"
  check "Rust: GDB's status" 0 "$?"
  contains "Rust: a breakpoint in a named thread" 'Thread 2 "vec-worker" hit Breakpoint 2, rust_check::main::{closure' "$out/rust.out"
  contains "Rust: info threads names the thread" '"vec-worker"' "$out/rust.out"
  contains "Rust: a backtrace into std" "std::sys::backtrace::__rust_begin_short_backtrace" "$out/rust.out"
  contains "Rust: std's sources are shown" "let result = f();" "$out/rust.out"
  contains "Rust: the toolchain's pretty-printers are loaded" "Yes     gdb_load_rust_pretty_printers.py" "$out/rust.out"
  contains "Rust: a Vec, pretty-printed" "Vec(size=3) = {10, 20, 30}" "$out/rust.out"
  check "Rust: no warning of a missing script" "" "$(grep 'Missing auto-load script' "$out/rust.out" "$out/rust.err" || true)"
  # The program's output comes through GDB, on its standard error when that isn't a terminal.
  contains "Rust: the program ran on to its end" "vec: 60" "$out/rust.err"
  nothing_left "Rust"
  # std's sources remapped to /rustc/<commit>/library, the path of rustc's own std, as a compiler cache
  # (kache) or cargo's trim-paths record them: qnx-mac debug finds them in the toolchain's rust-src.
  rustc="$(command -v rustc || echo "$HOME/.cargo/bin/rustc")"
  rust_sysroot="$(cd "$root/tests/rust" && "$rustc" --print sysroot)"
  rust_commit="$(cd "$root/tests/rust" && "$rustc" -vV | sed -n 's/^commit-hash: //p')"
  if rust_build "$out/rust-remapped" "$out/rust-remapped.log" \
    RUSTFLAGS="--remap-path-prefix=$rust_sysroot/lib/rustlib/src/rust=/rustc/$rust_commit"; then
    "$qnx_mac" debug "$out/rust-remapped/aarch64-unknown-qnx/debug/rust-check" vec <"$out/rust.gdb" \
      >"$out/rust-remapped.out" 2>"$out/rust-remapped.err"
    check "Rust, std remapped: GDB's status" 0 "$?"
    contains "Rust, std remapped: the backtrace names /rustc/<commit>" "at /rustc/$rust_commit/library/std/src/sys/backtrace.rs:" \
      "$out/rust-remapped.out"
    contains "Rust, std remapped: std's sources are shown" "let result = f();" "$out/rust-remapped.out"
    nothing_left "Rust, std remapped"
  else
    check "Rust, std remapped: built (see $out/rust-remapped.log)" 0 1
  fi
else
  echo "skipped: Rust (qnx-mac cargo build failed or there is no Rust toolchain with rust-src; see $out/rust-build.log)"
fi

# A GDB that can't connect to pdebug ends the session with 126 and says why, rather than going on to a
# prompt with nothing to debug: the container script and qnx-mac's check, with pdebug's port closed.
# (Run without --init, so gdb-run.pl is the container's first process and passes signals on itself.)
results="$out"
(
  # shellcheck source=../bin/qnx-mac
  source "$qnx_mac"
  set +e
  work="$out/no-pdebug"
  mkdir -p "$work"
  { echo "target qnx @TARGET@"; debug_connected_check; printf 'echo not-reached\\n\n'; } > "$work/session.gdb"
  debug_connected_check > "$work/connected.gdb"
  in_container -e QNX_MAC_DEBUG_GUEST_PORT=1 -e "QNX_MAC_DEBUG_SSH_PORT=$(state_get ssh_port)" -e QNX_MAC_DEBUG_SSH_USER=root \
    -e "QNX_MAC_DEBUG_SSH_DIR=$DEBUG_SSH_DIR" --mount "$(bind_mount "$work" "$work" readonly)" \
    --mount "$(bind_mount "$VM_KEY" "$DEBUG_SSH_DIR/id_ed25519" readonly)" \
    --mount "$(bind_mount "$VM_KNOWN_HOSTS" "$DEBUG_SSH_DIR/known_hosts" readonly)" \
    -- bash /opt/qnx-mac/gdb-session.sh "$work/session.gdb" --interpreter=mi2 </dev/null >"$work/out" 2>"$work/err"
  echo "status=$?"
) >"$out/no-pdebug.status"
# bin/qnx-mac, sourced in the subshell above, has variables of its own named as this script's; shellcheck
# takes them for this script's, changed in a subshell.
out="$results"
check "no pdebug to connect to: 126" "status=126" "$(cat "$out/no-pdebug.status")"
contains "no pdebug to connect to: says so" "couldn't connect to pdebug" "$out/no-pdebug/err"
check "no pdebug to connect to: stops there" "" "$(grep not-reached "$out/no-pdebug/out" || true)"

check "the VM stays up through it all" 0 "$("$qnx_mac" vm status >/dev/null; echo $?)"

# A one-shot run's crash: the core comes back over QNX's console, and opens as one from the VM does.
"$qnx_mac" vm stop >/dev/null 2>&1
"$qnx_mac" run --json "$threads" crash >"$out/oneshot-crash.json" 2>/dev/null
check "one-shot crash: SIGSEGV, confirmed by a core" "139 core one-shot" "$? $(field "$out/oneshot-crash.json" signal_source) $(field "$out/oneshot-crash.json" vm)"
id="$(field "$out/oneshot-crash.json" core.id)"
kept+=("$id")
"$qnx_mac" core show --json "$id" >"$out/oneshot-show.json" 2>/dev/null
check "one-shot crash: core show finds main" "main true" "$(field "$out/oneshot-show.json" threads.0.frames.1.function) $(field "$out/oneshot-show.json" build_id_match)"
for id in "${kept[@]}"; do
  [[ "$id" == null || -z "$id" ]] || "$qnx_mac" core rm "$id" >/dev/null 2>&1
done

check "the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null)"
if [[ $failures -gt 0 ]]; then
  if [[ $flakes -gt 0 ]]; then
    echo "debug-tests: $failures FAILED, and $flakes GDB flake(s) (FLAKE above)"
  else
    echo "debug-tests: $failures FAILED"
  fi
  exit 1
fi
if [[ $flakes -gt 0 ]]; then
  echo "debug-tests: PASS, with $flakes GDB flake(s): GDB crashed in a session that then passed once more (FLAKE above)"
  exit 0
fi
echo "debug-tests: PASS"
