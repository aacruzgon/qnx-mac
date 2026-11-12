#!/bin/bash
# VS Code's "QNX: open a core file" configuration, driven through the Microsoft C/C++ extension's own
# debug adapter (OpenDebugAD7) as VS Code drives it: the launch.json that qnx-mac editor --vscode
# writes, with ${workspaceFolder} and the two prompts resolved as VS Code would, then initialize,
# launch and configurationDone over the Debug Adapter Protocol (tests/vscode-dap.pl). It passes when
# the adapter reports the program stopped, its threads and stack give main at the crash's line in
# the project's source, main's variables read, and disconnecting leaves no process or container.
#
# Needs the installed SDP (a crash in qnx-mac run, then GDB in the container) and the extension: it
# is skipped without it. QNX_MAC_TEST_CPPTOOLS names the adapter, if not the newest in
# ~/.vscode/extensions. One run on QNX (a one-shot boot, or the persistent VM if one is up), then two
# debug sessions: a minute or two.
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

# Tests never write to the person's core store: a crash here is kept in a store of this test's own,
# and the person's is checked to be unchanged at the end.
user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null)"
rm -rf "$out"
mkdir -p "$out/a project"
export QNX_MAC_CORE_STORE="$out/cores"
project="$out/a project"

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
# prompts' answers in place. Usage: resolve <program answer> <core answer> <file>
resolve() {
  perl -MJSON::PP -e '
    my ($file, $name, $folder, @answers) = @ARGV;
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
  ' "$project/.vscode/launch.json" "QNX: open a core file" "$project" qnxProgram="$1" qnxCore="$2" >"$3"
}

containers() { docker ps -q --filter name=qnx-mac-debug 2>/dev/null | sort; }
adapters() { pgrep -x OpenDebugAD7 | sort; }
before_containers="$(containers)" before_adapters="$(adapters)"

# A session as VS Code runs it. Usage: session <name> <core answer>; leaves $out/<name>.out (what a
# person would see) and $out/<name>.transcript (every message).
session() {
  resolve crash "$2" "$out/$1.json"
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

# By the start of the core's id, as qnx-mac core list shows it.
session prefix "${id:0:12}"
has_line "an id's start: the adapter reports the program stopped" 'event stopped reason=[a-z]+ thread=[0-9]+' "$out/prefix.out"
has_line "an id's start: main at the crash's line" "frame [0-9]+ main $project/crash.c:18" "$out/prefix.out"
has_line "an id's start: disconnect" 'disconnect ok' "$out/prefix.out"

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
