#!/bin/bash
# VS Code's "QNX: open a core file" and "QNX: debug a program" configurations, driven through the
# Microsoft C/C++ extension's own debug adapter (OpenDebugAD7) as VS Code drives it: the launch.json
# that qnx-mac editor --vscode writes, with ${workspaceFolder} and the two prompts resolved as VS Code
# would, then initialize, launch and configurationDone over the Debug Adapter Protocol
# (tests/vscode-dap.pl). It passes when the adapter reports the program stopped, its threads and stack
# give main at the crash's line in the project's source, main's variables read, the Debug Console
# shows no error from the adapter, and disconnecting leaves no process or container.
#
# Needs the installed SDP (a crash in qnx-mac run, then GDB in the container) and the extension: it
# is skipped without it. QNX_MAC_TEST_CPPTOOLS names the adapter, if not the newest in
# ~/.vscode/extensions. One run on QNX and a program debugged there, in the persistent VM (started
# for the test, and stopped at its end, if none is up), then three debug sessions: a minute or two.
#
# What it doesn't cover: VS Code itself, whose C/C++ extension (TypeScript) passes the configuration
# to this adapter; the adapter is the part that decides whether a session stops.
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
qnx_mac="$root/bin/qnx-mac"
out="$root/build/tests/vscode-core"
failures=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}
has_line() {  # Usage: has_line <name> <extended regular expression for a whole line> <file>
  if grep -qxE -- "$2" "$3"; then
    echo "ok: $1"
  else
    echo "FAIL: $1: no line matching [$2] in $3:"
    sed 's/^/    /' "$3" | tail -30
    failures=$((failures + 1))
  fi
}

adapter="${QNX_MAC_TEST_CPPTOOLS:-}"
if [[ -z "$adapter" ]]; then
  for candidate in "$HOME"/.vscode/extensions/ms-vscode.cpptools-*/debugAdapters/bin/OpenDebugAD7; do
    [[ ! -x "$candidate" ]] || adapter="$candidate"
  done
fi
if [[ -z "$adapter" || ! -x "$adapter" ]]; then
  echo "vscode-core: skipped (the Microsoft C/C++ extension isn't installed: no ~/.vscode/extensions/ms-vscode.cpptools-*/debugAdapters/bin/OpenDebugAD7)"
  exit 0
fi
echo "vscode-core: the adapter is $adapter"

lacks_line() {  # Usage: lacks_line <name> <extended regular expression> <file>
  if grep -qE -- "$2" "$3"; then
    echo "FAIL: $1: a line matching [$2] in $3:"
    grep -E -- "$2" "$3" | sed 's/^/    /' | head -5
    failures=$((failures + 1))
  else
    echo "ok: $1"
  fi
}

# Tests never write to the person's core store: a crash here is kept in a store of this test's own,
# and the person's is checked to be unchanged at the end.
user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null)"
rm -rf "$out"
mkdir -p "$out/a project"
export QNX_MAC_CORE_STORE="$out/cores"
project="$out/a project"

# The persistent VM, for the program debugged on QNX: the one running, or one started for this test.
vm_state="$("$qnx_mac" vm status --json 2>/dev/null)"
if [[ "$vm_state" != *'"state":"running"'* ]]; then
  trap '"$qnx_mac" vm stop >/dev/null 2>&1' EXIT
  "$qnx_mac" vm start >"$out/vm.out" 2>&1 || { echo "vscode-core: couldn't start the persistent VM:"; tail -5 "$out/vm.out"; exit 1; }
fi

# The crash, kept by run.
cp "$root/tests/debug/crash.c" "$project/crash.c"
(cd "$project" && "$root/bin/qnx-clang" -g -O0 -o crash crash.c) || { echo "vscode-core: couldn't build the program"; exit 1; }
(cd "$project" && "$qnx_mac" run --json ./crash) >"$out/run.json" 2>"$out/run.err"
check "the crash: SIGSEGV" 139 "$?"
id="$(perl -MJSON::PP -e 'local $/; my $c = JSON::PP->new->decode(<STDIN>)->{core}; print ref $c && defined $c->{id} ? $c->{id} : ""' <"$out/run.json")"
check "the crash: its core is kept" yes "$([[ -n "$id" && -f "$QNX_MAC_CORE_STORE/$id/core" ]] && echo yes || echo "no: $(cat "$out/run.json")")"

