#!/bin/bash
# Host-only tests for bin/qnx-mac. setup and container run against tests/fake-docker, so no
# container runtime, SDP or myQNX login is needed. The build cases use the real compiler drivers,
# so they need Homebrew LLVM and the copied target files.
# Usage: tests/cli.sh [path/to/qnx-mac]. Exits 0 when every case passes.
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT
# The person's own core store isn't this test's: its scratch QNX_MAC_HOME holds one.
unset QNX_MAC_CORE_STORE

root="$(cd "$(dirname "$0")/.." && pwd)"
qnx_mac="${1:-$root/bin/qnx-mac}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
out=/dev/null

# verdict <name>: the case passed if the previous command succeeded. A failure shows the end of $out.
verdict() {
  if [[ $? == 0 ]]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s\n' "$1"
    tail -15 "$out" | sed 's/^/       /'
    failures=$((failures + 1))
  fi
}
is_json() { python3 -c 'import json, sys; json.load(sys.stdin)' <"$out" 2>/dev/null; }
json_field() { python3 -c 'import json, sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1" <"$out"; }

# ---------------------------------------------------------------------------------- setup, container

fakebin="$work/fakebin"
mkdir -p "$fakebin"
ln -s "$root/tests/fake-docker" "$fakebin/docker"

# run_setup <case> [VAR=value...] -- [setup options...]: runs qnx-mac setup in a terminal (setup reads
# the login from /dev/tty) with its own $HOME, holding an installer in ~/Downloads, and fake docker.
# The login typed is me@example.com and "  pw x ". With FAKE_INSTALL=wait it also types Ctrl-C once
# the installer is running. Sets $case, $out (the output) and $status.
run_setup() {
  case="$work/$1"
  shift
  local vars=()
  while [[ "$1" != -- ]]; do
    vars+=("$1")
    shift
  done
  shift
  # A case whose directory was prepared beforehand brings its own ~/Downloads.
  if [[ ! -d "$case" ]]; then
    mkdir -p "$case/home/Downloads"
    echo installer >"$case/home/Downloads/qnx-setup-2.0.4-linux.run"
  fi
  mkdir -p "$case/fake"
  out="$case/out"
  local ctrl_c=false
  [[ " ${vars[*]-} " == *" FAKE_INSTALL=wait "* ]] && ctrl_c=true
  {
    sleep 0.5
    printf 'me@example.com\n'
    sleep 0.3
    printf '  pw x \n'
    if [[ "$ctrl_c" == true ]]; then
      while [[ ! -e "$case/fake/stdin" && ! -e "$case/done" ]]; do sleep 0.1; done
      sleep 0.3
      printf '\003'
    fi
    while [[ ! -e "$case/done" ]]; do sleep 0.1; done
  } | (
    cd "$case" &&
      env HOME="$case/home" PATH="$fakebin:$PATH" FAKE_DIR="$case/fake" QNX_MAC_HOME="$case/home/.qnx-mac" \
        QNX_MAC_SYSROOT="$case/home/.qnx-mac/qnx800" \
        ${vars[@]+"${vars[@]}"} script -q /dev/null "$qnx_mac" setup "$@" >"$out.raw" 2>&1
    echo $? >"$case/status"
    touch "$case/done"
  )
  tr -d '\r' <"$out.raw" >"$out"
  status="$(cat "$case/status")"
}
calls() { cat "$case/fake/calls" 2>/dev/null; }

run_setup docker-failure FAKE_TEST=125 --
[[ $status != 0 ]] && grep -q "couldn't check volume" "$out" && ! grep -q install-sdp.sh <<<"$(calls)"
verdict "setup stops when docker fails while checking for the SDP"

run_setup fresh FAKE_TEST=1 --
[[ $status == 0 ]] && grep -q 'QNX_MODE=full.*install-sdp.sh' <<<"$(calls)" && ! grep -q '^docker volume create' <<<"$(calls)"
verdict "setup installs when the SDP isn't installed"
[[ "$(cat "$case/fake/stdin")" == "me@example.com"$'\n'"  pw x " ]]
verdict "the login reaches the installer unchanged, spaces included"
[[ "$(stat -f %Lp "$case/home/.qnx-mac/logs/setup.log")" == 600 ]]
verdict "setup.log is readable only by its owner"

# A volume setup makes carries qnx-mac's label, made before any container could make it without.
# (Fake docker's volume stays missing after it is made, so setup's closing doctor fails: not checked.)
run_setup fresh-volume FAKE_TEST=1 FAKE_VOLUME=0 --
created="$(grep -n '^docker volume create --label qnx-mac.sdp=1 qnx-mac-sdp$' <<<"$(calls)" | cut -d: -f1)"
first_run="$(grep -n '^docker run' <<<"$(calls)" | head -1 | cut -d: -f1)"
[[ -n "$created" && -n "$first_run" && $created -lt $first_run ]]
verdict "setup creates the SDP's volume with the qnx-mac.sdp label, before running a container"

run_setup installed -- --installer "$work/installed/home/Downloads/qnx-setup-2.0.4-linux.run"
[[ $status == 0 ]] && ! grep -q 'myQNX email' "$out" && ! grep -q install-sdp.sh <<<"$(calls)" &&
  grep -q "installed, so --installer isn't used" "$out" && grep -q sync-target.sh <<<"$(calls)"
verdict "with the SDP installed, setup only copies the target files and says --installer isn't used"

run_setup installed-package -- --package com.example.one --package com.example.two
[[ $status == 0 ]] && grep -q 'QNX_MODE=packages -e QNX_PACKAGES=com.example.one,com.example.two ' <<<"$(calls)"
verdict "with the SDP installed, --package installs only the packages given"

run_setup fresh-package FAKE_TEST=1 -- --package com.example.extra
grep -q 'QNX_PACKAGES=com.qnx.qnx800.target.qemuvirt,.*,com.example.extra ' <<<"$(calls)"
verdict "--package on a fresh install adds to the QEMU packages"

mkdir -p "$work/empty-download/home/Downloads"
echo installer >"$work/empty-download/home/Downloads/qnx-setup-2.0.4-linux.run"
touch -t 202001010000 "$work/empty-download/home/Downloads/qnx-setup-2.0.4-linux.run"
: >"$work/empty-download/home/Downloads/qnx-setup-2.0.6-linux.run"
run_setup empty-download FAKE_TEST=1 --
grep -q 'with qnx-setup-2.0.4-linux.run' "$out"
verdict "an empty download isn't taken for the installer"

run_setup interrupted FAKE_TEST=1 FAKE_INSTALL=wait --
[[ $status == 130 ]] && grep -q '^docker kill qnx-mac-setup-' <<<"$(calls)"
verdict "Ctrl-C during the install stops the installer container"

# The fake sync writes empty target files: a QNX_MAC_SYSROOT the test was started with (the person's
# own) is never the one a case writes to.
mkdir -p "$work/ambient/gcc"
echo kept >"$work/ambient/gcc/crtbegin.o"
QNX_MAC_SYSROOT="$work/ambient" run_setup ambient -- --sync-only
[[ $status == 0 && "$(cat "$work/ambient/gcc/crtbegin.o")" == kept && -f "$case/home/.qnx-mac/qnx800/gcc/crtbegin.o" ]]
verdict "setup's cases never write to the QNX_MAC_SYSROOT the test was started with"

run_setup relative QNX_MAC_SYSROOT=rel/sys --
[[ $status == 0 && -f "$case/rel/sys/gcc/crtbegin.o" ]]
verdict "a relative QNX_MAC_SYSROOT is mounted as a directory"

run_setup colon "QNX_MAC_SYSROOT=$work/colon/a:b" FAKE_TEST=1 -- --installer "$work/colon/home/Downloads/qnx-setup-2.0.4-linux.run"
[[ $status == 0 && -f "$case/a:b/gcc/crtbegin.o" ]] && grep -q 'install-sdp.sh' <<<"$(calls)"
verdict "paths containing ':' are mounted"

# The tools image's label: the Dockerfile's and the build arguments' hash, which doctor compares.
context="$({ printf 'HOST_UID=%s HOST_GID=%s\n' "$(id -u)" "$(id -g)"; cat "$root/container/Dockerfile"; } | shasum -a 256 | cut -d' ' -f1)"
# (Fake docker's image stays missing after its build, so setup's closing doctor fails: not checked.)
run_setup unbuilt FAKE_IMAGE=0 -- --sync-only
grep -q -- "^docker build .*--label qnx-mac.context=$context -t qnx-mac-tools:8.0 " <<<"$(calls)"
verdict "setup builds the tools image labelled with its Dockerfile's hash"
run_setup labelled "FAKE_IMAGE_LABEL=$context" -- --sync-only
[[ $status == 0 ]] && ! grep -q '^docker build' <<<"$(calls)"
verdict "setup --sync-only keeps an image labelled with this Dockerfile's hash"
run_setup relabel FAKE_IMAGE_LABEL=0123 -- --sync-only
[[ $status == 0 ]] && grep -q -- "^docker build .*--label qnx-mac.context=$context " <<<"$(calls)" &&
  grep -q 'Rebuilding the tools image' "$out"
verdict "setup --sync-only rebuilds an image labelled with another Dockerfile's hash"

run_setup missing-installer -- --installer /nonexistent/qnx-setup.run --package com.example.extra
[[ $status != 0 ]] && grep -q 'installer not found' "$out" && ! grep -q 'myQNX email' "$out"
verdict "a missing --installer file is reported before the login prompt"

mkdir -p "$work/no-installer/home/Downloads"
run_setup no-installer FAKE_IMAGE=0 FAKE_VOLUME=0 --
[[ $status != 0 ]] && grep -q 'no QNX Software Center installer' "$out" && ! grep -q '^docker build' <<<"$(calls)"
verdict "a missing installer is reported before the image is built"

run_setup no-value -- --installer
[[ $status != 0 ]] && grep -q '^qnx-mac: --installer needs a file' "$out"
verdict "an option without its value gets a clear error"

# The container gets a copy of the installer, in a directory of setup's own, never the file: one
# downloaded again under the same name is a new file, and a container runtime can mount the removed
# one in its place. The copy goes however setup ends.
for ending in done:0 failed:1 interrupted:wait; do
  run_setup "installer-copy-${ending%%:*}" FAKE_TEST=1 "FAKE_INSTALL=${ending#*:}" --
  mounted="$(head -1 "$case/fake/installer" 2>/dev/null)"
  [[ "$mounted" == "$case/home/.qnx-mac/setup."*/installer.run && "$(sed -n 2p "$case/fake/installer")" == installer ]]
  verdict "setup, ${ending%%:*}: the container gets a copy of the installer in a directory of setup's own"
  [[ -z "$(find "$case/home/.qnx-mac" -maxdepth 1 -name 'setup.*')" ]]
  verdict "setup, ${ending%%:*}: the copy is removed"
done

run_setup sync-package -- --sync-only --package com.example.extra
[[ $status != 0 ]] && ! grep -q sync-target.sh <<<"$(calls)"
verdict "--sync-only with --package is rejected"

# container: the fake prints each argument the command would get, in brackets.
case="$work/container"
out="$case/out"
mkdir -p "$case/fake" "$case/dir with:colon"
# shellcheck disable=SC2016  # a literal $x
(cd "$case/dir with:colon" && PATH="$fakebin:$PATH" FAKE_DIR="$case/fake" "$qnx_mac" container qcc 'a b' '' '$x' >"$out" 2>&1)
# shellcheck disable=SC2016  # a literal $x
[[ "$(cat "$out")" == "[qcc]"$'\n'"[a b]"$'\n'"[]"$'\n''[$x]' ]]
verdict "container passes arguments unchanged, from a directory containing ':'"
mkdir -p "$case/no-image"
(PATH="$fakebin:$PATH" FAKE_DIR="$case/no-image" FAKE_IMAGE=0 "$qnx_mac" container qcc >"$out" 2>&1)
grep -q 'qnx-mac setup' "$out" && ! grep -q '^docker run' "$case/no-image/calls"
verdict "container without the tools image says to run setup"

# --------------------------------------------------------------------------------------------- build

if [[ -d "${QNX_MAC_SYSROOT:-$HOME/.qnx-mac/qnx800}/target" ]]; then
  cd "$work" || exit 1
  printf 'int main(void) { return 0; }\n' >ok.c
  printf 'int main(void) { return x; }\n' >err.c
  printf '#include <vector>\nint main() { std::vector<int> v{1}; return v.size() - 1; }\n' >vec.txt
  out="$work/build.out"

  "$qnx_mac" build ok.c -o stale >/dev/null && mv stale a.out && touch -t 202001010000 a.out
  "$qnx_mac" build -c ok.c >"$out" 2>&1
  [[ -f ok.o ]] && ! grep -q a.out "$out"
  verdict "build -c doesn't describe an old a.out"

  "$qnx_mac" build --json -c ok.c >"$out" 2>&1
  is_json && [[ "$(json_field output)" == None ]]
  verdict "build --json -c gives valid JSON with no output file"

  "$qnx_mac" build --json --version >"$out" 2>&1
  is_json && grep -q 'clang version' <<<"$(json_field diagnostics)" && [[ "$(json_field output)" == None ]]
  verdict "build --json --version captures the compiler's output and ignores the old a.out"

  "$qnx_mac" build ok.c -oattached >"$out" 2>&1
  grep -q '^built attached in' "$out"
  verdict "build -ofile describes that file"

  for flag in -S -E -M; do
    "$qnx_mac" build --json "$flag" ok.c -o "ok$flag.txt" >"$out" 2>&1
    code=$?
    [[ $code == 0 ]] && is_json && [[ "$(json_field ok)" == True && "$(json_field output)" == "ok$flag.txt" ]]
    verdict "build --json $flag -o file gives valid JSON and succeeds"
  done

  "$qnx_mac" build --json -fcolor-diagnostics err.c -o err >"$out" 2>&1
  code=$?
  [[ $code == 1 ]] && is_json && [[ "$(json_field exit_code)" == 1 ]]
  verdict "build --json with a colored compile error gives valid JSON and fails"

  "$qnx_mac" build -x c++ vec.txt -o vec >"$out" 2>&1
  grep -q '^built vec in' "$out"
  verdict "build -x c++ uses qnx-clang++"
  "$qnx_mac" build -xc++ vec.txt -o vec2 >"$out" 2>&1
  grep -q '^built vec2 in' "$out"
  verdict "build -xc++ uses qnx-clang++"
else
  echo "skip build cases: no target files (run qnx-mac setup --sync-only)"
fi

# --------------------------------------------------------------------------------------------- core

# A core store made by hand: two cores of prog kept by runs, one pulled from QNX without its binary.
corehome="$work/core home"
# make_core <id> <created epoch> <program or ""> [<signal>]
make_core() {
  local dir="$corehome/cores/$1" program="$3"
  mkdir -p "$dir"
  printf 'core of %s\n' "$1" > "$dir/core"
  local copy=null
  if [[ -n "$program" ]]; then
    mkdir -p "$dir/program"
    echo binary > "$dir/program/prog"
    echo library > "$dir/program/libx.so"
    copy="\"$dir/program/prog\""
  fi
  printf '{"id":"%s","created":"2026-11-12T10:00:0%s-0500","created_epoch":%s,"program":%s,"name":"%s","program_copy":%s,"files":[],"file_copies":%s,"args":["a"],"signal":"%s","exit_code":139,"pid":%s,"vm":"persistent","qnx_path":"/data/var/dumper/prog.core","bytes":%s,"build_id":null}\n' \
    "$1" "${2: -1}" "$2" "$([[ -n "$program" ]] && echo "\"$program\"" || echo null)" "${1%%-*}" "$copy" \
    "$([[ -n "$program" ]] && echo "[\"$dir/program/libx.so\"]" || echo '[]')" "${4:-SIGSEGV}" "${1##*-}" \
    "$(wc -c < "$dir/core" | tr -d ' ')" > "$dir/info.json"
}
make_core prog-20261112-100001-11 1794500001 /work/prog
make_core prog-20261112-100002-22 1794500002 /work/prog SIGABRT
make_core other-20261112-100003-33 1794500003 ""
core() { QNX_MAC_HOME="$corehome" "$qnx_mac" core "$@"; }

out="$work/core.out"
core list --json >"$out" 2>&1
is_json && [[ "$(python3 -c 'import json,sys; print(" ".join(c["id"] for c in json.load(sys.stdin)["cores"]))' <"$out")" == \
  "other-20261112-100003-33 prog-20261112-100002-22 prog-20261112-100001-11" ]]
verdict "core list --json: newest first"
python3 -c 'import json,sys; c = json.load(sys.stdin)["cores"]; assert [x["has_binary"] for x in c] == [False, True, True]; assert c[1]["binary"].endswith("/program/prog"); assert c[1]["files"][0].endswith("/libx.so"); assert c[0]["binary"] is None; assert c[2]["core"].endswith("/prog-20261112-100001-11/core")' <"$out"
verdict "core list --json: the kept binaries and files"
core list >"$out" 2>&1
[[ "$(sed -n 1p "$out")" == ID* && "$(grep -c '^prog-20261112-10000[12]' "$out")" == 2 ]] && grep -q 'other (pulled from QNX)' "$out" && grep -q '^3 core files' "$out"
verdict "core list: a table"
core export prog-20261112-100002 "$work/export" >"$out" 2>"$work/core.err"
[[ -f "$work/export/prog-20261112-100002-22/core" && -f "$work/export/prog-20261112-100002-22/info.json" &&
  -f "$work/export/prog-20261112-100002-22/program/prog" && "$(cat "$out")" == "$work/export/prog-20261112-100002-22" ]]
verdict "core export: an abbreviated id, with its binaries and info.json"
[[ "$(stat -f %Lp "$work/export/prog-20261112-100002-22/core")" == "$(stat -f %Lp "$corehome/cores/prog-20261112-100002-22/core")" ]]
verdict "core export: the core keeps its mode"
core export prog-20261112-100002 "$work/export" >"$out" 2>&1
[[ $? == 1 ]] && grep -q 'exists already' "$out"
verdict "core export: an existing copy is refused"
core export latest "$work/export" >"$out" 2>&1
[[ -f "$work/export/other-20261112-100003-33/core" ]]
verdict "core export latest: the newest"
core rm prog-2026 >"$out" 2>&1
[[ $? == 1 ]] && grep -q 'ambiguous core id prog-2026: it starts prog-20261112-100002-22, prog-20261112-100001-11' "$out" &&
  [[ -d "$corehome/cores/prog-20261112-100001-11" ]]
verdict "core rm: an ambiguous prefix is refused, and nothing removed"
core rm --json nosuch >"$out" 2>&1
[[ $? == 1 ]] && is_json && [[ "$(json_field ok)" == False ]] && grep -q 'no kept core file has the id nosuch' "$out"
verdict "core rm: an unknown id: exit 1, JSON"
core rm prog-20261112-100001-11 nosuch >"$out" 2>&1
[[ $? == 1 && -d "$corehome/cores/prog-20261112-100001-11" ]]
verdict "core rm: every id is checked before any is removed"
core debug other >"$out" 2>&1
[[ $? == 1 ]] && grep -q "was pulled from QNX, so the binary that crashed wasn't kept" "$out"
verdict "core debug: a core without its binary needs a program"
core show --json --max-frames 0 latest >"$out" 2>&1
[[ $? == 1 ]] && is_json && grep -q 'max-frames needs a whole number from 1 to 200' "$out"
verdict "core show: --max-frames out of range"
core rm --json prog-20261112-100001 >"$out" 2>&1
is_json && [[ "$(python3 -c 'import json,sys; print(json.load(sys.stdin)["removed"])' <"$out")" == "['prog-20261112-100001-11']" &&
  ! -e "$corehome/cores/prog-20261112-100001-11" ]]
verdict "core rm: a unique prefix"
# core show reads GDB/MI from qnx-mac debug --interpreter mi2: here a stand-in for qnx-mac that answers
# as GDB did for a real core (two threads, the first one crashed), so the reading of MI is checked on
# the Mac. The helper is called directly, with the stand-in in place of bin/qnx-mac.
make_core prog-20261112-100004-44 1794500004 /work/prog
cat > "$work/fake-qnx-mac" <<'EOF'
#!/usr/bin/perl
# Usage: fake-qnx-mac debug --interpreter mi2 [--force] --core <core> [--file <f>]... <program>
$| = 1;
open(my $log, '>', "$ENV{FAKE_SHOW_LOG}") or die;
print $log join("\0", @ARGV), "\n";
print STDERR "qnx-mac: warning: QNX's libc.so.6 in the core differ from the Mac's copies\n";
if (defined $ENV{QNX_MAC_DEBUG_CORE_CHECK_FILE}) { open(my $c, '>', $ENV{QNX_MAC_DEBUG_CORE_CHECK_FILE}); print $c "match\n" }
print qq(=thread-group-added,id="i1"\n~"Core was generated by `/tmp/qnx-mac-0123/prog a'.\\n"\n);
print qq(~"Program terminated with signal SIGSEGV, Segmentation fault.\\n"\n~"warning: exec file is newer than core file.\\n"\n(gdb) \n);
while (my $line = <STDIN>) {
    if ($line =~ /^-thread-info/) {
        print qq(^done,threads=[{id="1",target-id="Thread 1",frame={level="0",func="SignalKill"},state="stopped"},{id="2",target-id="Thread 2",name="worker \\"w\\"",state="stopped"}],current-thread-id="1"\n(gdb) \n);
    } elsif ($line =~ /^-stack-list-frames --thread 1 / && $ENV{FAKE_SHOW_STRIPPED}) {
        print qq(^done,stack=[frame={level="0",addr="0x0000004989edc288",func="??"},frame={level="1",addr="0x0000002e428ce8a0",func="??"}]\n(gdb) \n);
    } elsif ($line =~ /^-stack-list-frames --thread 1 / && $ENV{FAKE_SHOW_TRAP}) {
        my $check = $ENV{FAKE_SHOW_TRAP} eq 'shift' ? 'Shift exponent is too large for the type' : 'Array index out of bounds';
        print qq(^done,stack=[frame={level="0",addr="0x0000002e428ce8a0",func="__clang_trap_msg\$Undefined Behavior Sanitizer\$$check",file="ubcheck.c",fullname="/w/ubcheck.c",line="22",arch="aarch64"},frame={level="1",addr="0x0000002e428ce8a0",func="main",file="ubcheck.c",fullname="/w/ubcheck.c",line="22",arch="aarch64"}]\n(gdb) \n);
    } elsif ($line =~ /^-stack-list-frames --thread 1 /) {
        print qq(^done,stack=[frame={level="0",addr="0x0000004989edc288",func="SignalKill",file="/builds/lib/c/SignalKill.S",fullname="/builds/lib/c/SignalKill.S",line="7",arch="aarch64"},frame={level="1",addr="0x0000002e428ce8a0",func="main",file="tests/debug/threads.cpp",fullname="/w/tests/debug/threads.cpp",line="49",arch="aarch64"}]\n(gdb) \n);
    } elsif ($line =~ /^-stack-list-frames --thread 2 0 (\d+)/) {
        my $n = $1 + 1;
        print '^done,stack=[' . join(',', map { qq(frame={level="$_",addr="0x10",func="f$_",from="/proc/boot/libc.so.6"}) } 0 .. $n - 1) . "]\n(gdb) \n";
    } elsif ($line =~ /^-stack-list-arguments --thread 1 /) {
        print qq(^done,stack-args=[frame={level="0",args=[]},frame={level="1",args=[{name="argc",type="int",value="2"},{name="argv",type="char **",value="0x486fa22bf8"}]}]\n(gdb) \n);
    } elsif ($line =~ /^-stack-list-arguments/) {
        print qq(^done,stack-args=[]\n(gdb) \n);
    } elsif ($line =~ /^-gdb-exit/) {
        print "^exit\n";
        exit 0;
    }
}
EOF
chmod +x "$work/fake-qnx-mac"
show() { FAKE_SHOW_LOG="$work/show.args" QNX_MAC_HOME="$corehome" perl "$root/libexec/qnx-mac/core-store.pl" show "$corehome/cores" "$@"; }
show 1 3 "$work/fake-qnx-mac" prog-20261112-100004 >"$out" 2>"$work/core.err"
is_json && python3 - "$out" <<'EOF'
import json, sys
r = json.load(open(sys.argv[1]))
assert r["ok"] and r["id"] == "prog-20261112-100004-44", r
assert r["signal"] == "SIGSEGV" and r["faulting_thread"] == 1 and r["build_id_match"] is True, r
assert r["qnx_command"] == "/tmp/qnx-mac-0123/prog a" and r["args"] == ["a"] and r["pid"] == 44, r
t1, t2 = r["threads"]
assert [f["function"] for f in t1["frames"]] == ["SignalKill", "main"] and t1["more_frames"] is False, t1
assert t1["frames"][1] == {"level": 1, "function": "main", "file": "tests/debug/threads.cpp", "line": 49, "address": "0x0000002e428ce8a0", "library": None}, t1
assert t2["name"] == 'worker "w"' and len(t2["frames"]) == 3 and t2["more_frames"] is True and t2["frames"][0]["library"] == "/proc/boot/libc.so.6", t2
assert r["warnings"] == ["QNX's libc.so.6 in the core differ from the Mac's copies", "warning: exec file is newer than core file."], r["warnings"]
assert r["binary"].endswith("/prog-20261112-100004-44/program/prog") and r["program"] == "/work/prog", r
assert t1["ubsan_check"] is None and t2["ubsan_check"] is None, r
EOF
verdict "core show --json: threads, frames, the faulting thread, warnings, from GDB/MI"
# A UBSan check built with -fsanitize-trap: the thread that trapped names it.
FAKE_SHOW_TRAP=1 show 1 3 "$work/fake-qnx-mac" latest >"$out" 2>"$work/core.err"
is_json && python3 - "$out" <<'EOF'
import json, sys
t1, t2 = json.load(open(sys.argv[1]))["threads"]
assert t1["ubsan_check"] == "Array index out of bounds" and t2["ubsan_check"] is None, (t1, t2)
EOF
verdict "core show --json: a UBSan trap's check, on its thread"
FAKE_SHOW_TRAP=1 show 0 3 "$work/fake-qnx-mac" latest >"$out" 2>"$work/core.err" &&
  grep -q "^  UBSan's check that trapped: Array index out of bounds$" "$out"
verdict "core show: a UBSan trap's check, in the text"
# Clang gives shift-base and shift-exponent one trap, named after the exponent: named for both.
FAKE_SHOW_TRAP="shift" show 1 3 "$work/fake-qnx-mac" latest >"$out" 2>"$work/core.err"
is_json && python3 - "$out" <<'EOF'
import json, sys
t1 = json.load(open(sys.argv[1]))["threads"][0]
assert t1["ubsan_check"] == "Shift out of bounds: an exponent too large or negative, or a set bit shifted out of a signed base", t1
EOF
verdict "core show --json: a shift trap, named for both shift checks"
[[ "$(tr '\0' ' ' < "$work/show.args")" == "debug --interpreter mi2 --core $corehome/cores/prog-20261112-100004-44/core --file $corehome/cores/prog-20261112-100004-44/program/libx.so $corehome/cores/prog-20261112-100004-44/program/prog" ]]
verdict "core show: opens the kept core with the kept binary and its files"
show 0 50 "$work/fake-qnx-mac" latest >"$out" 2>"$work/core.err"
grep -q '^Thread 1 (the one that crashed):' "$out" && grep -qF '#1  0x0000002e428ce8a0 main (argc=2, argv=0x486fa22bf8) at tests/debug/threads.cpp:49' "$out" &&
  grep -q '^core prog-20261112-100004-44: /work/prog a$' "$out" && grep -q '^  warning: QNX' "$out"
verdict "core show: a readable backtrace with arguments"
printf '#!/bin/sh\necho "qnx-mac: the container runtime isn'"'"'t running: start OrbStack or Docker Desktop" >&2\nexit 126\n' > "$work/broken-qnx-mac"
chmod +x "$work/broken-qnx-mac"
show 1 50 "$work/broken-qnx-mac" latest >"$out" 2>&1
[[ $? == 126 ]] && is_json && grep -q "container runtime isn't running" "$out"
verdict "core show: qnx-mac debug's failure is the result, with 126"
# A backtrace that can't help is said to be one: a stripped binary has no function names or lines.
FAKE_SHOW_STRIPPED=1 show 1 3 "$work/fake-qnx-mac" latest >"$out" 2>"$work/core.err" &&
  grep -q "no frame has a source file and line: build the program with -g" "$out" &&
  grep -q "the frames of the thread that crashed have no function names: the binary is stripped" "$out"
verdict "core show: a stripped binary's backtrace is said to be unreadable"
show 1 3 "$work/fake-qnx-mac" latest >"$out" 2>"$work/core.err" && ! grep -q 'no frame has a source file\|no function names' "$out"
verdict "core show: a backtrace with lines gets no such warning"
# A word without a slash is an id, even when a file of that name is in the current directory (the
# program's own binary, say); a core file's path has a slash.
(cd "$work" && echo binary > prog-20261112-100004 && show 1 50 "$work/fake-qnx-mac" prog-20261112-100004) >"$out" 2>&1 &&
  is_json && [[ "$(json_field id)" == prog-20261112-100004-44 ]]
verdict "core show: a word is an id, even with a file of that name here"
rm -f "$work/prog-20261112-100004"
show 1 50 "$work/fake-qnx-mac" "$work/nosuch.core" prog >"$out" 2>&1
[[ $? == 1 ]] && grep -q 'no core file at' "$out"
verdict "core show: a path to no file says so"
core rm --all >"$out" 2>&1
core list --json >"$out" 2>&1
[[ "$(python3 -c 'import json,sys; r = json.load(sys.stdin); print(len(r["cores"]), r["bytes_total"])' <"$out")" == "0 0" ]]
verdict "core rm --all: an empty store"
core list >"$out" 2>&1
grep -q 'no core files are kept' "$out"
verdict "core list: says when there are none"
core show nosuch >"$out" 2>&1
[[ $? == 1 ]]
verdict "core show: no cores: exit 1"
core bogus >"$out" 2>&1
[[ $? == 2 ]] && grep -q 'qnx-mac core list' "$out"
verdict "core: an unknown command shows the usage"
[[ "$(stat -f %Lp "$corehome/cores")" == 700 ]]
verdict "core: the store is private"

# ------------------------------------------------------------------------------------------------ help
# -h and --help print the command's part of the usage on standard output and exit 0, running nothing:
# docker, ssh, scp, QEMU, cargo and cmake are fakes that record that they were called and fail, and
# the scratch home and working directory stay empty. setup --help above all must only print.
helpwork="$work/help"
mkdir -p "$helpwork/bin" "$helpwork/home" "$helpwork/cwd"
for tool in docker ssh scp qemu-system-aarch64 qemu-img cargo rustup cmake; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/called"\nexit 99\n' "$tool" "$helpwork" >"$helpwork/bin/$tool"
  chmod +x "$helpwork/bin/$tool"
done
# help_run <args...>: runs qnx-mac in the scratch home and directory, with the failing fakes first on
# PATH. Sets $out (standard output), $status and $helpwork/err.
help_run() {
  out="$helpwork/out"
  rm -f "$helpwork/called"
  (cd "$helpwork/cwd" && env HOME="$helpwork/home" PATH="$helpwork/bin:$PATH" \
    QNX_MAC_HOME="$helpwork/home/.qnx-mac" QNX_MAC_SYSROOT="$helpwork/home/.qnx-mac/qnx800" \
    "$qnx_mac" "$@" >"$out" 2>"$helpwork/err")
  status=$?
}
# help_ok <words> <args...>: qnx-mac <args> prints the usage of qnx-mac <words>, and only that, and
# runs nothing.
help_ok() {
  local words="$1" entries others
  shift
  help_run "$@"
  entries="$(grep '^  qnx-mac ' "$out" | cut -c3- | sed 's/   .*//')"
  others="$(printf '%s\n' "$entries" | grep -v -e "^qnx-mac $words " -e "^qnx-mac $words\$")"
  [[ $status == 0 && ! -s "$helpwork/err" && ! -e "$helpwork/called" ]] &&
    [[ "$(head -1 "$out")" == Usage: && -n "$entries" && -z "$others" ]] &&
    [[ -z "$(find "$helpwork/home" "$helpwork/cwd" -mindepth 1)" ]]
  verdict "qnx-mac $*: qnx-mac $words's usage, nothing else, nothing run"
}
for flag in --help -h; do
  for command in doctor setup build run trace log vm serial debug core coverage cargo editor mcp new \
    container env skill version uninstall; do
    help_ok "$command" "$command" "$flag"
  done
done
# Its options are shown with it.
help_run setup --help
grep -q -- '--sync-only' "$out" && grep -q -- '--installer <file>' "$out"
verdict "setup --help: with setup's options"
help_run run -h
grep -q -- '--memcheck-status <n>' "$out" && grep -q -- '--log  ' "$out"
verdict "run -h: with run's options"
# With --json, before or after it, the usage is still text.
help_ok doctor doctor --json --help
help_ok run run --json --help
help_ok run run --help --json
help_ok run run --timeout 5 --json -h
help_ok trace trace --json -h
help_ok log log --json --help
help_ok build build --json --help
help_ok "core list" core list --json --help
help_ok "vm status" vm status --json --help
help_ok "skill status" skill status --json --help
help_ok version version --json --help
help_ok version --version --help
help_ok uninstall uninstall --yes --help
help_ok new new --json -h
# A subcommand's part: what comes before -h that names a subcommand.
help_ok "vm start" vm start --help
help_ok "vm shell" vm shell -h
help_ok "vm forward" vm forward --help
help_ok "vm forward add" vm forward add 8080 --help
help_ok "vm serial" vm serial -h
help_ok "vm serial attach" vm serial attach /dev/cu.nothing --baud 9600 --help
help_ok "vm serial step" vm serial step 3 -h
help_ok "serial record" serial record /dev/cu.nothing --output x.pcapng --help
help_ok "core show" core show latest --help
help_ok "coverage report" coverage report --help
help_ok "coverage runtime" coverage runtime -h
help_ok "mcp serve" mcp serve --root /tmp --help
help_ok "mcp install" mcp install --client zed -h
help_ok "skill install" skill install --zip x.zip --help
help_ok new new cli demo --help
# An option's value isn't -h: after a value, it is.
help_ok log log --program demo --help
help_ok "vm forward add" vm forward add --host-port 8081 8080 -h
# A word that names no subcommand gives the group's.
help_ok vm vm nosuch --help
# qnx-mac help <command> [<subcommand>] is the same.
help_ok run help run
help_ok "vm serial" help vm serial
help_ok "vm serial replay" help vm serial replay
help_ok cargo help cargo
help_run help
[[ $status == 0 && "$(head -1 "$out")" == "qnx-mac: QNX 8.0 development on Apple Silicon" ]] &&
  grep -q '^  qnx-mac doctor' "$out" && grep -q '^  qnx-mac help' "$out" && grep -q '^Settings' "$out"
verdict "help: the whole usage"
# With --json too: the usage is text, as every command's --help is.
help_run help --json
[[ $status == 0 && "$(head -1 "$out")" == "qnx-mac: QNX 8.0 development on Apple Silicon" ]] &&
  grep -q '^Settings' "$out" && [[ ! -s "$helpwork/err" ]]
verdict "help --json: the whole usage, 0"
help_ok run help --json run
help_ok run help run --json
help_ok "vm serial" help --json vm serial
help_run --help
[[ $status == 0 ]] && grep -q '^  qnx-mac skill status' "$out"
verdict "--help: the whole usage"
help_run help nosuch
[[ $status == 2 ]] && grep -q 'no such command: nosuch' "$helpwork/err" && [[ ! -s "$out" ]]
verdict "help nosuch: 2, and says so"
# One that belongs to something else is passed on: to the program, the compiler, the tool, after --.
help_run run "$helpwork/nosuch" --help
[[ $status == 126 ]] && ! grep -q '^Usage:' "$out" && grep -q 'nosuch' "$helpwork/err"
verdict "run <program> --help: the program's, not run's"
help_run run -- --help
[[ $status == 126 ]] && ! grep -q '^Usage:' "$out"
verdict "run -- --help: a program named --help"
help_run debug "$helpwork/nosuch" -h
[[ $status == 126 ]] && ! grep -q '^Usage:' "$out"
verdict "debug <program> -h: the program's, not debug's"
help_run container qcc --help
[[ $status == 1 ]] && ! grep -q '^Usage:' "$out" && grep -q '^docker info' "$helpwork/called"
verdict "container qcc --help: the tool's"
help_run vm shell -- uname --help
[[ $status != 0 ]] && ! grep -q '^Usage:' "$out"
verdict "vm shell -- uname --help: the command's"
help_run build -c "$helpwork/nosuch.c" --help
[[ $status != 0 ]] && ! grep -q '^Usage:' "$out"
verdict "build <arguments> --help: the compiler's"
# -h as an option's value is that value: log --program -h filters by the name -h, as the MCP server's
# qnx_log may ask (here, with no VM, the log can't be read).
help_run log --program -h
[[ $status == 1 ]] && ! grep -q '^Usage:' "$out" && grep -q "persistent VM isn't running" "$helpwork/err"
verdict "log --program -h: -h is the program's name"
help_run log --json --buffer-set --help
[[ $status == 1 ]] && ! grep -q '^Usage:' "$out" && is_json
verdict "log --json --buffer-set --help: --help is the buffer set's name"
# value_refused <status> <message> <args...>: qnx-mac <args> exits with <status>, says <message> on
# standard error, prints no usage on standard output, and runs and writes nothing.
value_refused() {
  local want="$1" message="$2"
  shift 2
  help_run "$@"
  [[ $status == "$want" ]] && grep -qF -- "$message" "$helpwork/err" && ! grep -q '^Usage:' "$out" &&
    [[ ! -e "$helpwork/called" && -z "$(find "$helpwork/home" "$helpwork/cwd" -mindepth 1)" ]]
  verdict "qnx-mac $*: $want, $message, nothing run or written"
}
# The options shown with a short form or a choice take a value too (-n, --headers c|c++,
# --interpreter mi2|dap, --scope user|project).
value_refused 2 "--lines needs a number" log -n -h
value_refused 1 "--headers needs c or c++" editor --headers -h
value_refused 1 "--interpreter needs mi2 or dap" core debug --interpreter -h latest
value_refused 1 "--interpreter needs mi2 or dap" core debug --interpreter bogus latest
# A value checked before the command's first step: before the build of the MCP server (cargo is a
# fake that records it was called), the VM's directory, a recording's folder.
value_refused 2 "unknown scope -h: use user or project" mcp install --scope -h
value_refused 2 "unknown client -h: use claude-code" mcp install --client -h
value_refused 2 "unknown client bogus" mcp install --client bogus
value_refused 2 "unknown scope bogus" mcp install --client zed --scope bogus
value_refused 2 "--max-sessions must be a whole number from 1 to 4, not -h" mcp install --client zed --max-sessions -h
value_refused 2 "--max-runs must be a whole number from 1 to 8, not 9" mcp install --client zed --max-runs 9
value_refused 2 "--session-idle-timeout takes a duration" mcp install --client zed --session-idle-timeout 25h
value_refused 2 "--root needs a value" mcp install --client zed --root
value_refused 1 "the root $helpwork/nosuch doesn't exist" mcp install --client zed --root "$helpwork/nosuch"
value_refused 2 "unknown option for install: --bogus" mcp install --client zed --bogus
value_refused 2 "--client is required" mcp install --print
value_refused 2 "--host-port must be a port number" vm forward add --host-port -h 8080
value_refused 2 "the guest port must be a port number" vm forward add bogus
value_refused 1 "the persistent VM isn't running" vm serial attach /dev/cu.nothing --record -h
# cargo +<toolchain> --help, before any cargo command, is qnx-mac's: rustup isn't asked about the
# toolchain. After the cargo command it stays cargo's.
help_ok cargo cargo +nightly --help
help_ok cargo cargo +nightly -h
help_ok cargo cargo --json +nightly -h
help_run cargo +nightly build --help
[[ $status != 0 ]] && ! grep -q '^Usage:' "$out" && grep -q '^rustup ' "$helpwork/called"
verdict "cargo +nightly build --help: cargo's, after the toolchain is checked"
# setup refuses a value that starts with - (an option, such as -h) before any step: with the
# repository's fake docker first on PATH and standard input /dev/null, no docker call is made and
# nothing is written (setup --package -h started adding packages and read the login from /dev/tty).
setup_refused() {
  local message="$1" case="$work/setup-refused"
  shift
  rm -rf "$case"
  mkdir -p "$case/home" "$case/cwd" "$case/fake"
  out="$case/out"
  (cd "$case/cwd" && env HOME="$case/home" PATH="$fakebin:$helpwork/bin:$PATH" FAKE_DIR="$case/fake" \
    QNX_MAC_HOME="$case/home/.qnx-mac" QNX_MAC_SYSROOT="$case/home/.qnx-mac/qnx800" \
    perl -e 'alarm 20; exec @ARGV' "$qnx_mac" setup "$@" </dev/null >"$out" 2>"$case/err")
  status=$?
  [[ $status == 1 ]] && grep -qF -- "$message" "$case/err" && ! grep -q '^Usage:' "$out" &&
    [[ ! -e "$case/fake/calls" && -z "$(find "$case/home" "$case/cwd" -mindepth 1)" ]]
  verdict "setup $*: refused before any step, nothing run or written"
}
setup_refused "--package needs a package id, such as com.qnx.qnx800.target.qemuvirt, not an option: -h" --package -h
setup_refused "not an option: --help" --package --help
setup_refused "--installer needs the installer file, not an option: -h" --installer -h
setup_refused "--package takes package ids separated by commas" --package com.qnx.qnx800.a,-h
setup_refused "--package takes package ids separated by commas" --package com.qnx.qnx800.a,,b
setup_refused "--package takes package ids separated by commas" --package com.qnx.qnx800.a,
setup_refused "--package takes package ids separated by commas, with no spaces" --package "com.qnx.qnx800.a b"
setup_refused "not an option: -h" --sync-only --package -h
# Unknown options keep their statuses.
for case in "126|run --bogus" "126|trace --bogus" "126|debug --bogus" "1|doctor --bogus" "1|setup --bogus" \
  "1|editor --bogus" "2|vm bogus" "2|serial bogus" "2|mcp bogus" "2|coverage bogus" "2|log --bogus" "2|bogus"; do
  # shellcheck disable=SC2086  # split on purpose
  help_run ${case#*|}
  [[ $status == "${case%%|*}" ]] && ! grep -q '^Usage:' "$out"
  verdict "qnx-mac ${case#*|}: ${case%%|*}, as before"
done

# A test stopped with SIGINT (Ctrl-C, or kill -INT to the script alone) ends instead of carrying on
# with its next command: each script traps it.
for script in "$root"/tests/*.sh; do
  grep -qx "trap 'exit 130' INT" "$script" || echo "$script"
done >"$out"
[[ ! -s "$out" ]]
verdict "every test script ends on SIGINT"

if [[ $failures -gt 0 ]]; then
  echo "cli: $failures FAILED"
  exit 1
fi
echo "cli: PASS"
