#!/bin/bash
# Host-only tests for bin/qnx-mac. setup and container run against tests/fake-docker, so no
# container runtime, SDP or myQNX login is needed. The build cases use the real compiler drivers,
# so they need Homebrew LLVM and the copied target files.
# Usage: tests/cli.sh [path/to/qnx-mac]. Exits 0 when every case passes.
set -uo pipefail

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
        ${vars[@]+"${vars[@]}"} script -q /dev/null "$qnx_mac" setup "$@" >"$out.raw" 2>&1
    echo $? >"$case/status"
    touch "$case/done"
  )
  tr -d '\r' <"$out.raw" >"$out"
  status="$(cat "$case/status")"
}
calls() { cat "$case/fake/calls" 2>/dev/null; }

run_setup docker-failure FAKE_TEST=125 --
[[ $status != 0 ]] && grep -q "couldn't check volume" "$out" && ! calls | grep -q install-sdp.sh
verdict "setup stops when docker fails while checking for the SDP"

run_setup fresh FAKE_TEST=1 --
[[ $status == 0 ]] && calls | grep -q 'QNX_MODE=full.*install-sdp.sh'
verdict "setup installs when the SDP isn't installed"
[[ "$(cat "$case/fake/stdin")" == "me@example.com"$'\n'"  pw x " ]]
verdict "the login reaches the installer unchanged, spaces included"
[[ "$(stat -f %Lp "$case/home/.qnx-mac/logs/setup.log")" == 600 ]]
verdict "setup.log is readable only by its owner"

run_setup installed -- --installer "$work/installed/home/Downloads/qnx-setup-2.0.4-linux.run"
[[ $status == 0 ]] && ! grep -q 'myQNX email' "$out" && ! calls | grep -q install-sdp.sh &&
  grep -q "installed, so --installer isn't used" "$out" && calls | grep -q sync-target.sh
verdict "with the SDP installed, setup only copies the target files and says --installer isn't used"

run_setup installed-package -- --package com.example.one --package com.example.two
[[ $status == 0 ]] && calls | grep -q 'QNX_MODE=packages -e QNX_PACKAGES=com.example.one,com.example.two '
verdict "with the SDP installed, --package installs only the packages given"

run_setup fresh-package FAKE_TEST=1 -- --package com.example.extra
calls | grep -q 'QNX_PACKAGES=com.qnx.qnx800.target.qemuvirt,.*,com.example.extra '
verdict "--package on a fresh install adds to the QEMU packages"

mkdir -p "$work/empty-download/home/Downloads"
echo installer >"$work/empty-download/home/Downloads/qnx-setup-2.0.4-linux.run"
touch -t 202001010000 "$work/empty-download/home/Downloads/qnx-setup-2.0.4-linux.run"
: >"$work/empty-download/home/Downloads/qnx-setup-2.0.6-linux.run"
run_setup empty-download FAKE_TEST=1 --
grep -q 'with qnx-setup-2.0.4-linux.run' "$out"
verdict "an empty download isn't taken for the installer"

run_setup interrupted FAKE_TEST=1 FAKE_INSTALL=wait --
[[ $status == 130 ]] && calls | grep -q '^docker kill qnx-mac-setup-'
verdict "Ctrl-C during the install stops the installer container"

run_setup relative QNX_MAC_SYSROOT=rel/sys --
[[ $status == 0 && -f "$case/rel/sys/gcc/crtbegin.o" ]]
verdict "a relative QNX_MAC_SYSROOT is mounted as a directory"

run_setup colon "QNX_MAC_SYSROOT=$work/colon/a:b" FAKE_TEST=1 -- --installer "$work/colon/home/Downloads/qnx-setup-2.0.4-linux.run"
[[ $status == 0 && -f "$case/a:b/gcc/crtbegin.o" ]] && calls | grep -q 'install-sdp.sh'
verdict "paths containing ':' are mounted"

run_setup missing-installer -- --installer /nonexistent/qnx-setup.run --package com.example.extra
[[ $status != 0 ]] && grep -q 'installer not found' "$out" && ! grep -q 'myQNX email' "$out"
verdict "a missing --installer file is reported before the login prompt"

mkdir -p "$work/no-installer/home/Downloads"
run_setup no-installer FAKE_IMAGE=0 FAKE_VOLUME=0 --
[[ $status != 0 ]] && grep -q 'no QNX Software Center installer' "$out" && ! calls | grep -q '^docker build'
verdict "a missing installer is reported before the image is built"

run_setup no-value -- --installer
[[ $status != 0 ]] && grep -q '^qnx-mac: --installer needs a file' "$out"
verdict "an option without its value gets a clear error"

run_setup sync-package -- --sync-only --package com.example.extra
[[ $status != 0 ]] && ! calls | grep -q sync-target.sh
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
  is_json && json_field diagnostics | grep -q 'clang version' && [[ "$(json_field output)" == None ]]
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

if [[ $failures -gt 0 ]]; then
  echo "cli: $failures FAILED"
  exit 1
fi
echo "cli: PASS"