# The project's launch.json, as qnx-mac editor --vscode writes it.
(cd "$project" && "$qnx_mac" editor --vscode) >"$out/editor.out" 2>&1
check "editor --vscode writes launch.json" yes "$([[ -f "$project/.vscode/launch.json" ]] && echo yes || echo no)"

# The configuration as VS Code passes it to the adapter: comments gone, ${workspaceFolder} and the
# prompts' answers in place. Usage: resolve <configuration> <program answer> <core answer> <file>
resolve() {
  perl -MJSON::PP -e '
    my ($name, $file, $folder, @answers) = @ARGV;
    my %input = map { split /=/, $_, 2 } @answers;
    open(my $f, "<", $file) or die "$file: $!\n";
    my $text = do { local $/; <$f> };
    $text =~ s{^\s*//.*$}{}mg;
    my ($c) = grep { $_->{name} eq $name } @{ JSON::PP->new->decode($text)->{configurations} } or die "no $name\n";
    my $walk;
    $walk = sub {
      my ($v) = @_;
      return { map { ($_ => $walk->($v->{$_})) } keys %$v } if ref $v eq "HASH";
      return [ map { $walk->($_) } @$v ] if ref $v eq "ARRAY";
      return $v if ref $v || !defined $v;
      $v =~ s/\$\{workspaceFolder\}/$folder/g;
      $v =~ s/\$\{input:(\w+)\}/$input{$1}/g;
      return $v;
    };
    print JSON::PP->new->canonical->pretty->encode($walk->($c));
  ' "$1" "$project/.vscode/launch.json" "$project" qnxProgram="$2" qnxCore="$3" >"$4"
}

# This home's debug containers only (their label): another home's sessions may run meanwhile.
containers() { docker ps -q --filter name=qnx-mac-debug --filter "label=qnx-mac.home=$(cd "${QNX_MAC_HOME:-$HOME/.qnx-mac}" && pwd -P)" 2>/dev/null | sort; }
# This test's adapters only: the processes named OpenDebugAD7 whose working directory is the project's,
# where the test starts each one (an adapter that one of them started would keep that directory too).
# Another worker's adapters may run meanwhile, elsewhere.
project_real="$(cd "$project" && pwd -P)"
adapters() {
  lsof -a -d cwd -c OpenDebugAD7 -Fpn 2>/dev/null |
    perl -ne 'BEGIN { $dir = shift } $pid = $1 if /^p(\d+)$/; print "$pid\n" if /^n(.*)$/ && $1 eq $dir' "$project_real" | sort
}
# The filter itself, with stand-ins named OpenDebugAD7 (a program that sleeps; a copy of macOS's own
# sleep is killed when it starts): one in another directory, as another worker's adapter is, isn't
# counted, and one in the project's is.
mkdir -p "$out/stand-in/elsewhere"
printf '#include <stdlib.h>\n#include <unistd.h>\nint main(int argc, char **argv) { sleep(atoi(argv[1])); return 0; }\n' |
  cc -x c - -o "$out/stand-in/OpenDebugAD7" 2>"$out/stand-in/cc.err"
if [[ -x "$out/stand-in/OpenDebugAD7" ]]; then
  (cd "$out/stand-in/elsewhere" && exec "$out/stand-in/OpenDebugAD7" 30) &
  elsewhere_pid=$!
  (cd "$project" && exec "$out/stand-in/OpenDebugAD7" 30) &
  project_pid=$!
  for _ in $(seq 1 50); do
    counted="$(lsof -a -d cwd -c OpenDebugAD7 -Fp 2>/dev/null)"
    [[ "$counted" == *"p$elsewhere_pid"* && "$counted" == *"p$project_pid"* ]] && break
    sleep 0.1
  done
  counted="$(adapters)"
  kill "$elsewhere_pid" "$project_pid" 2>/dev/null
  wait "$elsewhere_pid" "$project_pid" 2>/dev/null
  check "the adapters counted: not one in another directory" no "$([[ $'\n'"$counted"$'\n' == *$'\n'"$elsewhere_pid"$'\n'* ]] && echo yes || echo no)"
  check "the adapters counted: one in the project's directory" yes "$([[ $'\n'"$counted"$'\n' == *$'\n'"$project_pid"$'\n'* ]] && echo yes || echo no)"
else
  echo "FAIL: couldn't build a stand-in adapter with cc: $(cat "$out/stand-in/cc.err")"
  failures=$((failures + 1))
fi
before_containers="$(containers)" before_adapters="$(adapters)"

# A session as VS Code runs it. Usage: session <name> <core answer> [<configuration>]; leaves
# $out/<name>.out (what a person would see) and $out/<name>.transcript (every message).
session() {
  resolve "${3:-QNX: open a core file}" crash "$2" "$out/$1.json"
  (cd "$project" && perl "$root/tests/vscode-dap.pl" "$adapter" "$out/$1.json" "$out/$1.transcript" 120) >"$out/$1.out" 2>&1
  echo "--- $1: the adapter's events"
  grep -E '^(launched|event |no |thread |frame |variable |disconnect|failed )' "$out/$1.out" | sed 's/^/  /'
}

session latest latest
has_line "latest: the adapter reports the program stopped" 'event stopped reason=[a-z]+ thread=[0-9]+' "$out/latest.out"
has_line "latest: threads lists the thread" 'thread [0-9]+ .*' "$out/latest.out"
has_line "latest: the crash's frame" "frame 0 depth $project/crash.c:9" "$out/latest.out"
has_line "latest: main at the crash's line, with its source" "frame [0-9]+ main $project/crash.c:18" "$out/latest.out"
has_line "latest: main's variables: local" 'variable main local=7' "$out/latest.out"
has_line "latest: main's variables: nowhere" 'variable main nowhere=0x0' "$out/latest.out"
has_line "latest: disconnect" 'disconnect ok' "$out/latest.out"
lacks_line "latest: no error from the adapter in the Debug Console" '^output .*(ERROR|Exception while processing)' "$out/latest.out"

# By the start of the core's id, as qnx-mac core list shows it.
session prefix "${id:0:12}"
has_line "an id's start: the adapter reports the program stopped" 'event stopped reason=[a-z]+ thread=[0-9]+' "$out/prefix.out"
has_line "an id's start: main at the crash's line" "frame [0-9]+ main $project/crash.c:18" "$out/prefix.out"
has_line "an id's start: disconnect" 'disconnect ok' "$out/prefix.out"
lacks_line "an id's start: no error from the adapter in the Debug Console" '^output .*(ERROR|Exception while processing)' "$out/prefix.out"

# The same program debugged on QNX, from the start: GDB starts it, and it stops at the crash. GDB
# reports the program's thread group as started twice there; the adapter, which keeps one entry per
# group, printed "An item with the same key has already been added. Key: i1" at each start.
session program unused "QNX: debug a program"
has_line "debug a program: the adapter reports the crash" 'event stopped reason=exception thread=[0-9]+' "$out/program.out"
has_line "debug a program: the crash's frame" "frame 0 depth $project/crash.c:9" "$out/program.out"
has_line "debug a program: main at the crash's line" "frame [0-9]+ main $project/crash.c:18" "$out/program.out"
has_line "debug a program: main's variables: local" 'variable main local=7' "$out/program.out"
has_line "debug a program: disconnect" 'disconnect ok' "$out/program.out"
lacks_line "debug a program: no error from the adapter in the Debug Console" '^output .*(ERROR|Exception while processing)' "$out/program.out"

# Nothing is left: the adapter, qnx-gdb and qnx-mac debug, and GDB's container.
sleep 2
check "nothing left: no process" "" "$(pgrep -f "$out" | tr '\n' ' ')"
check "nothing left: no adapter" "$before_adapters" "$(adapters)"
check "nothing left: no debug container" "$before_containers" "$(containers)"

check "the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null)"

if [[ $failures -gt 0 ]]; then
  echo "vscode-core: $failures FAILED"
  exit 1
fi
echo "vscode-core: PASS"
