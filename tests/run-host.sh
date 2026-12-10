#!/bin/bash
# Check `qnx-mac run` on the Mac alone, without booting QNX: fake docker and qemu-system-aarch64
# commands on PATH stand in for the image build and the virtual machine. Covers the cleanup, the
# lock, the payload, the exit statuses and the JSON results. Needs LLVM and the target files, to build
# the program, and cc, for the stale-QEMU check. Exits 0 only if every check passes.
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT
# The person's own core store isn't this test's: its scratch QNX_MAC_HOME holds one.
unset QNX_MAC_CORE_STORE

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'pkill -f "$tmp/" 2>/dev/null; rm -rf "$tmp"' EXIT
failures=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}

# The program, built before QNX_MAC_HOME points elsewhere, since the target files are found from it.
printf '#include <stdio.h>\nint main(void) { puts("hi"); return 0; }\n' > "$tmp/prog.c"
"$root/bin/qnx-mac" build "$tmp/prog.c" -o "$tmp/prog" >/dev/null || exit 1
# The same with UBSan in runtime mode, which needs libubsan.so.1, and the address librcheck's stand-in
# (FAKE_PROG=rcheck:*, below) reports an error at: main's call to puts, with the program at 0x1000000000.
mkdir "$tmp/ub"
"$root/bin/qnx-mac" build -fsanitize=undefined "$tmp/prog.c" -o "$tmp/ub/prog" >/dev/null || exit 1
sysroot_lib="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}/target/qnx/aarch64le/lib"
FAKE_RCHECK_BT="$("${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/llvm-objdump" -d --no-show-raw-insn "$tmp/prog" |
  perl -ne '$m = 1 if /<main>:/; if ($m && /^\s*([0-9a-f]+):\s+bl\s.*<puts\@plt>/) { printf "0x%x", 0x1000000000 + hex($1) + 4; exit }')"
export FAKE_RCHECK_BT
# For run --coverage: a QNX program with counters and a coverage mapping, linked with a stand-in for the
# profile runtime (so that no runtime has to be built), the same built for continuous mode, and a real
# profile of the same source, from a macOS build of it run here: llvm-cov reads it with the QNX
# binary's mapping. The fake program (FAKE_PROG=coverage:*) writes it where LLVM_PROFILE_FILE says.
mkdir -p "$tmp/cov/continuous" "$tmp/cov-mac"
cat > "$tmp/cov/cov.c" <<'EOF'
#include <stdio.h>
static int twice(int x) { return 2 * x; }
int main(int argc, char **argv) {
  (void)argv;
  if (argc > 5) {
    puts("many");
  }
  printf("%d\n", twice(argc));
  return 0;
}
EOF
printf 'void __llvm_profile_write_file(void) {}\n' > "$tmp/cov/runtime.c"
(cd "$tmp/cov" && "$root/bin/qnx-clang" -g -fprofile-instr-generate -fcoverage-mapping -c cov.c -o cov.o &&
  "$root/bin/qnx-clang" -c runtime.c -o runtime.o && "$root/bin/qnx-clang" cov.o runtime.o -o prog &&
  "$root/bin/qnx-clang" -g -fprofile-instr-generate -fcoverage-mapping -fprofile-continuous -c cov.c -o continuous.o &&
  "$root/bin/qnx-clang" continuous.o runtime.o -o continuous/prog) || exit 1
llvm_bin="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin"
(cd "$tmp/cov" && "$llvm_bin/clang" -fprofile-instr-generate -fcoverage-mapping cov.c -o "$tmp/cov-mac/cov" &&
  LLVM_PROFILE_FILE="$tmp/cov-mac/cov.profraw" "$tmp/cov-mac/cov" a b >/dev/null) || exit 1
export FAKE_COVERAGE_PROFILE="$tmp/cov-mac/cov.profraw"
# For the builds a coverage directory tells apart: QNX's runtime writes each module's build ID in its
# profile, and macOS's writes none, so a profile made here gets the build ID of the QNX binary it
# stands for (tests/coverage/with-build-id.pl). same/a/prog and same/b/prog are two programs of one
# name in two directories; rebuilt/prog is built from cov.c, then again with one condition changed,
# which keeps main's structure and so its hash; each has a profile of its own sources.
build_id() { "$llvm_bin/llvm-readelf" -n "$1" 2>/dev/null | sed -n 's/^ *Build ID: //p'; }
cov_build() { # <dir> <source>: the QNX program <dir>/prog, and <dir>/prog.profraw, its profile
  (cd "$1" && "$root/bin/qnx-clang" -g -fprofile-instr-generate -fcoverage-mapping -c "$2" -o prog.o &&
    "$root/bin/qnx-clang" prog.o "$tmp/cov/runtime.o" -o prog &&
    "$llvm_bin/clang" -fprofile-instr-generate -fcoverage-mapping "$2" -o mac &&
    LLVM_PROFILE_FILE="$1/mac.profraw" ./mac a b >/dev/null &&
    perl "$root/tests/coverage/with-build-id.pl" mac.profraw "$(build_id prog)" prog.profraw)
}
mkdir -p "$tmp/cov/same/a" "$tmp/cov/same/b" "$tmp/cov/rebuilt"
sed 's/twice/doubled/g' "$tmp/cov/cov.c" > "$tmp/cov/same/b/other.c"
sed 's/argc > 5/argc > 6/' "$tmp/cov/cov.c" > "$tmp/cov/rebuilt/changed.c"
{ cov_build "$tmp/cov/same/a" "$tmp/cov/cov.c" && cov_build "$tmp/cov/same/b" "$tmp/cov/same/b/other.c"; } || exit 1

mkdir "$tmp/bin"
cat > "$tmp/bin/docker" <<'EOF'
#!/bin/bash
[[ "${FAKE_DOCKER_DOWN:-0}" == 0 ]] || exit 1
case "$1" in
  info) exit 0 ;;
  # The tools image's ID, as docker image inspect --format '{{.Id}}' prints it.
  image) [[ "$*" != *--format* ]] || echo "${FAKE_IMAGE_ID:-sha256:fake1}"; exit 0 ;;
  # A named container: its process, which outlives the docker client as a real container does.
  kill) echo "$*" >> "$FAKE_DIR/docker-args"
    pid="$(cat "$FAKE_DIR/containers/$2" 2>/dev/null)" || { echo "No such container: $2" >&2; exit 1; }
    kill -KILL "$pid" 2>/dev/null; rm -f "$FAKE_DIR/containers/$2"; exit 0 ;;
esac
echo "$*" >> "$FAKE_DIR/docker-args"
# qnx-mac trace's decode: traceprinter writes <run dir>/trace.txt from the <run dir>/trace.kev it was
# given (the last argument), here tests/trace/traceprinter.txt, with the program's end (its
# PROCDESTROY) when the fake tracelogger recorded it; FAKE_TRACEPRINTER=fail fails as on a damaged
# file, slow takes a minute, in a container of its own (named with --name).
if [[ "$*" == *traceprinter* ]]; then
  dir="${*: -1}"
  [[ -s "$dir/trace.kev" ]] || { echo "traceprinter: no $dir/trace.kev" >&2; exit 1; }
  cp "$dir/trace.kev" "$FAKE_DIR/decoded.kev"
  if [[ "${FAKE_TRACEPRINTER:-ok}" == fail ]]; then echo "traceprinter: can't parse the file" >&2; exit 1; fi
  if [[ "${FAKE_TRACEPRINTER:-ok}" == slow ]]; then
    name=""
    while [[ $# -gt 0 ]]; do [[ "$1" != --name ]] || name="$2"; shift; done
    mkdir -p "$FAKE_DIR/containers"
    perl -e 'setpgrp(0, 0); exec "sleep", 60' & container=$!
    echo "$container" > "$FAKE_DIR/containers/${name:-unnamed}"
    wait "$container"
    exit 1
  fi
  cp "$FAKE_TRACE_FIXTURE" "$dir/trace.txt"
  ended="$(cat "$FAKE_DIR/tracelogger-saw-end" 2>/dev/null)"
  [[ -z "$ended" ]] || echo "E 1800 0 PROCESS|PROCDESTROY| ppid:77 pid:$ended" >> "$dir/trace.txt"
  exit 0
fi
# qnx-mac vm start asks whether the SDP has sshd-auth, separately from the image build.
if [[ "$*" == *sshd-auth* && "$*" != *mkqnximage* ]]; then
  exit "${FAKE_SSHD_AUTH:-0}"
fi
# Linux takes at most 128 KiB in one argument of a program it runs (MAX_ARG_STRLEN), which the
# container's first program is.
for arg in "$@"; do
  if [[ ${#arg} -ge 131072 ]]; then
    echo "docker: Error response from daemon: exec /sbin/docker-init: argument list too long" >&2
    exit 126
  fi
done
sleep "${FAKE_DOCKER_SLEEP:-0}"
status="${FAKE_DOCKER_STATUS:-0}"
if [[ "$status" == 0 && "$*" == *mkqnximage* ]]; then
  # An image build runs qnx-mac's build script in the working directory it was given, as the container
  # would, with the link it makes in $FAKE_DIR rather than in /tmp, and the stand-in for mkqnximage
  # below, which leaves the files that a boot needs.
  args=("$@") workdir="" script="" rest=()
  for ((i = 0; i < ${#args[@]}; i++)); do
    [[ "${args[i]}" != -w ]] || workdir="${args[i + 1]}"
    if [[ "${args[i]}" == -c ]]; then
      script="${args[i + 1]}" rest=("${args[@]:i+2}")
      break
    fi
  done
  # rest: _ <vm dir> <snippets dir> <seconds> <mkqnximage options>, and the manifest on standard
  # input. FAKE_VIEW_LAG=<seconds> gives the build the last build's post_start for that long, or for
  # good with "always", as a container that sees the Mac's files as they were before;
  # FAKE_VIEW_LAG_FILE=payload lags a one-shot run's script, payload/.qnx-mac-run, instead.
  # FAKE_SYNC_SECONDS replaces how long the build waits for them. $FAKE_DIR/build-input keeps what the
  # build was given on its standard input; FAKE_BUILD_INPUT=none gives it nothing there.
  post_start="${rest[2]}/post_start.custom" run_script="${rest[1]}/payload/.qnx-mac-run"
  lagged="$post_start"
  [[ "${FAKE_VIEW_LAG_FILE:-}" != payload ]] || lagged="$run_script"
  last="$FAKE_DIR/last-${lagged##*/}" written="$FAKE_DIR/written-${lagged##*/}"
  if [[ -n "${FAKE_VIEW_LAG:-}" ]]; then
    cp "$lagged" "$written"
    if [[ -f "$last" ]] && ! cmp -s "$last" "$lagged"; then
      cp "$last" "$lagged"
    else
      echo "# an earlier ${lagged##*/}" > "$lagged"
    fi
    [[ "$FAKE_VIEW_LAG" == always ]] || (sleep "$FAKE_VIEW_LAG"; cp "$written" "$lagged") &
  fi
  [[ -z "${FAKE_SYNC_SECONDS:-}" ]] || rest[3]="$FAKE_SYNC_SECONDS"
  build=0
  cat > "$FAKE_DIR/build-input"
  [[ "${FAKE_BUILD_INPUT:-}" != none ]] || : > "$FAKE_DIR/build-input"
  (cd "$workdir" && HOME="$FAKE_DIR/sdp-home" exec bash -c "${script//\/tmp\/qnx-mac-vm/$FAKE_DIR/container-vm}" "${rest[@]}" < "$FAKE_DIR/build-input") ||
    build=$?
  wait
  [[ "${FAKE_VIEW_LAG:-}" != always || ! -f "$written" ]] || cp "$written" "$lagged"
  for file in "$post_start" "$run_script"; do
    [[ ! -f "$file" ]] || cp "$file" "$FAKE_DIR/last-${file##*/}"
  done
  rm -f "$written"
  exit "$build"
fi
exit "$status"
EOF
# The stand-in for mkqnximage, which the build script finds on the PATH the SDP's environment script
# gives: like mkqnximage, it copies a snippet from local/snippets into output/option_files only when
# its copy there is missing or older (FAKE_SNIPPETS_KEPT=1 makes every copy newer first, as when the
# container sees a file rewritten in place as it was before), and the image is built from the copies:
# the console's markers come from output/option_files/post_start.custom (FAKE_QEMU).
mkdir -p "$tmp/sdp-home/qnx800" "$tmp/sdp-bin"
# shellcheck disable=SC2016  # expanded when the build script sources it
printf 'PATH="%s:$PATH"\n' "$tmp/sdp-bin" > "$tmp/sdp-home/qnx800/qnxsdp-env.sh"
cat > "$tmp/sdp-bin/mkqnximage" <<'EOF'
#!/bin/bash
mkdir -p output/option_files
if [[ "${FAKE_SNIPPETS_KEPT:-0}" == 1 ]]; then
  for copy in output/option_files/*; do [[ ! -f "$copy" ]] || touch -t 209901010000 "$copy"; done
fi
for snippet in local/snippets/*; do
  [[ -f "$snippet" ]] || continue
  copy="output/option_files/${snippet##*/}"
  if [[ ! -e "$copy" || "$copy" -ot "$snippet" ]]; then cp "$snippet" "$copy"; fi
done
echo fake-image > output/ifs.bin
echo fake-disk > output/disk-qemu
echo fake-descriptor > output/disk-qemu.vmdk
EOF
# FAKE_QEMU: die (the default) stops at once; hang never prints; exit:<n> prints the run's markers around some
# output, as QNX would, with the program exiting n; unterminated prints what QNX's console showed for a
# program whose standard output had no newline before its standard error and before its end; script
# runs the payload's real run script on the Mac, with fake-prog as the program and $FAKE_DIR/dumper
# as dumper's directory, as post_start.custom would, and with FAKE_CONSOLE_CUT=<n> keeps only the
# console's first n bytes and stops, as a QEMU that dies in the middle of the output.
cat > "$tmp/bin/qemu-system-aarch64" <<'EOF'
#!/bin/bash
echo $$ > "$FAKE_DIR/qemu-pid"
printf '%s\n' "$@" > "$FAKE_DIR/qemu-args"
[[ "$FAKE_QEMU" == die ]] && exit 1
trap 'trap - TERM; kill -TERM $$' TERM
# stale: boots an image built for another run, as when the image build read an earlier run's files: its
# start marker has another token, and this run's program is never found.
if [[ "$FAKE_QEMU" == stale ]]; then
  for arg in "$@"; do [[ "$arg" == file:* ]] && console="${arg#file:}"; done
  printf 'booting\r\nqnx-mac-0123456789abcdef start\r\nqnx-mac-0123456789abcdef err sh: /system/qnx-mac/other: cannot execute - No such file\r\n' > "$console"
fi
if [[ "$FAKE_QEMU" == exit:* || "$FAKE_QEMU" == unterminated* || "$FAKE_QEMU" == script ]]; then
  for arg in "$@"; do [[ "$arg" == file:* ]] && console="${arg#file:}"; done
  token="$(sed -n 's/^echo "\(qnx-mac-[0-9a-f]*\) start"$/\1/p' \
    "$QNX_MAC_HOME/vm/image/output/option_files/post_start.custom")"
  if [[ "$FAKE_QEMU" == unterminated ]]; then
    printf 'booting\r\n%s start\r\nabc%s err E\r\ndef%s exit 0\r\n' "$token" "$token" "$token" > "$console"
  elif [[ "$FAKE_QEMU" == unterminated-ended ]]; then
    # What QNX's console showed for a program that printed "no newline at end" last, then a line on
    # standard error, and exited 3: the script's "ended" came before the filter's marked line.
    printf 'booting\r\n%s start\r\nout line 1\r\nno newline at end%s ended 3\r\n%s err err line 1\r\n%s exit 3\r\n' \
      "$token" "$token" "$token" "$token" > "$console"
  elif [[ "$FAKE_QEMU" == script ]]; then
    sed -e "s#'/system/qnx-mac/prog'#'$FAKE_DIR/fake-prog'#" -e "s#/tmp/.qnx-mac-#$FAKE_DIR/oneshot-#g" \
      -e "s#/data/var/dumper#$FAKE_DIR/dumper#g" -e "s#/system/bin/env #/usr/bin/env #g" -e "s#/dev/shmem/#$FAKE_DIR/shmem/#g" \
      -e "s#/system/qnx-mac/.qnx-mac-slog#$QNX_MAC_HOME/vm/payload/.qnx-mac-slog#g" \
      -e '1i\
jobs() { if [ -f "$FAKE_DIR/fake-jobs" ]; then cat "$FAKE_DIR/fake-jobs"; else builtin jobs "$@"; fi; }; kill() { if [ "$1" = -0 ] && [ -f "$FAKE_DIR/fake-jobs" ] && grep -q " $2 " "$FAKE_DIR/fake-jobs"; then return 0; fi; builtin kill "$@"; }
' "$QNX_MAC_HOME/vm/payload/.qnx-mac-run" > "$FAKE_DIR/oneshot-run"
    # Without the variations below, the console is written as the script runs, as QEMU writes it
    # (a copy in $FAKE_DIR/oneshot-console).
    if [[ -z "${FAKE_CONSOLE_NOISE:-}${FAKE_CONSOLE_CUT:-}" ]]; then
      { printf 'booting\r\n%s start\r\n' "$token"; /bin/sh "$FAKE_DIR/oneshot-run" 2>&1; printf '%s exit %s\n' "$token" "$?"; } |
        perl -pe 'BEGIN { $| = 1 } s/$/\r/' | tee "$FAKE_DIR/oneshot-console" > "$console"
    else
      { printf 'booting\r\n%s start\r\n' "$token"; /bin/sh "$FAKE_DIR/oneshot-run" 2>&1; printf '%s exit %s\n' "$token" "$?"; } |
        sed 's/$/\r/' > "$FAKE_DIR/oneshot-console"
      # FAKE_CONSOLE_NOISE: other lines reach the console during the core's transfer, as from a child
      # of the program still writing, or the kernel.
      if [[ -n "${FAKE_CONSOLE_NOISE:-}" ]]; then
        perl -pi -e 'if (/^:/ && $n++ % 3 == 1) { $_ .= "noise $n\r\nhello\r\nAAAA\r\n" }' "$FAKE_DIR/oneshot-console"
      fi
      if [[ -n "${FAKE_CONSOLE_CUT:-}" ]]; then
        head -c "$FAKE_CONSOLE_CUT" "$FAKE_DIR/oneshot-console" > "$console"
        exit 1
      fi
      cp "$FAKE_DIR/oneshot-console" "$console"
    fi
  else
    printf 'booting\r\n%s start\r\na\rb\r\n\xff\xfe\r\nc\r\r\n%s err from stderr\r\n%s exit %s\r\n' \
      "$token" "$token" "$token" "${FAKE_QEMU#exit:}" > "$console"
  fi
fi
# Like QEMU, it stops on SIGTERM, SIGINT and SIGHUP even if they were ignored when it started. A VM
# outlives qnx-mac but not this script: its arguments name $tmp/, for the EXIT trap's pkill, and it
# ends by itself once the script is gone (killed with SIGKILL, say), so that none is left orphaned.
exec -a qemu-system-aarch64 perl -e '$SIG{$_} = sub { exit 1 } for qw(INT HUP TERM);
  sleep 1 while kill(0, $ARGV[0])' "$FAKE_TEST_PID" "$FAKE_DIR/"
EOF
# Fakes of ssh and scp for the persistent VM: they run the remote commands on the Mac, with deploy
# directories under $FAKE_DIR/remote instead of QNX's /tmp. FAKE_SSH=down makes every connection fail,
# FAKE_SSH_REFUSE=<n> makes the first n connections fail as an overloaded sshd does, FAKE_SSH_SILENT=<n>
# the first n as a reset of QEMU's backlog of one does (status 255, and at LogLevel=ERROR nothing
# printed), FAKE_SSH_LOSE=1 loses the run's own connection as silently once its command has started
# (the command goes on, its output lost), and a deployed
# file named prog becomes $FAKE_DIR/fake-prog, a script standing in for the QNX program. For the first
# connection whose command holds a given text: FAKE_SSH_RESET_ON=<text> resets it as silently, before
# its command runs; FAKE_SSH_DROP=<text> runs its command to its end, then fails as silently, its
# output lost; FAKE_SSH_LATE=<text> fails as silently at once, and its command starts
# FAKE_SSH_LATE_SECONDS later, as one that QNX's sshd took up late (a pid in $FAKE_DIR/late-pids), with
# every connection for FAKE_SSH_BLACKOUT seconds after it failing as silently; FAKE_SSH_RO_ON=<text>
# runs its command with QNX's /tmp read-only.
cat > "$tmp/bin/ssh" <<'EOF'
#!/bin/bash
# One line per connection: a remote command can hold a newline (an --env value).
raw="$*"
# One write per line: with several runs at once, an echo of a long line can be split and mixed with
# another's.
perl -e 'open(my $f, ">>", $ARGV[0]) or exit 1; syswrite($f, "$ARGV[1]\n")' "$FAKE_DIR/ssh-raw" "${raw//$'\n'/\\n}"
args=() forward=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -p | -i | -o | -F | -L) shift 2 ;;
    -N) forward=1; shift ;;
    -T | -t | -tt | -n) shift ;;
    *) args+=("$1"); shift ;;
  esac
done
remote="${args[*]:1}"
echo "ssh ${args[0]:-} $remote" >> "$FAKE_DIR/ssh-log"
if [[ "${FAKE_SSH:-up}" == down ]]; then
  # A booting VM takes a while to fail a connection.
  sleep "${FAKE_SSH_DELAY:-0}"
  echo "ssh: connect to host 127.0.0.1 port 22: Connection refused" >&2
  exit 255
fi
refused="$(cat "$FAKE_DIR/refused" 2>/dev/null || echo 0)"
if [[ "$refused" -lt "${FAKE_SSH_REFUSE:-0}" ]]; then
  echo $((refused + 1)) > "$FAKE_DIR/refused"
  echo "kex_exchange_identification: read: Connection reset by peer" >&2
  exit 255
fi
silent="$(cat "$FAKE_DIR/silent" 2>/dev/null || echo 0)"
if [[ "$silent" -lt "${FAKE_SSH_SILENT:-0}" ]]; then
  echo $((silent + 1)) > "$FAKE_DIR/silent"
  exit 255
fi
[[ "$(date +%s)" -ge "$(cat "$FAKE_DIR/blackout" 2>/dev/null || echo 0)" ]] || exit 255
if [[ -n "${FAKE_SSH_RESET_ON:-}" && "$remote" == *"$FAKE_SSH_RESET_ON"* && ! -e "$FAKE_DIR/reset-on" ]]; then
  printf '%s\n' "$remote" > "$FAKE_DIR/reset-on"
  exit 255
fi
[[ "$forward" == 0 ]] || { trap 'exit 0' TERM; while :; do sleep 0.05 & wait $!; done; }
[[ "$remote" == true || -z "$remote" ]] && exit 0
case "$remote" in
  *"shutdown -S reboot"*)
    [[ "${FAKE_SHUTDOWN_HANGS:-0}" == 1 ]] || kill "$(cat "$FAKE_DIR/qemu-pid")" 2>/dev/null
    echo "Connection to 127.0.0.1 closed by remote host." >&2
    exit 255 ;;
esac
remote="${remote//\/tmp\/qnx-mac-/$FAKE_DIR/remote/qnx-mac-}"
remote="${remote//\/data\/var\/dumper/$FAKE_DIR/dumper}"
remote="${remote//\/data\/qnx-mac/$FAKE_DIR/data/qnx-mac}"
remote="${remote//\/dev\/shmem\//$FAKE_DIR/shmem/}"
# FAKE_CORE_VANISH=<file>: that core in dumper's directory is taken (by a run, say) just before this
# command claims it. FAKE_CORE_COPY_SLEEP=<s>: a run's copy of its core takes that long, once claimed.
if [[ -n "${FAKE_CORE_VANISH:-}" && "$remote" == *"mv -f"*"$FAKE_CORE_VANISH"* ]]; then
  rm -f "$FAKE_DIR/dumper/$FAKE_CORE_VANISH"
fi
# shellcheck disable=SC2016  # the remote command's own text
if [[ -n "${FAKE_CORE_COPY_SLEEP:-}" && "$remote" == *'exec cat "$f.run"'* ]]; then
  remote="${remote/exec cat/touch $FAKE_DIR/copying; sleep $FAKE_CORE_COPY_SLEEP; exec cat}"
fi
# FAKE_MEMCHECK_COPY=fail: the copy of librcheck's events (Memcheck.pm's filter_command) fails.
if [[ "${FAKE_MEMCHECK_COPY:-}" == fail && "$remote" == *"grep -v -E '^EV="* ]]; then
  echo "Connection to 127.0.0.1 closed by remote host." >&2
  exit 255
fi
# FAKE_COVERAGE_COPY=fail: the copy of the profiles (Coverage.pm's collect_script) fails.
if [[ "${FAKE_COVERAGE_COPY:-}" == fail && "$remote" == *"coverage-file-end"* ]]; then
  echo "Connection to 127.0.0.1 closed by remote host." >&2
  exit 255
fi
# FAKE_COVERAGE_PACE=<stall>,<pause>: the copy of the profiles stops for <stall> seconds after its
# first file, and for <pause> seconds after every 5,000 lines (the test's pace.pl).
if [[ -n "${FAKE_COVERAGE_PACE:-}" && "$remote" == *"coverage-file-end"* ]]; then
  remote="($remote) | perl '$FAKE_DIR/pace.pl'"
fi
# shellcheck disable=SC2016  # the remote command's own text
if [[ "${FAKE_SSH_LOSE:-0}" == 1 && "$remote" == *'echo $$ > .qnx-mac-shell'* && ! -e "$FAKE_DIR/lost" ]]; then
  touch "$FAKE_DIR/lost"
  perl -MPOSIX -e 'POSIX::setsid(); exec "/bin/sh", "-c", $ARGV[0]' "$remote" </dev/null >/dev/null 2>&1 &
  sleep 0.5
  exit 255
fi
if [[ -n "${FAKE_SSH_DROP:-}" && "$remote" == *"$FAKE_SSH_DROP"* && ! -e "$FAKE_DIR/dropped" ]]; then
  touch "$FAKE_DIR/dropped"
  /bin/sh -c "$remote" </dev/null >/dev/null 2>&1
  exit 255
fi
if [[ -n "${FAKE_SSH_LATE:-}" && "$remote" == *"$FAKE_SSH_LATE"* && ! -e "$FAKE_DIR/late" ]]; then
  touch "$FAKE_DIR/late"
  echo $(($(date +%s) + ${FAKE_SSH_BLACKOUT:-0})) > "$FAKE_DIR/blackout"
  perl -MPOSIX -e 'POSIX::setsid(); select(undef, undef, undef, $ARGV[1]); exec "/bin/sh", "-c", $ARGV[0]' \
    "$remote" "${FAKE_SSH_LATE_SECONDS:-1}" </dev/null >/dev/null 2>&1 &
  echo "$!" >> "$FAKE_DIR/late-pids"
  exit 255
fi
# FAKE_SSH_RO_ON=<text>: such a command runs with the deploy directories, and /tmp that holds them,
# read-only.
if [[ -n "${FAKE_SSH_RO_ON:-}" && "$remote" == *"$FAKE_SSH_RO_ON"* ]]; then
  chmod a-w "$FAKE_DIR/remote" "$FAKE_DIR"/remote/qnx-mac-*/
  /bin/sh -c "$remote" </dev/null
  s=$?
  chmod u+w "$FAKE_DIR/remote" "$FAKE_DIR"/remote/qnx-mac-*/
  exit "$s"
fi
# The jobs that QNX's ksh would list for a stopped program (FAKE_PROG=stop:*), which kill -0 still finds.
# shellcheck disable=SC2016  # the remote shell's own text
remote='jobs() { if [ -f "$FAKE_DIR/fake-jobs" ]; then cat "$FAKE_DIR/fake-jobs"; else builtin jobs "$@"; fi; }; kill() { if [ "$1" = -0 ] && [ -f "$FAKE_DIR/fake-jobs" ] && grep -q " $2 " "$FAKE_DIR/fake-jobs"; then return 0; fi; builtin kill "$@"; }; '"$remote"
# The remote command runs in a session of its own, as under sshd. Like ssh, the fake can be killed
# without that stopping the remote command, and when the VM (QEMU) stops, the session goes with it
# and the connection closes.
exec perl -MPOSIX -e '
  my ($command, $qemu) = @ARGV;
  my $session = fork();
  if ($session == 0) { POSIX::setsid(); exec "/bin/sh", "-c", $command; }
  while (1) {
    if (waitpid($session, POSIX::WNOHANG()) == $session) { exit(($? & 127) ? 255 : $? >> 8) }
    if ($qemu && !kill(0, $qemu)) {
      my %children;
      for (`ps -axo pid=,ppid=`) { my ($p, $pp) = split; push @{$children{$pp}}, $p }
      my @gone = ($session);
      for (my $i = 0; $i < @gone; $i++) { push @gone, @{$children{$gone[$i]} || []} }
      kill "KILL", @gone;
      print STDERR "Connection to 127.0.0.1 closed by remote host.\r\n";
      exit 255;
    }
    select(undef, undef, undef, 0.05);
  }' "$remote" "$(cat "$FAKE_DIR/qemu-pid" 2>/dev/null)"
EOF
cat > "$tmp/bin/scp" <<'EOF'
#!/bin/bash
files=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -P | -i | -o | -F) shift 2 ;;
    -O | -q | -r | -p) shift ;;
    *) files+=("$1"); shift ;;
  esac
done
echo "scp ${files[*]}" >> "$FAKE_DIR/ssh-log"
if [[ "${FAKE_SSH:-up}" == down ]]; then echo "lost connection" >&2; exit 255; fi
refused="$(cat "$FAKE_DIR/refused" 2>/dev/null || echo 0)"
if [[ "$refused" -lt "${FAKE_SSH_REFUSE:-0}" ]]; then
  echo $((refused + 1)) > "$FAKE_DIR/refused"
  echo "kex_exchange_identification: read: Connection reset by peer" >&2
  exit 255
fi
dest="${files[${#files[@]} - 1]#*:}"
dest="${dest/#\/tmp\/qnx-mac-/$FAKE_DIR/remote/qnx-mac-}"
dest="${dest/#\/data\/qnx-mac/$FAKE_DIR/data/qnx-mac}"
unset 'files[${#files[@]}-1]'
# Several files go into a directory that exists; one directory makes a new one.
if [[ ${#files[@]} -gt 1 ]]; then
  [[ -d "$dest" ]] || { echo "scp: $dest: No such file or directory" >&2; exit 1; }
  cp "${files[@]}" "$dest"
  exit 0
fi
mkdir -p "$(dirname "$dest")"
cp -R "${files[0]}" "$dest"
if [[ -f "$dest/prog" ]]; then cp "$FAKE_DIR/fake-prog" "$dest/prog"; chmod 755 "$dest/prog"; fi
EOF
cat > "$tmp/fake-prog" <<'EOF'
#!/bin/bash
# FAKE_PROG: args, exit:<n>, streams, bytes, sleep, cwd
case "${FAKE_PROG:-exit:0}" in
  # As a program built with coverage would (qnx-mac run --coverage): its profile (FAKE_COVERAGE_PROFILE)
  # written where LLVM_PROFILE_FILE says, with %m, %p and %c filled in as the runtime does, and the
  # variable recorded for the test. ok writes one; two, one per module; crash and none write none
  # (crash makes the directory, as the runtime does at start); junk also writes a file that isn't a
  # profile, badname one whose name has a space, link a link; big also writes 3 MB that gzip can't
  # shrink; continuous-error says what the runtime says about %c in a binary not built for it; hang
  # writes one and waits to be killed; bigsmall one and 3 MB that gzip can't shrink; otherllvm
  # writes one in raw profile format version 10, as a
  # runtime of another LLVM would, badheader one whose header's version is nonsense, and cut one cut
  # short after its header, as a program killed as it wrote it would leave; zlink one, and links
  # to $FAKE_DIR/victim where a temporary file of the collection might go.
  coverage:*) printf '%s\n' "${LLVM_PROFILE_FILE-unset}" > "$FAKE_DIR/coverage-env"
    mode="${FAKE_PROG#coverage:}"
    echo "the program's own output"
    target="${LLVM_PROFILE_FILE:-/nonexistent/x}"
    dir="${target%/*}" name="${target##*/}"
    name="${name//%c/}" name="${name//%m/4711_0}" name="${name//%p/$$}"
    case "$mode" in
      ok | two | junk | badname | link | big | hang | zlink | bigsmall) mkdir -p "$dir"; cp "$FAKE_COVERAGE_PROFILE" "$dir/$name" ;;
      crash) mkdir -p "$dir"; exit 139 ;;
      continuous-error) echo "LLVM Profile Error: Neither __llvm_profile_counter_bias nor __llvm_profile_bitmap_bias is defined" >&2 ;;
      cut) mkdir -p "$dir"; head -c 200 "$FAKE_COVERAGE_PROFILE" > "$dir/$name" ;;
      otherllvm | badheader) mkdir -p "$dir"
        perl -e 'local $/; open(my $i, "<:raw", $ARGV[0]) or die; my $d = <$i>; substr($d, 8, 4) = $ARGV[2] eq "otherllvm" ? pack("V", 10) : "\x94\xa1\xa2\xc1";
          open(my $o, ">:raw", $ARGV[1]) or die; print $o $d' "$FAKE_COVERAGE_PROFILE" "$dir/$name" "$mode" ;;
    esac
    case "$mode" in
      two) cp "$FAKE_COVERAGE_PROFILE" "$dir/4712_0.profraw" ;;
      junk) echo "not a profile" > "$dir/junk.profraw" ;;
      badname) cp "$FAKE_COVERAGE_PROFILE" "$dir/bad name.profraw" ;;
      link) ln -s "$FAKE_COVERAGE_PROFILE" "$dir/linked.profraw" ;;
      zlink) for z in "$dir/.qnx-mac-z" "$dir.z" "$dir/.z" "$dir.gz"; do ln -s "$FAKE_DIR/victim" "$z"; done ;;
      big | bigsmall) head -c 3000000 /dev/urandom > "$dir/0big.profraw" ;;
      hang) echo "$$" > "$FAKE_DIR/fake-prog-pid"; sleep 120 ;;
    esac ;;
  args) for a in "$@"; do printf '[%s]\n' "$a"; done ;;
  exit:*) exit "${FAKE_PROG#exit:}" ;;
  # As a program that a stop signal stops (stop:STOP, TSTP, TTIN, TTOU) leaves QNX's ksh: wait returns
  # 0, and jobs -l names the signal as pdksh does. macOS's sh can't show that (its wait doesn't return
  # for a stopped job), so the fakes give the run's shell a jobs function that prints this file.
  stop:*) case "${FAKE_PROG#stop:}" in
      STOP) said="Stopped (signal)" ;; TSTP) said="Stopped" ;; TTIN) said="Stopped (tty input)" ;; TTOU) said="Stopped (tty output)" ;;
    esac
    echo "stopping"
    printf '[1] + %s %-20s ./prog\n' "$$" "$said" > "$FAKE_DIR/fake-jobs" ;;
  # Each run of it counted, for the checks that a program never runs twice.
  count) echo run >> "$FAKE_DIR/runs"; echo counted; sleep "${FAKE_COUNT_SLEEP:-0}" ;;
  # The same, for a program that removes files of qnx-mac's that it finds in its directory.
  countrm) rm -rf ./.qnx-mac-attempt.*; echo run >> "$FAKE_DIR/runs"; echo counted; sleep "${FAKE_COUNT_SLEEP:-0}" ;;
  streams) echo "to stdout"; echo "to stderr" >&2; exit 3 ;;
  bytes) printf 'a\377\001b\n' ;;
  sleep) echo "$$" > "$FAKE_DIR/fake-prog-pid"; echo waiting; sleep 120 ;;
  nap) echo "$$" > "$FAKE_DIR/fake-prog-pid"; sleep 1 ;;
  cwd) pwd ;;
  # As a program that writes to QNX's system log (run --log): its buffer set's file in
  # /dev/shmem/slogger2 and its entry in what the fake slog2info prints, then a child's, which exits
  # first; slogsleep then waits to be killed by the timeout.
  slog | slogsleep) d="$FAKE_DIR/shmem/slogger2"
    touch "$d/fakeprog.$$"
    slog-packet 1794774477974 $$ 1 100 2 "fakeprog.$$" "the program wrote this" >> "$FAKE_DIR/slog-lines"
    bash -c 'touch "$1/fakechild.$$"; slog-packet 1794774477975 $$ 1 7 3 "fakechild.$$" "and its child this" >> "$2"' \
      _ "$d" "$FAKE_DIR/slog-lines"
    echo "logged"
    [[ "${FAKE_PROG}" != slogsleep ]] || { echo "$$" > "$FAKE_DIR/fake-prog-pid"; sleep 120; } ;;
  # A program that writes more to the system log than a one-shot run brings back: 5,000 entries of
  # 200 bytes, which the reader prints as about 2.3 MB.
  slogflood) touch "$FAKE_DIR/shmem/slogger2/fakeprog.$$"
    perl -e 'for my $i (1 .. 5000) { printf "1794774477%03d000000 0 %d 1 %d 1 5 0 %s 6d61696e - %s\n", $i % 1000, $ARGV[0], $i,
      unpack("H*", "fakeprog.$ARGV[0]"), unpack("H*", sprintf("flood %06d %s\0", $i, "f" x 186)) }' "$$" >> "$FAKE_DIR/slog-lines"
    echo flooded ;;
  # A program that vm stop's guest shutdown ends: the VM's state already says stopping (its state
  # file, FAKE_STATE), and it exits as SIGTERM leaves it.
  vmstopping) perl -pi -e 's/^state=running$/state=stopping/' "$FAKE_STATE"; echo "$$" > "$FAKE_DIR/fake-prog-pid"; exit 143 ;;
  # A program that leaves a child running when it exits, still in its process group.
  bgchild) sleep 30 & echo "$!" > "$FAKE_DIR/bgchild-pid"; echo started ;;
  libpath) printf '%s\n%s\n' "$PWD" "$LD_LIBRARY_PATH" ;;
  env) env ;;
  vars) printf '[%s]\n' "${E1-unset}" "${E2-unset}" "${E3-unset}" "${E4-unset}" "$LD_LIBRARY_PATH" ;;
  orphan) sleep 60 & echo "$!" > "$FAKE_DIR/fake-orphan-pid"; echo left ;;
  big) head -c "${FAKE_BIG_BYTES:-3000000}" /dev/zero | tr '\0' x; echo; echo done >&2 ;;
  # As dumper would after a SIGSEGV: a core named after the program and its process id. The fake's
  # status is the one QNX's shell gives a program killed by SIGSEGV.
  # An ELF core's first 18 bytes (ET_CORE), then noise.
  crash) mkdir -p "$FAKE_DIR/dumper"
    { printf '\177ELF\002\001\001'; head -c 9 /dev/zero; printf '\004\000'; echo "core of $$"; head -c "${FAKE_CORE_BYTES:-2000}" /dev/urandom; } \
      > "$FAKE_DIR/dumper/prog-$$.core"
    cp "$FAKE_DIR/dumper/prog-$$.core" "$FAKE_DIR/last-core"; echo "crashing"; exit 139 ;;
  # As a program run with librcheck would be (qnx-mac run --memcheck): librcheck's lines on standard
  # error for the settings it got, its events in MALLOC_FILE, and the variables recorded for the test.
  # rcheck:errors finds an overrun (at FAKE_RCHECK_BT, an address in the program) and a leak; clean
  # finds nothing; none writes no events; big writes FAKE_RCHECK_LEAKS leaks; killed writes an error
  # and hangs; ubsan also prints UBSan's reports; exit5 finds the errors and exits 5; crash is a
  # SIGSEGV that librcheck's handler catches: an error in its unwinder (libunwind), the signal, what
  # librcheck says when the unwinder fails, and SIGABRT (134).
  rcheck:*) perl -e 'print "$_=$ENV{$_}\n" for sort grep { /\A(?:LD_PRELOAD|MALLOC_[A-Z_]+)\z/ } keys %ENV' > "$FAKE_DIR/rcheck-env"
    mode="${FAKE_PROG#rcheck:}"
    # The events file's name as QNX gives it, before the fakes put it in $FAKE_DIR.
    qnx_file="$(printf '%s' "${MALLOC_FILE:-}" | sed -e "s#^$FAKE_DIR/oneshot-#/tmp/.qnx-mac-#" -e "s#^$FAKE_DIR/remote/#/tmp/#")"
    if [[ -n "${MALLOC_VERBOSE:-}" ]]; then
      { echo "MALLOC_VERBOSE=$MALLOC_VERBOSE"; echo "MALLOC_EVENTFILE=\"$qnx_file\""; echo "MALLOC_TRACEFILE=\"$qnx_file\""
        [[ -z "${MALLOC_ACTION:-}" ]] || { echo "MALLOC_WARN=$MALLOC_ACTION"; echo "MALLOC_FATAL=$MALLOC_ACTION"; }
        [[ -z "${MALLOC_START_TRACING:-}" ]] || echo "MALLOC_TRACING=$MALLOC_START_TRACING"
        echo "MALLOC_DUMP_LEAKS=$MALLOC_DUMP_LEAKS"; echo "MALLOC_CKALLOC=$MALLOC_CKALLOC"; echo "MALLOC_CKACCESS=$MALLOC_CKACCESS"
        echo "MALLOC_EVENTBTDEPTH=$MALLOC_EVENTBTDEPTH"; echo "MALLOC_TRACEBTDEPTH=$MALLOC_TRACEBTDEPTH"; } >&2
    fi
    echo "the program's own output"
    echo "MALLOC_VERBOSE=12" >&2
    echo "the program's own error" >&2
    [[ "$mode" != ubsan ]] || echo "src/ub.c:3:14: runtime error: signed integer overflow: 2147483647 + 1 cannot be represented in type 'int'" >&2
    if [[ "$mode" != none && -n "${MALLOC_FILE:-}" ]]; then
      { echo "APPSTREAM={ver=1.0,pid=$$,app=M}"
        echo "EV={1,1,1,0x10,LIB,$$,type=load,lib={file=\"$(dirname "$0")/prog\",text=0x1000000000,sz=65536}}"; echo E
        echo "EV={2,1,1,0x11,ALLOC,$$,loc={fn=malloc,bt={0x1000000010}},ptr={0x5000,usz=32,sz=40}}"; echo E
        if [[ "$mode" == crash ]]; then
          echo "EV={2,1,1,0x11,LIB,$$,type=load,lib={file=\"/system/lib/libunwind.so.8\",text=0x2000000000,sz=65536}}"; echo E
          echo "EV={3,1,1,0x12,ERR,$$,merrno=3,merrstr=\"pointer does not point to heap area\",loc={fn=strlen,fnid=0x17,bt={0x2000000100,$FAKE_RCHECK_BT}},dh={uptr=0x7000}}"; echo E
          echo "EV={4,1,1,0x13,ERR,$$,merrno=15,merrstr=\"signal received\",loc={fnid=0x0,signo=11,bt={0x2000000200,$FAKE_RCHECK_BT}},dh={uptr=0x0}}"; echo E
          echo "ENDAPPSTREAM={ver=1.0,pid=$$,app=M}"
        elif [[ "$mode" != clean ]]; then
          echo "EV={3,1,1,0x12,ERR,$$,merrno=10,merrstr=\"pointer points to heap but not to a user writable area\",loc={fn=memset,fnid=0xc,bt={$FAKE_RCHECK_BT}},dh={uptr=0x5000,fn=malloc,sz=40,usz=32,flag={use}}}"; echo E
        fi
      } > "$MALLOC_FILE"
      if [[ "$mode" == crash ]]; then
        echo "error: rcheck, in backtrace_populate: unw_backtrace failed to generate backtraces to originating function with errno (2) - assuming no unwind tables and disabling backtracing" >&2
        echo "MALLOC_TRACEBTDEPTH=0" >&2; echo "MALLOC_EVENTBTDEPTH=0" >&2
        exit 134
      fi
      if [[ "$mode" == killed ]]; then echo "$$" > "$FAKE_DIR/fake-prog-pid"; sleep 120; fi
      [[ "$mode" == clean ]] || echo "EV={4,1,1,0x13,LEAK,$$,dh={uptr=0x6000,fn=malloc,sz=104,usz=100,flag={use}}}" >> "$MALLOC_FILE"
      if [[ "$mode" == big ]]; then
        perl -e 'for (1 .. $ARGV[0]) { print "EV={9$_,1,1,0x13,LEAK,$ARGV[1],dh={uptr=0x6000,fn=malloc,sz=104,usz=100,flag={use}}}\nE\n" }' \
          "$FAKE_RCHECK_LEAKS" "$$" >> "$MALLOC_FILE"
      fi
      echo "ENDAPPSTREAM={ver=1.0,pid=$$,app=M}" >> "$MALLOC_FILE"
    fi
    [[ "$mode" != crash ]] || exit 134
    [[ -z "${MALLOC_VERBOSE:-}" ]] || echo "info: rcheck, dumping memory leaks..." >&2
    [[ "$mode" != exit5 ]] || exit 5
    exit 0 ;;
  # A program that prints the run's core markers itself (it can read the run's script, which holds the
  # token), then exits 0: with a file that isn't a core, or with more bytes than the console brings.
  spoof:*) token="$(sed -n 's/^echo "\(qnx-mac-[0-9a-f]*\) ended .*/\1/p' "$FAKE_DIR/oneshot-run" | head -1)"
    if [[ "${FAKE_PROG#spoof:}" == notcore ]]; then
      printf 'not a core\n' | gzip -c > "$FAKE_DIR/spoof.gz"
      echo "$token core 4242 $(wc -c < "$FAKE_DIR/spoof.gz" | tr -d ' ')"
      base64 < "$FAKE_DIR/spoof.gz" | sed 's/^/:/'
    else
      echo "$token core 4242 99999999999"
      echo ":AAAABBBB"
    fi
    echo "$token core-end"; echo "spoofed"; exit 0 ;;
esac
EOF
# QNX's tracelogger, for qnx-mac trace: records its arguments and process id; writes a header to its
# -f file at once, and the rest when SIGINT stops it or -s runs out. FAKE_TRACELOGGER=busy fails as
# QNX does when another one runs; early writes a whole trace and exits at once, as when -S is reached;
# stuck ignores SIGINT, as one stopped with slay -s STOP does, until it is killed; nomem writes the
# header and fails, as a ring QNX can't allocate does; dies writes the header and fails a second
# later, with the program running; lingers ends its -s recording and then, as a real one's process
# can, stays two seconds without threads (fake pidin lists none), which kill -0 still finds; ending
# ends its recording (-s, or as early does) and then, as a real one can under load, stays two
# seconds with a thread that pidin lists (MUTEX?), not answering SIGINT. A SIGINT that stops the
# recording after the program has ended (the pid in the run's directory's .qnx-mac-pid is gone)
# records the program's end, in tracelogger-saw-end, which the fake traceprinter gives as the
# program's PROCDESTROY.
cat > "$tmp/bin/tracelogger" <<'EOF'
#!/bin/bash
echo "$*" > "$FAKE_DIR/tracelogger-args"
echo $$ > "$FAKE_DIR/tracelogger-pid"
file="" seconds=""
while [[ $# -gt 0 ]]; do
  case "$1" in -f) file="$2"; shift ;; -s) seconds="$2"; shift ;; esac
  shift
done
# Ending by itself: as ending, the process stays a while, with a thread in pidin.
ended() {
  [[ "${FAKE_TRACELOGGER:-record}" != ending* ]] || { touch "$FAKE_DIR/tracelogger-ending"; trap '' INT; sleep 2; }
  exit 0
}
case "${FAKE_TRACELOGGER:-record}" in
  busy) echo "tracelogger: tracelog_acquire: Resource busy" >&2; exit 255 ;;
  early|ending-early) printf 'KEV header, then events' > "$file"; head -c "${FAKE_TRACE_BYTES:-0}" /dev/zero >> "$file"; ended ;;
  nomem) printf 'KEV header' > "$file"; echo "Enabling events"; echo "tracelogger: tracelog_start: Not enough memory" >&2; exit 255 ;;
  dies) printf 'KEV header' > "$file"; sleep 1; echo "tracelogger: write: No space left on device" >&2; exit 255 ;;
esac
printf 'KEV header' > "$file"
stopped() {
  local p
  p="$(cat .qnx-mac-pid 2>/dev/null)"
  printf ", then events" >> "$file"
  [[ -z "$p" ]] || kill -0 "$p" 2>/dev/null || echo "$p" > "$FAKE_DIR/tracelogger-saw-end"
  exit 0
}
trap stopped INT
[[ "${FAKE_TRACELOGGER:-record}" != stuck ]] || trap '' INT
if [[ -n "$seconds" ]]; then
  sleep "$seconds"; printf ', then events' >> "$file"
  [[ "${FAKE_TRACELOGGER:-record}" != lingers ]] || { touch "$FAKE_DIR/tracelogger-ended"; trap '' INT; sleep 2; }
  ended
fi
while :; do sleep 0.05 & wait $!; done
EOF
chmod +x "$tmp/bin/tracelogger"
mkdir -p "$tmp/shmem"
export FAKE_TRACE_FIXTURE="$root/tests/trace/traceprinter.txt"

# QNX's base64 writes lines of 76 characters; macOS's writes one line unless told. FAKE_BASE64_DROP=1
# leaves its last line out, as a console that lost it.
cat > "$tmp/bin/base64" <<'EOF'
#!/bin/sh
if [ "${FAKE_BASE64_DROP:-}" = 1 ]; then /usr/bin/base64 -b 76 "$@" | sed '$d'; exit; fi
# FAKE_BASE64_EXTRA=1: four bytes more after the data, as a stray line on the console could add;
# gunzip takes the data before them as whole, so only its length tells.
if [ "${FAKE_BASE64_EXTRA:-}" = 1 ]; then { cat "$@"; printf ABCD; } | /usr/bin/base64 -b 76; exit; fi
exec /usr/bin/base64 -b 76 "$@"
EOF
# qnx-mac's reader of the system log, for run --log: prints $FAKE_DIR/slog-lines, only the buffer
# sets of -b, and with -N <listing> only the files in $FAKE_DIR/shmem/slogger2 that aren't in the
# listing (-P: nor of the processes in a file of pids; -e: no packets of types 2 and 3), naming the processes in $FAKE_DIR/pidin-alive; -l lists $FAKE_DIR/shmem/slogger2, each
# name in hexadecimal; FAKE_READER=fail fails as the reader does when it reads, and slow:<s> takes s
# seconds first, its pid in $FAKE_DIR/reader-pid. bin/qnx-mac finds
# it built already (slog_reader), so that no target files are needed. slog-packet <ms> <pid> <tid>
# <code> <severity> <file> <message> prints a packet as the reader does. pidin -F '%a %P %n' lists
# the processes in $FAKE_DIR/pidin-alive, -F '%a %e' the Mac's with their parents; other uses find
# nothing.
cat > "$tmp/fake-reader" <<'EOF'
#!/usr/bin/perl
my (%sets, $listing, %before, %running, $entries_only);
my $shmem = "$ENV{FAKE_DIR}/shmem/slogger2";
while (@ARGV) {
    my $a = shift @ARGV;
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
        opendir(my $d, $shmem) or exit 1;
        print unpack('H*', $_), "\n" for grep { $_ ne '.' && $_ ne '..' } readdir $d;
        exit 0;
    }
}
if (($ENV{FAKE_READER} // '') eq 'fail') { print STDERR "qnx-mac-slog: can't read the system log: No such file or directory\n"; exit 1 }
if (($ENV{FAKE_READER} // '') =~ /\Aslow:(\d+)\z/) {
    if (open(my $p, '>', "$ENV{FAKE_DIR}/reader-pid")) { print $p "$$\n"; close $p }
    sleep $1;
}
my %names;
if (open(my $p, '<', "$ENV{FAKE_DIR}/pidin-alive")) { while (<$p>) { $names{$1} = $2 if m{^\s*(\d+)\s+\d+\s+(?:\S*/)?(\S+)} } }
open(my $f, '<', "$ENV{FAKE_DIR}/slog-lines") or exit 0;
while (<$f>) {
    my @f = split / /;
    my $file = pack('H*', $f[8]);
    (my $set = $file) =~ s/\.$f[2]\z//;
    next if (%sets && !$sets{$set}) || (defined $listing && ($before{$file} || !-e "$shmem/$file"));
    next if $running{ $f[2] } || ($entries_only && $f[7] >= 2);
    $f[10] = unpack('H*', $names{ $f[2] }) if $names{ $f[2] };
    print join(' ', @f);
}
EOF
cat > "$tmp/bin/slog-packet" <<'EOF'
#!/usr/bin/perl
my ($ms, $pid, $tid, $code, $sev, $file, $message) = @ARGV;
printf "%s000000 0 %d %d 0 %d %d 0 %s 6d61696e - %s\n", $ms, $pid, $tid, $code, $sev, unpack('H*', $file), unpack('H*', "$message\0");
EOF
cat > "$tmp/bin/pidin" <<'EOF'
#!/bin/sh
case "$*" in
  *%P*) echo '     pid  group name'; cat "$FAKE_DIR/pidin-alive" 2>/dev/null ;;
  # Each process and its parent: the Mac's.
  *"%a %e"*) echo '     pid   ppid'; ps -A -o pid=,ppid= ;;
  # A process's threads' states: none for the fake tracelogger once it has ended (lingers).
  "-p "*" -F %J")
    pid="${2:-}"; echo 'STATE'
    if [ "$pid" = "$(cat "$FAKE_DIR/tracelogger-pid" 2>/dev/null)" ] && [ -e "$FAKE_DIR/tracelogger-ended" ]; then exit 0; fi
    if [ "$pid" = "$(cat "$FAKE_DIR/tracelogger-pid" 2>/dev/null)" ] && [ -e "$FAKE_DIR/tracelogger-ending" ]; then echo 'MUTEX?'; exit 0; fi
    kill -0 "$pid" 2>/dev/null && echo 'NANOSLEEP' ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/docker" "$tmp/sdp-bin/mkqnximage" "$tmp/bin/qemu-system-aarch64" "$tmp/bin/ssh" "$tmp/bin/scp" "$tmp/fake-prog" "$tmp/bin/base64" \
  "$tmp/fake-reader" "$tmp/bin/slog-packet" "$tmp/bin/pidin"
# Runs a command with its standard output a pipe whose reader has gone, as when a client that ran
# qnx-mac exits. Usage: $tmp/closed-stdout <command> [args...]
cat > "$tmp/closed-stdout" <<'EOF'
#!/usr/bin/perl
pipe(my $r, my $w) or die; close $r; open(STDOUT, '>&', $w) or die; close $w; exec @ARGV or die "$ARGV[0]: $!\n";
EOF
chmod +x "$tmp/closed-stdout"
mkdir -p "$tmp/remote"
export PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp" FAKE_QEMU=die FAKE_TEST_PID=$$

# The runs find their target files from their QNX_MAC_HOME, $home, whose qnx800 has none, and later
# from $tmp/sysroot, the test's own, as in a plain environment: never from a QNX_MAC_SYSROOT given to
# the test, which only the builds above (and the ones that name $build_sysroot) use. Otherwise the
# reader's key, which covers the target files' slog2 library, would be the given sysroot's, and runs
# with $tmp/sysroot wouldn't find the reader seeded for them.
build_sysroot="${sysroot_lib%/target/qnx/aarch64le/lib}"
unset QNX_MAC_SYSROOT
home="$tmp/home"
# The key as the runs compute it, with their QNX_MAC_HOME (whose qnx800 has no target files).
reader_key="$(QNX_MAC_HOME="$home" /bin/bash -c 'source "$1" && slog_reader_key' _ "$root/bin/qnx-mac")"
# The key covers what decides the reader's binary: the SDP's library, the compiler driver, Clang.
key_with() {  # Usage: key_with <sysroot> <llvm>
  QNX_MAC_HOME="$home" QNX_MAC_SYSROOT="$1" QNX_MAC_LLVM="$2" /bin/bash -c 'source "$1" && slog_reader_key' _ "$root/bin/qnx-mac"
}
mkdir -p "$tmp/keys/a/target/qnx/aarch64le/lib" "$tmp/keys/b/target/qnx/aarch64le/lib" "$tmp/keys/llvm/bin"
echo one > "$tmp/keys/a/target/qnx/aarch64le/lib/libslog2parse.so"
echo two > "$tmp/keys/b/target/qnx/aarch64le/lib/libslog2parse.so"
printf '#!/bin/sh\necho "clang version 99.0.0"\n' > "$tmp/keys/llvm/bin/clang"
chmod +x "$tmp/keys/llvm/bin/clang"
check "the reader's key: another SDP library, another key; the same, the same" "yes yes" \
  "$([[ "$(key_with "$tmp/keys/a" /nonexistent)" != "$(key_with "$tmp/keys/b" /nonexistent)" ]] && echo yes || echo no) \
$([[ "$(key_with "$tmp/keys/a" /nonexistent)" == "$(key_with "$tmp/keys/a" /nonexistent)" ]] && echo yes || echo no)"
check "the reader's key: another Clang, another key" yes \
  "$([[ "$(key_with "$tmp/keys/a" "$tmp/keys/llvm")" != "$(key_with "$tmp/keys/a" /nonexistent)" ]] && echo yes || echo no)"
# slog_reader marks the build it uses, and removes the builds unused for 30 days: not newer ones,
# which another checkout sharing the QNX_MAC_HOME may use, nor its own however old, nor one being
# built (<name>.<pid>) or another file. Its own build is there, so nothing is built.
keys_tools="$tmp/keys/home/tools"
mkdir -p "$keys_tools"
keys_key="$(QNX_MAC_HOME="$tmp/keys/home" /bin/bash -c 'source "$1" && slog_reader_key' _ "$root/bin/qnx-mac")"
printf '#!/bin/sh\n' > "$keys_tools/qnx-mac-slog-$keys_key"
chmod +x "$keys_tools/qnx-mac-slog-$keys_key"
touch "$keys_tools/qnx-mac-slog-0123456789abcdef" "$keys_tools/qnx-mac-slog-fedcba9876543210" \
  "$keys_tools/qnx-mac-slog-0123456789abcdef.4242" "$keys_tools/other" "$keys_tools/qnx-mac-slog-00000000000000001"
ln -s "$keys_tools/other" "$keys_tools/qnx-mac-slog-1111111111111111"
touch -t "$(date -v-29d +%Y%m%d%H%M)" "$keys_tools/qnx-mac-slog-fedcba9876543210"
touch -t "$(date -v-31d +%Y%m%d%H%M)" "$keys_tools/qnx-mac-slog-0123456789abcdef" "$keys_tools/qnx-mac-slog-0123456789abcdef.4242" \
  "$keys_tools/other" "$keys_tools/qnx-mac-slog-00000000000000001"
touch -h -t "$(date -v-31d +%Y%m%d%H%M)" "$keys_tools/qnx-mac-slog-1111111111111111"
touch -t "$(date -v-40d +%Y%m%d%H%M)" "$keys_tools/qnx-mac-slog-$keys_key"
check "the reader: slog_reader uses its build, older than 30 days, without building it" "$keys_tools/qnx-mac-slog-$keys_key" \
  "$(QNX_MAC_HOME="$tmp/keys/home" /bin/bash -c 'source "$1" && slog_reader && echo "$SLOG_READER"' _ "$root/bin/qnx-mac" 2>&1)"
check "the reader: builds unused for 30 days removed, the rest kept" \
  "$(printf '%s\n' other qnx-mac-slog-0123456789abcdef.4242 qnx-mac-slog-00000000000000001 "qnx-mac-slog-$keys_key" \
    qnx-mac-slog-fedcba9876543210 | sort | tr '\n' ' ')" "$(cd "$keys_tools" && printf "%s\n" * | sort | tr "\n" " ")"
check "the reader: a removed link's target kept" yes "$([[ -f "$keys_tools/other" ]] && echo yes || echo no)"
check "the reader: its build marked as used now" yes \
  "$(perl -e 'print +(time - (stat $ARGV[0])[9] < 60) ? "yes" : "no"' "$keys_tools/qnx-mac-slog-$keys_key")"
# The reader as bin/qnx-mac would have built it, in each QNX_MAC_HOME the test uses.
seed_reader() {
  [[ -f "$home/tools/qnx-mac-slog-$reader_key" || -e "$home/tools.kept" ]] && return
  mkdir -p "$home/tools"
  cp "$tmp/fake-reader" "$home/tools/qnx-mac-slog-$reader_key"
}
run() {
  seed_reader
  rm -f "$tmp/qemu-pid" "$tmp/docker-args"
  QNX_MAC_HOME="$home" "$root/bin/qnx-mac" run "$@" >"$tmp/out" 2>"$tmp/err"
  status=$?
}
# run, with standard output a pipe whose reader has gone (qnx-mac run --json prog | true).
run_closed() {
  rm -f "$tmp/qemu-pid" "$tmp/docker-args"
  QNX_MAC_HOME="$home" "$tmp/closed-stdout" "$root/bin/qnx-mac" run "$@" 2>"$tmp/err"
  status=$?
}
# The kernel lock is held while a run is in progress, so this checks it's free.
lock() {
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; print flock($f, LOCK_EX|LOCK_NB) ? "removed" : "left"' \
    "$home/vm/vm.lock" 2>/dev/null
}
qemu_left() {
  local pid
  pid="$(cat "$tmp/qemu-pid" 2>/dev/null)" || { echo "not started"; return; }
  sleep 0.3
  kill -0 "$pid" 2>/dev/null && echo running || echo stopped
}
valid_json() {
  perl -MJSON::PP -e 'local $/; JSON::PP->new->utf8->decode(<STDIN>); print "valid"' < "$1" 2>/dev/null
}
# The peak memory /usr/bin/time -l reported, in MB. Usage: peak_rss <its output>
peak_rss() { awk '/maximum resident set size/ { printf "%d", $1 / 1048576 }' "$1"; }
json_field() {
  perl -MJSON::PP -e 'local $/; my $r = JSON::PP->new->utf8->decode(<STDIN>);
    my $v = $r->{$ARGV[0]}; print defined $v ? (JSON::PP::is_bool($v) ? ($v ? "true" : "false") : $v) : "null"' \
    "$1" < "$tmp/out" 2>/dev/null
}
# A field of the run's core object, or of a kept core's info.json. Usage: core_field <name>;
# info_field <id> <name> (an array's elements are joined by commas, in brackets).
core_field() {
  perl -MJSON::PP -e 'local $/; my $r = JSON::PP->new->utf8->decode(<STDIN>)->{core};
    my $v = ref $r ? $r->{$ARGV[0]} : undef; print defined $v ? $v : "null"' "$1" < "$tmp/out" 2>/dev/null
}
info_field() {
  perl -MJSON::PP -e 'local $/; my $v = JSON::PP->new->utf8->decode(<STDIN>)->{$ARGV[0]};
    print ref $v eq "ARRAY" ? "[" . join(",", @$v) . "]" : defined $v ? $v : "null"' "$2" < "$home/cores/$1/info.json" 2>/dev/null
}
# The ids of the kept cores, sorted, each followed by a space. Usage: core_ids; sorted_ids <id>...
core_ids() { (cd "$home/cores" 2>/dev/null && for d in *; do [[ ! -d "$d" ]] || printf '%s\n' "$d"; done) | sort | tr '\n' ' '; }
sorted_ids() { printf '%s\n' "$@" | sort | tr '\n' ' '; }
same_file() { cmp -s "$1" "$2" && echo same || echo different; }

# How a field of $tmp/out was cut by --max-output: "ok" if it is at most <max> bytes, has one marker
# line whose count is <field>_omitted_bytes, and keeps the rest of the original's <total> bytes,
# else what is wrong. Usage: cut_check <field> <max> <total>
cut_check() {
  perl -MJSON::PP -e 'local $/; my $r = JSON::PP->new->utf8->decode(<STDIN>); my ($field, $max, $total) = @ARGV;
    my $text = $r->{$field}; utf8::encode($text);
    my $omitted = $r->{"${field}_omitted_bytes"};
    my @markers = $text =~ /^\[\xe2\x80\xa6 (\d+) bytes left out by qnx-mac run --max-output \xe2\x80\xa6\]\n/mg;
    # The line end before the marker may be one it added.
    my $added = $text =~ /\n\[\xe2\x80\xa6 \d+ bytes left out/ ? 1 : 0;
    (my $kept = $text) =~ s/^\[\xe2\x80\xa6 \d+ bytes left out by qnx-mac run --max-output \xe2\x80\xa6\]\n//m;
    my @wrong;
    push @wrong, length($text) . " bytes" if length($text) > $max;
    push @wrong, scalar(@markers) . " markers" if @markers != 1;
    push @wrong, "marker says $markers[0], ${field}_omitted_bytes $omitted" if @markers && $markers[0] != ($omitted // -1);
    my $sum = length($kept) + ($omitted // 0);
    push @wrong, "kept " . length($kept) . " + omitted $omitted" if $sum != $total && $sum - $added != $total;
    print @wrong ? join(", ", @wrong) : "ok"' "$1" "$2" "$3" < "$tmp/out" 2>&1
}

# QEMU stops early: 125 and the lock removed, also with a quote in QNX_MAC_HOME.
FAKE_QEMU=die run "$tmp/prog"
check "QEMU stopping gives 125" 125 "$status"
check "QEMU stopping removes the lock" removed "$(lock)"
check "no empty console heading" "" "$(grep 'last console lines' "$tmp/err")"
home="$tmp/it's home"
FAKE_QEMU=die run "$tmp/prog"
check "a quote in QNX_MAC_HOME: 125" 125 "$status"
check "a quote in QNX_MAC_HOME: lock removed" removed "$(lock)"
home="$tmp/home"
FAKE_QEMU=die run --json "$tmp/prog"
check "QEMU stopping: valid JSON" valid "$(valid_json "$tmp/out")"

# A program killed by SIGSEGV (QNX: 11).
FAKE_QEMU=exit:139 run "$tmp/prog"
check "the program's status is returned" 139 "$status"
check "the status line names the signal" 1 "$(grep -c 'exit status 139 (probably SIGSEGV)' "$tmp/err")"
check "only the \\r ending a line is removed" "$(printf 'a\rb')" "$(head -1 "$tmp/out")"
check "QEMU is stopped after the run" stopped "$(qemu_left)"
check "the lock is removed after the run" removed "$(lock)"
FAKE_QEMU=exit:139 run --json "$tmp/prog"
check "invalid UTF-8 output: valid JSON" valid "$(valid_json "$tmp/out")"
check "JSON signal" SIGSEGV "$(json_field signal)"
check "JSON stdout" "$(printf 'a\rb\n\xef\xbf\xbd\xef\xbf\xbd\nc\r')" "$(json_field stdout)"
check "JSON stderr" "from stderr" "$(json_field stderr)"
check "JSON output has both" "$(printf 'a\rb\n\xef\xbf\xbd\xef\xbf\xbd\nc\r\nfrom stderr')" "$(json_field output)"
check "JSON vm field" one-shot "$(json_field vm)"
check "with --json too, the install directory is on the library path" /system/qnx-mac \
  "$(env -u LD_LIBRARY_PATH /bin/sh -c "$(sed -n '2,3p' "$home/vm/payload/.qnx-mac-run"); printf %s \"\$LD_LIBRARY_PATH\"")"
FAKE_QEMU=exit:1 run --json "$tmp/prog"
check "JSON signal for exit 1" null "$(json_field signal)"
# Standard output with no newline, then standard error, then more output with no newline at the end:
# on the console the error's marked line and the exit marker follow the output on its own line.
FAKE_QEMU=unterminated run --json "$tmp/prog"
check "unterminated output: stdout" abcdef "$(json_field stdout)"
check "unterminated output: stderr" E "$(json_field stderr)"
check "unterminated output: output in order" "$(printf 'abcE\ndef')" "$(json_field output)"
# The same when the script's "ended" comes before the program's last standard error, which the
# filter marks after it: output is what the program wrote, as in a persistent VM, with no newline added.
FAKE_QEMU=unterminated-ended run --json "$tmp/prog"
check "unterminated before ended: status" 3 "$status"
check "unterminated before ended: stdout" "$(printf 'out line 1\nno newline at end')" "$(json_field stdout)"
check "unterminated before ended: stderr" "err line 1" "$(json_field stderr)"
check "unterminated before ended: output in order" "$(printf 'out line 1\nno newline at enderr line 1')" "$(json_field output)"
FAKE_QEMU=unterminated-ended run "$tmp/prog"
check "unterminated before ended, text: stdout gets its line end" "$(printf 'out line 1\nno newline at end\n.')" "$(cat "$tmp/out"; echo .)"

# run --log in a one-shot run: the run's script (here on the Mac) lists the buffer sets before the
# program, captures the new ones' entries after it, and sends them over the console like a core.
# A set that was there before isn't the program's.
log_reset() {
  rm -rf "$tmp/shmem/slogger2" "$tmp/slog-lines" "$tmp/pidin-alive"
  mkdir -p "$tmp/shmem/slogger2"
  touch "$tmp/shmem/slogger2/console.16387"
  slog-packet 1794774400000 16387 1 0 5 console.16387 "before the run" > "$tmp/slog-lines"
}
log_field() {  # Usage: log_field <Perl expression with $l, the result's log>
  perl -MJSON::PP -e 'local $/; my $j = JSON::PP->new->utf8->decode(<STDIN>); our $l = $j->{log};
    my @r = eval $ARGV[0]; die $@ if $@; print join(",", map { defined $_ ? $_ : "null" } @r)' "$1" < "$tmp/out"
}
log_reset
FAKE_QEMU=script FAKE_PROG=slog run --json --log "$tmp/prog"
# shellcheck disable=SC2016  # Perl expressions
check "one-shot --log: the program's and its child's entries, not the system's" \
  "0 prog:the program wrote this,null:and its child this" \
  "$status $(log_field 'map { ($_->{process} // "null") . ":$_->{message}" } @{$l->{entries}}')"
# shellcheck disable=SC2016
check "one-shot --log: the fields" "2 0 null fakeprog error 100" \
  "$(log_field '"$l->{matched} $l->{omitted} " . ($l->{error} // "null") . " $l->{entries}[0]{buffer_set} $l->{entries}[0]{severity} $l->{entries}[0]{code}"')"
check "one-shot --log: the output is the program's" logged "$(json_field stdout)"
check "one-shot --log: the capture's files are gone" "" "$(cd "$tmp" && ls oneshot-slog* 2>/dev/null)"
log_reset
FAKE_QEMU=script FAKE_PROG=slog run --log "$tmp/prog"
check "one-shot --log, text: the entries after the status" \
  "qnx-mac: 2 system log entries from the program and its children (slog2):" "$(grep '^qnx-mac: 2 system' "$tmp/err")"
check "one-shot --log, text: an entry's line" "prog[ ERROR code 100: the program wrote this" \
  "$(grep 'the program wrote this' "$tmp/err" | sed -E 's/^[0-9-]+ [0-9:.]+ //; s/[0-9]+\] fakeprog\/main\*? / /')"
log_reset
FAKE_QEMU=script FAKE_PROG=slog run --json "$tmp/prog"
check "one-shot without --log: log null" null "$(json_field log)"
check "one-shot without --log: no capture in the script" 0 "$(grep -c slogger2 "$tmp/oneshot-run")"
log_reset
FAKE_QEMU=script FAKE_PROG=slog FAKE_BASE64_DROP=1 run --json --log "$tmp/prog"
# shellcheck disable=SC2016
check "one-shot --log, damaged on the console: the error, the program's status" \
  "0 the system log's entries arrived damaged over the console" "$status $(log_field '$l->{error}')"
rm -rf "$tmp/shmem/slogger2" "$tmp/slog-lines"
# More than the 1 MB of the reader's text that a one-shot run brings back: the complete entries
# within it, the rest counted, and no error.
log_reset
FAKE_QEMU=script FAKE_PROG=slogflood run --json --log "$tmp/prog"
# shellcheck disable=SC2016
check "one-shot --log, over 1 MB: whole entries kept, the rest counted" "0 yes null flood 000001" \
  "$status $(log_field '($l->{matched} > 1000 && $l->{matched} < 5000 && $l->{matched} + $l->{size_omitted} == 5000 ? "yes" : "no: $l->{matched} $l->{size_omitted}") . " " . ($l->{error} // "null") . " " . substr($l->{entries}[0]{message}, 0, 12)')"
# shellcheck disable=SC2016
check "one-shot --log, over 1 MB: the last entry is whole" yes "$(log_field '$l->{entries}[-1]{message} =~ /\Aflood \d{6} f{186}\z/ ? "yes" : "no"')"
check "one-shot --log: the script cuts the reader's text at 1 MB" 1 \
  "$(grep -c "head -c 1048576 '/tmp/.qnx-mac-slog.entries'" "$home/vm/payload/.qnx-mac-run")"
log_reset
FAKE_QEMU=script FAKE_PROG=slogflood run --log "$tmp/prog"
check "one-shot --log, over 1 MB, text: says how many were left out" 1 \
  "$(grep -c "^qnx-mac: --log: the system log's entries passed what a run brings back (1 MB): [0-9]* more entries were left out$" "$tmp/err")"
log_reset
FAKE_QEMU=script FAKE_PROG=slog FAKE_BASE64_EXTRA=1 run --json --log "$tmp/prog"
# shellcheck disable=SC2016
check "one-shot --log, more bytes than its gzipped length: damaged, not taken" \
  "0 0 the system log's entries arrived damaged over the console" "$status $(log_field '"$l->{matched} $l->{error}"')"
# The capture comes after the program's status: it counts neither against --timeout nor in
# run_seconds. A reader that takes 4 seconds, with a timeout of 3.
log_reset
FAKE_QEMU=script FAKE_READER=slow:4 FAKE_PROG=slog run --json --log --timeout 3 "$tmp/prog"
# shellcheck disable=SC2016
check "one-shot --log: a capture longer than the time left: the program's status, its entries, the run's time" \
  "0 2 null yes" "$status $(log_field '"$l->{matched} " . ($l->{error} // "null")') $(json_field run_seconds | perl -ne 'print $_ < 2 ? "yes" : "no: $_"')"
# A capture that runs out of its own time (QNX_MAC_LOG_CAPTURE_SECONDS): the reader is killed, the
# log says why it's missing, and the status is the program's.
log_reset
started=$SECONDS
QNX_MAC_LOG_CAPTURE_SECONDS=1 FAKE_QEMU=script FAKE_READER=slow:30 FAKE_PROG=slog run --json --log "$tmp/prog"
# shellcheck disable=SC2016
check "one-shot --log: a capture out of its time: the program's status, why, the reader stopped, soon" \
  "0 qnx-mac's reader of the system log didn't finish within 1s, so the run's log is missing (QNX_MAC_LOG_CAPTURE_SECONDS gives it longer) gone yes" \
  "$status $(log_field '$l->{error}') $(kill -0 "$(cat "$tmp/reader-pid" 2>/dev/null)" 2>/dev/null && echo running || echo gone) \
$([[ $((SECONDS - started)) -lt 15 ]] && echo yes || echo "no: $((SECONDS - started))s")"
# shellcheck disable=SC2016  # the script's own text
check "one-shot --log: the capture script has the time it was given" 1 "$(grep -c '\[ \$i -lt 10 \]' "$home/vm/payload/.qnx-mac-run")"
# A value that isn't a whole number from 1 to 3600 gives 30, with one warning on standard error.
capture_seconds() {  # Usage: capture_seconds <value>: prints the seconds, then what went to stderr
  QNX_MAC_LOG_CAPTURE_SECONDS="$1" /bin/bash -c 'source "$1" && log_capture_seconds' _ "$root/bin/qnx-mac" 2>"$tmp/seconds.err"
  printf ' %s' "$(cat "$tmp/seconds.err")"
}
for seconds in 1 45 3600; do
  check "QNX_MAC_LOG_CAPTURE_SECONDS=$seconds: taken, no warning" "$seconds " "$(capture_seconds "$seconds")"
done
for seconds in 0 -5 3601 99999 abc 1.5 " 10" 010 $'1\n2'; do
  check "QNX_MAC_LOG_CAPTURE_SECONDS=[$seconds]: 30, and a warning" \
    "30 qnx-mac: warning: QNX_MAC_LOG_CAPTURE_SECONDS must be a whole number of seconds from 1 to 3600, not '${seconds//$'\n'/?}'; the capture has 30" \
    "$(capture_seconds "$seconds")"
done
log_reset
QNX_MAC_LOG_CAPTURE_SECONDS=abc FAKE_QEMU=script FAKE_PROG=slog run --json --log "$tmp/prog"
# shellcheck disable=SC2016  # the script's own text
check "QNX_MAC_LOG_CAPTURE_SECONDS=abc: the run's JSON valid, one warning on stderr, a capture of 30 s" "0 valid 1 1" \
  "$status $(valid_json "$tmp/out") $(grep -c 'warning: QNX_MAC_LOG_CAPTURE_SECONDS' "$tmp/err") $(grep -c '\[ \$i -lt 300 \]' "$home/vm/payload/.qnx-mac-run")"
# --max-output applies to the log too: the newest entries whose messages fit, the rest counted.
log_reset
FAKE_QEMU=script FAKE_PROG=slogflood run --json --log --max-output 4096 "$tmp/prog"
# shellcheck disable=SC2016
check "one-shot --log --max-output: the newest entries that fit, the rest in omitted" "20 yes" \
  "$(log_field 'my $n = 0; $n += length $_->{message} for @{$l->{entries}};
    scalar(@{$l->{entries}}) . " " . ($n <= 4096 && $l->{omitted} == $l->{matched} - 20 ? "yes" : "no: $n $l->{omitted} $l->{matched}")')"
# The program runs in a process group of its own, killed once it has ended (after --log's capture),
# as in the persistent VM: a child it left running is gone, in both forms of the script.
for form in --json ""; do
  rm -f "$tmp/bgchild-pid"
  log_reset
  # shellcheck disable=SC2086  # an empty form is no argument
  FAKE_QEMU=script FAKE_PROG=bgchild run $form --log "$tmp/prog"
  child="$(cat "$tmp/bgchild-pid" 2>/dev/null)"
  check "one-shot${form:+ $form}: the program's child is stopped with its process group" "0 gone" \
    "$status $([[ -n "$child" ]] && ! kill -0 "$child" 2>/dev/null && echo gone || echo "running ($child)")"
  [[ -z "$child" ]] || kill "$child" 2>/dev/null
  check "one-shot${form:+ $form}: the capture is made before the group is killed" yes \
    "$(perl -0ne 'print m{wait \$p\n(?:[^\n]*\n){1,3}[^\n]*ended[^\n]*\n[^\n]*qnx-mac-slog\x27 -e -N [^\n]*\nkill -KILL -- -\$p} ? "yes" : "no"' "$home/vm/payload/.qnx-mac-run")"
done
rm -rf "$tmp/shmem/slogger2" "$tmp/slog-lines"

# A crash in a one-shot run: the run script (run here on the Mac) finds dumper's core of the program by
# its process id and sends it over the console; the watcher decodes it into the core store, with a
# copy of the program, and the program's output stays its own.
rm -rf "$home/cores" "$tmp/dumper"
FAKE_QEMU=script FAKE_PROG=crash run --json "$tmp/prog" a1 "b 2"
check "one-shot crash: the program's status" 139 "$status"
check "one-shot crash: the signal is certain" "SIGSEGV core" "$(json_field signal) $(json_field signal_source)"
check "one-shot crash: the output is the program's" crashing "$(json_field stdout)"
id="$(core_field id)"
check "one-shot crash: the core's id" yes "$([[ "$id" =~ ^prog-[0-9]{8}-[0-9]{6}-[0-9]+$ ]] && echo yes || echo "no: $id")"
check "one-shot crash: the core arrives intact" same "$(same_file "$tmp/last-core" "$home/cores/$id/core")"
check "one-shot crash: the path in the result" "$home/cores/$id/core" "$(core_field path)"
check "one-shot crash: the bytes in the result" "$(wc -c < "$tmp/last-core" | tr -d ' ')" "$(core_field bytes)"
check "one-shot crash: the pid in the result" "$(info_field "$id" pid)" "$(core_field pid)"
check "one-shot crash: the program is kept with it" same "$(same_file "$tmp/prog" "$home/cores/$id/program/prog")"
check "one-shot crash: its build ID" "$("${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/llvm-readelf" -n "$tmp/prog" | sed -n 's/.*Build ID: //p')" "$(core_field build_id)"
check "one-shot crash: info.json" "one-shot SIGSEGV 139 [a1,b 2] $tmp/prog /data/var/dumper/prog-$(core_field pid).core" \
  "$(for f in vm signal exit_code args program qnx_path; do printf '%s ' "$(info_field "$id" "$f")"; done | sed 's/ $//')"
check "one-shot crash: the store and the entry are private" "700 700 600 600" \
  "$(stat -f %Lp "$home/cores" "$home/cores/$id" "$home/cores/$id/core" "$home/cores/$id/info.json" | tr '\n' ' ' | sed 's/ $//')"
check "one-shot crash: the core is gone from QNX's disk" "" "$(ls "$tmp/dumper")"
# The core went through the console log, but stays only in the store: its lines are taken out of the
# log, which only its owner can read.
check "one-shot crash: the core's lines went over the console" yes "$([[ "$(grep -c '^:' "$tmp/oneshot-console")" -gt 5 ]] && echo yes || echo no)"
check "one-shot crash: none of them stay in the console log" 0 "$(grep -c '^:' "$home/vm/console.log")"
check "one-shot crash: the log says they were taken out" 1 "$(grep -c 'lines of a core file were taken out of this log' "$home/vm/console.log")"
check "one-shot crash: the rest of the log stays" 1 "$(grep -c "^crashing" "$home/vm/console.log")"
check "one-shot crash: the console log is private" 600 "$(stat -f %Lp "$home/vm/console.log")"
# Other lines on the console during the transfer (a child of the program still writing, a kernel
# message, even a word that is valid base64) are program output; the core arrives whole.
FAKE_QEMU=script FAKE_PROG=crash FAKE_CONSOLE_NOISE=1 run --json "$tmp/prog"
check "console noise during a core's transfer: the core is kept" yes "$([[ "$(core_field id)" != null ]] && echo yes || echo "no: $(core_field skipped)")"
check "console noise during a core's transfer: it arrives intact" same "$(same_file "$tmp/last-core" "$home/cores/$(core_field id)/core")"
check "console noise during a core's transfer: the noise is output" "$(printf 'crashing\nnoise 2\nhello\nAAAA')" "$(json_field stdout | head -4)"
# A program can print the markers itself: what it sends is kept only if it is a core file, and a
# size beyond the console's limit isn't even read.
before="$(core_ids)"
FAKE_QEMU=script FAKE_PROG=spoof:notcore run --json "$tmp/prog"
check "a program that fakes a core: its own status" "0 null" "$status $(json_field signal)"
check "a program that fakes a core: not kept" "null what arrived isn't a core file" "$(core_field id) $(core_field skipped)"
check "a program that fakes a core: nothing in the store" "$before" "$(core_ids)"
FAKE_QEMU=script FAKE_PROG=spoof:huge run --json "$tmp/prog"
check "a program that fakes a huge core: refused" "null it was larger than the console may bring (95367.4 MB)" "$(core_field id) $(core_field skipped)"
check "a program that fakes a huge core: its lines aren't output" spoofed "$(json_field stdout)"
check "a program that fakes a huge core: nothing in the store" "$before" "$(core_ids)"
# QNX_MAC_CORE_STORE puts the store elsewhere (the tests' own store, say): the core goes there, and
# qnx-mac core reads it.
before="$(core_ids)"
QNX_MAC_CORE_STORE="$tmp/other store" FAKE_QEMU=script FAKE_PROG=crash run --json "$tmp/prog"
check "QNX_MAC_CORE_STORE: the core is kept there" "$tmp/other store/$(core_field id)/core" "$(core_field path)"
check "QNX_MAC_CORE_STORE: the file is there" yes "$([[ -f "$tmp/other store/$(core_field id)/core" ]] && echo yes || echo no)"
check "QNX_MAC_CORE_STORE: nothing in QNX_MAC_HOME's store" "$before" "$(core_ids)"
QNX_MAC_HOME="$home" QNX_MAC_CORE_STORE="$tmp/other store" "$root/bin/qnx-mac" core list --json >"$tmp/out" 2>/dev/null
check "QNX_MAC_CORE_STORE: core list reads it" "$tmp/other store" "$(json_field store)"
rm -rf "$tmp/other store"
FAKE_QEMU=script FAKE_PROG=crash run "$tmp/prog"
check "one-shot crash, plain: the status line" 1 "$(grep -c '^qnx-mac: exit status 139 (SIGSEGV) after' "$tmp/err")"
check "one-shot crash, plain: says where the core is" 1 "$(grep -cE '^qnx-mac: core file kept as prog-[0-9-]+ \([0-9]+ KB\): qnx-mac core show prog-[0-9-]+$' "$tmp/err")"
check "one-shot crash, plain: the output is the program's" crashing "$(cat "$tmp/out")"
# A status of 139 with no core is only probably a signal.
FAKE_QEMU=script FAKE_PROG=exit:139 run --json "$tmp/prog"
check "one-shot 139 without a core: core null" "139 null status" "$status $(json_field core) $(json_field signal_source)"
FAKE_QEMU=script FAKE_PROG=exit:0 run --json "$tmp/prog"
check "one-shot success: no core, no signal" "0 null null" "$status $(json_field core) $(json_field signal_source)"
# A program that a stop signal stopped: QNX's ksh returns 0 from wait, and its jobs name the signal.
# The run reports it as killed by that signal (128 + QNX's number), says so, and the script ends it.
for pair in STOP:151 TSTP:152 TTIN:154 TTOU:155; do
  rm -f "$tmp/fake-jobs"
  FAKE_QEMU=script FAKE_PROG="stop:${pair%%:*}" run --json "$tmp/prog"
  check "one-shot, stopped by SIG${pair%%:*}: its status, signal and source" "${pair#*:} false SIG${pair%%:*} stop stopping" \
    "$status $(json_field ok) $(json_field signal) $(json_field signal_source) $(json_field stdout)"
done
rm -f "$tmp/fake-jobs"
FAKE_QEMU=script FAKE_PROG=stop:STOP run "$tmp/prog"
check "one-shot, stopped: says so" "151 qnx-mac: exit status 151 (SIGSTOP) after
qnx-mac: the program was stopped by SIGSTOP (by itself or another process), so qnx-mac ended it as soon as it stopped" \
  "$status $(grep -E '^qnx-mac: (exit status|the program was stopped)' "$tmp/err" | sed 's/after [0-9.]*s$/after/')"
rm -f "$tmp/fake-jobs"
FAKE_QEMU=script FAKE_PROG=exit:151 run --json "$tmp/prog"
check "one-shot exit 151 of its own: not a stop" "151 SIGSTOP status" "$status $(json_field signal) $(json_field signal_source)"
# --no-core, a core too large for the console, and a transfer cut short: the program's status, and why.
before="$(core_ids)"
FAKE_QEMU=script FAKE_PROG=crash run --json --no-core "$tmp/prog"
check "one-shot --no-core: skipped" "139 null --no-core core" "$status $(core_field id) $(core_field skipped) $(json_field signal_source)"
check "one-shot --no-core: nothing kept" "$before" "$(core_ids)"
FAKE_QEMU=script FAKE_PROG=crash run --no-core "$tmp/prog"
check "one-shot --no-core, plain: nothing said about a core" "" "$(grep core "$tmp/err")"
QNX_MAC_CORE_CONSOLE_MAX=0 FAKE_QEMU=script FAKE_PROG=crash run --json "$tmp/prog"
check "one-shot core too large: the status" 139 "$status"
check "one-shot core too large: says why" "larger than 0 MB gzipped" "$(core_field skipped | cut -c1-24)"
check "one-shot core too large: nothing kept" "$before" "$(core_ids)"
FAKE_QEMU=script FAKE_PROG=crash run --json "$tmp/prog"
cut="$(perl -e 'local $/; my $c = <STDIN>; my $i = index($c, "core-end"); print $i - 200' < "$tmp/oneshot-console")"
before="$(core_ids)"
FAKE_QEMU=script FAKE_CONSOLE_CUT="$cut" FAKE_PROG=crash run --json "$tmp/prog"
check "one-shot transfer cut short: the program's status" "139 false null" "$status $(json_field ok) $(json_field error)"
check "one-shot transfer cut short: says why" "its transfer over the console was cut short: QEMU stopped" "$(core_field skipped)"
check "one-shot transfer cut short: valid JSON" valid "$(valid_json "$tmp/out")"
check "one-shot transfer cut short: nothing kept" "$before" "$(core_ids)"
check "one-shot transfer cut short: no files left" "" "$(ls -d "$home"/vm/core.* 2>/dev/null)"

# A program that succeeds, with no reader left for the result: 141, as SIGPIPE gives, with nothing
# on standard error but what the run printed, and nothing left behind.
for mode in --json ""; do
  FAKE_QEMU=exit:0 run_closed $mode "$tmp/prog"
  check "one-shot ${mode:-plain}, stdout closed, the program succeeds: 141" 141 "$status"
  check "one-shot ${mode:-plain}, stdout closed: no Perl complaint" "" "$(grep -i 'flush\|broken pipe' "$tmp/err")"
  check "one-shot ${mode:-plain}, stdout closed: QEMU stopped" stopped "$(qemu_left)"
  check "one-shot ${mode:-plain}, stdout closed: lock removed" removed "$(lock)"
done
check "without --max-output, no *_omitted_bytes" null "$(json_field stdout_omitted_bytes)"
# --max-output reaches the console watcher; output within it is whole, and says nothing was left out.
FAKE_QEMU=exit:0 run --json --max-output 256 "$tmp/prog"
check "one-shot --max-output: the run's status" 0 "$status"
check "one-shot --max-output: short output is whole" "$(printf 'a\rb\n\xef\xbf\xbd\xef\xbf\xbd\nc\r')" "$(json_field stdout)"
check "one-shot --max-output: nothing omitted" "0 0 0" \
  "$(json_field output_omitted_bytes) $(json_field stdout_omitted_bytes) $(json_field stderr_omitted_bytes)"
for bad in 255 0 abc 1e9 9999999999999999; do
  run --json --max-output "$bad" "$tmp/prog"
  check "--max-output $bad: refused" "126 --max-output needs a whole number of bytes, at least 256" "$status $(json_field error)"
done

# The virtual devices: QEMU hands out the virtio slots in reverse order, and the image's fixed
# addresses need the disk, the network and the random number generator in that order.
devices="$(grep -E '^virtio-(blk|net|rng)-device' "$tmp/qemu-args" | sed 's/,.*//')"
check "devices in slot order" "$(printf '%s\n' virtio-blk-device virtio-net-device virtio-rng-device)" "$devices"
check "the network is isolated" 1 "$(grep -c '^user,id=net0,restrict=on$' "$tmp/qemu-args")"
# QEMU rewrites a .vmdk descriptor on every boot; the flat disk it points at is read as raw instead.
check "the disk is read as raw" 1 "$(grep -c "^file=$home/vm/image/output/disk-qemu,format=raw," "$tmp/qemu-args")"
check "no -nic none" "" "$(grep -x -- '-nic' "$tmp/qemu-args")"

# The payload: its own directory, and arguments that the C preprocessor or $(...) would change.
# shellcheck disable=SC2016  # $HOME and the backticks are meant literally
args=("it's __BIN_PATH__" $'cont\\\nnext' $'line1\n#define FOO bar' $'trail\n' '' '$HOME `x` *')
FAKE_QEMU=exit:0 run "$tmp/prog" "${args[@]}"
snippets="$home/vm/image/local/snippets"
check "the program goes in /system/qnx-mac" 1 "$(grep -c "^\[perms=755\] qnx-mac/prog=/tmp/qnx-mac-vm/payload/prog$" "$snippets/system_files.custom")"
check "no arguments in the preprocessed snippet" "" "$(grep -e BIN_PATH -e define "$snippets/post_start.custom")"
check "arguments reach the command line verbatim" "$(printf '[%s]\n' /system/qnx-mac/prog "${args[@]}")" \
  "$(sed -n '/^exec <\/dev\/null/,/^) &$/p' "$home/vm/payload/.qnx-mac-run" | sed -e '1d' -e '$d' -e "s|^exec /bin/sh -c '[^']*' sh |printf '[%s]\\\\n' |" | /bin/sh)"
# A library installed with --file is next to the program, where QNX's loader doesn't look.
check "the install directory goes on the library path" /system/qnx-mac:/other \
  "$(LD_LIBRARY_PATH=/other /bin/sh -c "$(sed -n '2,3p' "$home/vm/payload/.qnx-mac-run"); printf %s \"\$LD_LIBRARY_PATH\"")"
check "the library path is set when it was empty" /system/qnx-mac \
  "$(env -u LD_LIBRARY_PATH /bin/sh -c "$(sed -n '2,3p' "$home/vm/payload/.qnx-mac-run"); printf %s \"\$LD_LIBRARY_PATH\"")"

# dumper, which writes core files, is restarted with -I and -H by a script copied into the image as it
# is, before the program starts.
check "the dumper script goes in the one-shot image" 1 \
  "$(grep -c '^\[perms=755\] etc/qnx-mac/dumper.sh=/tmp/qnx-mac-vm/image-files/dumper.sh$' "$snippets/system_files.custom")"
# shellcheck disable=SC2016  # the script's own text
check "the dumper script is written" 1 "$(grep -c '^dumper \$options' "$home/vm/image-files/dumper.sh")"
check "dumper is restarted before the program starts" "sh /system/etc/qnx-mac/dumper.sh" \
  "$(grep -B1 '^echo "qnx-mac-[0-9a-f]* start"$' "$snippets/post_start.custom" | head -1)"
# The script itself, on the Mac, with stand-ins for QNX's pidin, dumper and waitfor: it keeps the
# running dumper's options, adds -I and -H 128M unless they are there, and stops the old dumper
# first. Usage: dumper_restart <the running dumper's command line, or nothing>
mkdir -p "$tmp/dumper-bin"
cat > "$tmp/dumper-bin/pidin" <<'EOF2'
#!/bin/sh
echo "     pid Arguments"
[ -z "$FAKE_DUMPER" ] || echo "  $(cat "$FAKE_DIR/old-dumper-pid") $FAKE_DUMPER "
echo "  4242 sshd -f x "
EOF2
# The stand-in dumper records its options, and starts (/proc/dumper appears) unless FAKE_DUMPER_REJECT
# says to refuse -H, as a dumper that doesn't know it would.
cat > "$tmp/dumper-bin/dumper" <<'EOF2'
#!/bin/sh
echo "$*" >> "$FAKE_DIR/new-dumper"
case " $* " in (*" -H "*) [ -z "$FAKE_DUMPER_REJECT" ] || exit 1 ;; esac
touch "$FAKE_DIR/dumper-up"
EOF2
cat > "$tmp/dumper-bin/waitfor" <<'EOF2'
#!/bin/sh
i=0
while [ ! -e "$FAKE_DIR/dumper-up" ] && [ $i -lt 10 ]; do sleep 0.1; i=$((i + 1)); done
[ -e "$FAKE_DIR/dumper-up" ]
EOF2
chmod +x "$tmp/dumper-bin/"*
dumper_restart() {
  rm -f "$tmp/new-dumper" "$tmp/dumper-up"
  # Not a job of this shell's, which would report it killed.
  (sleep 30 >/dev/null 2>&1 & echo $! > "$tmp/old-dumper-pid")
  FAKE_DUMPER="$1" PATH="$tmp/dumper-bin:$PATH" /bin/sh "$home/vm/image-files/dumper.sh" 2>"$tmp/dumper-err"
  sleep 0.2
  local old
  old="$(cat "$tmp/old-dumper-pid")"
  if kill -0 "$old" 2>/dev/null; then echo "old dumper still running"; kill "$old"; fi
  cat "$tmp/new-dumper" 2>/dev/null || echo "no dumper started"
}
check "dumper restart: the image's options kept, -I and -H added" \
  "-U 30:30 -d /data/var/dumper -M 1000 -D cores -I -H 128M" \
  "$(dumper_restart "dumper -U 30:30 -d /data/var/dumper -M 1000 -D cores")"
check "dumper restart: -I and -H already there are kept as they are" "-d /data/var/dumper -I -H 64M" \
  "$(dumper_restart "/proc/boot/dumper -d /data/var/dumper -I -H 64M")"
check "dumper restart: a missing -d is added" "-U 30:30 -d /data/var/dumper -I -H 128M" \
  "$(dumper_restart "dumper -U 30:30")"
check "dumper restart: no dumper running starts one" "-U 30:30 -d /data/var/dumper -M 1000 -D cores -I -H 128M" \
  "$(dumper_restart "" | grep -v 'old dumper')"
# A dumper that refuses the options: the image's own dumper runs again, and the console says why.
check "dumper restart refused: the image's options again" "$(printf '%s\n' "-U 30:30 -d /data/var/dumper -I -H 128M" "-U 30:30 -d /data/var/dumper")" \
  "$(FAKE_DUMPER_REJECT=1 dumper_restart "dumper -U 30:30 -d /data/var/dumper")"
check "dumper restart refused: the console says so" 1 "$(grep -c "^qnx-mac: dumper didn't start with -U 30:30 -d /data/var/dumper -I -H 128M; it runs with the image's own options again" "$tmp/dumper-err")"

# --env: the variables reach the program as given, whatever the characters, and change nothing for the
# shell that reports its status. The scripts run here with a stand-in that prints them.
cat > "$tmp/show-env" <<'EOF2'
#!/bin/sh
printf '[%s]\n' "${E1-unset}" "${E2-unset}" "${E3-unset}" "${E4-unset}" "$LD_LIBRARY_PATH"
EOF2
chmod +x "$tmp/show-env"
# shellcheck disable=SC2016  # $HOME and the backticks are meant literally
envs=(E1=1 'E2=two words' 'E3=it'"'"'s $HOME `x` "q" a=b' $'E4=line1\nline2\n')
# shellcheck disable=SC2016  # literal
expected_env="$(printf '[%s]\n' 1 'two words' 'it'"'"'s $HOME `x` "q" a=b' $'line1\nline2\n' /system/qnx-mac)"
# Runs the program's script from the payload with the stand-in for the program and the status file in
# $tmp, and prints what the stand-in printed.
payload_env() {
  sed -e "s#'/system/qnx-mac/prog'#'$tmp/show-env'#" -e "s#/tmp/.qnx-mac-#$tmp/oneshot-#g" \
    "$home/vm/payload/.qnx-mac-run" > "$tmp/payload-run"
  # Without the line that says the program ended, which watch-console.pl reads.
  env -u LD_LIBRARY_PATH -u E1 /bin/sh "$tmp/payload-run" 2>&1 | grep -v '^qnx-mac-[0-9a-f]* ended '
}
for mode in "" --json; do
  FAKE_QEMU=exit:0 run $mode --env "${envs[0]}" --env "${envs[1]}" --env "${envs[2]}" --env "${envs[3]}" "$tmp/prog"
  check "one-shot ${mode:-plain} --env: the run's status" 0 "$status"
  if [[ -z "$mode" ]]; then
    check "one-shot plain --env: the variables reach the program intact" "$expected_env" "$(payload_env)"
  else
    # With --json, standard output goes through a filter only on QNX's console; here the script's own
    # output is the program's.
    check "one-shot --json --env: the variables reach the program intact" "$expected_env" "$(payload_env | sed "s/^qnx-mac-[0-9a-f]* err //")"
  fi
done
FAKE_QEMU=exit:0 run --json --env PATH=/nonexistent --env IFS=x "$tmp/prog"
payload_env >/dev/null
env -u E1 /bin/sh "$tmp/payload-run" >/dev/null 2>&1
check "one-shot --env PATH and IFS: the script still reports the program's status" 0 "$?"
FAKE_QEMU=exit:0 run --env LD_LIBRARY_PATH=/mine:/other "$tmp/prog"
check "one-shot --env LD_LIBRARY_PATH: after the install directory" "[/system/qnx-mac:/mine:/other]" "$(payload_env | sed -n 5p)"
FAKE_QEMU=exit:0 run "$tmp/prog"
check "without --env, the script has no export for the program" "" "$(grep 'export E\|; exec' "$home/vm/payload/.qnx-mac-run")"
# What can't be passed is refused before anything is built, with a message saying why.
for bad in NOEQUALS =x 1A=x A-B=x 'A B=x' 'é=x'; do
  run --json --env "$bad" "$tmp/prog"
  error="$(json_field error)"
  [[ "$error" != --env* ]] || error=refused
  check "--env $bad: refused" "126 refused" "$status $error"
done
check "--env without a name: says so" "--env =x has no name before the =" "$(run --json --env =x "$tmp/prog"; json_field error)"
run --json --env
check "--env without a value: refused" "126 --env needs NAME=VALUE" "$status $(json_field error)"
check "a refused --env builds no image" "" "$(cat "$tmp/docker-args" 2>/dev/null)"

# --memcheck in a one-shot run: the program, and only it, gets librcheck's variables (the run's script
# runs here, with the fake standing in for a program under librcheck); its events come back over the
# console and are reported; librcheck's lines are taken out of its standard error, and nothing else.
# A field of the result's memcheck object: a Perl expression on $m, single-quoted where it is given
# (shellcheck's SC2016 is disabled at each use). Usage: mc <expression>
mc() {
  perl -MJSON::PP -e 'local $/; my $m = JSON::PP->new->utf8->decode(<STDIN>)->{memcheck}; my $v = eval $ARGV[0];
    print JSON::PP::is_bool($v) ? ($v ? "true" : "false") : $v // "null"' "$1" < "$tmp/out" 2>&1
}
rcheck_env() { tr '\n' ' ' < "$tmp/rcheck-env" 2>/dev/null | sed 's/ $//'; }
events="$tmp/oneshot-memcheck.events"
oneshot_env="LD_PRELOAD=librcheck.so MALLOC_CKACCESS=1 MALLOC_CKALLOC=1 MALLOC_DUMP_LEAKS=1 MALLOC_EVENTBTDEPTH=20 MALLOC_FILE=$events MALLOC_TRACEBTDEPTH=20 MALLOC_VERBOSE=1"
rm -f "$tmp/rcheck-env"
FAKE_QEMU=script FAKE_PROG=rcheck:errors run --json --memcheck "$tmp/prog"
check "one-shot --memcheck: the program's status" "0 true" "$status $(json_field ok)"
check "one-shot --memcheck: librcheck's variables" "$oneshot_env" "$(rcheck_env)"
check "one-shot --memcheck: the variables are set as the program starts, not for the shell" "0 1" \
  "$(grep -c 'export.*LD_PRELOAD' "$home/vm/payload/.qnx-mac-run") $(grep -c "^( exec /bin/sh -c '.*' sh /system/bin/env 'LD_PRELOAD=librcheck.so' 'MALLOC_FILE=/tmp/.qnx-mac-memcheck.events' " "$home/vm/payload/.qnx-mac-run")"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck: the findings" "1 1 100 memset main report" \
  "$(mc '"$m->{error_count} $m->{leak_count} $m->{leaked_bytes} $m->{errors}[0]{function} $m->{errors}[0]{stack}[0]{function} $m->{mode}"')"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck: librcheck's per-call events aren't findings, all events understood" "0 true" "$(mc '$m->{unparsed_events} . " " . ($m->{complete} ? "true" : "false")')"
check "one-shot --memcheck: librcheck's lines are taken out of stderr, and only they" "$(printf 'MALLOC_VERBOSE=12\nthe program'"'"'s own error')" "$(json_field stderr)"
check "one-shot --memcheck: stdout is the program's" "the program's own output" "$(json_field stdout)"
check "one-shot --memcheck: the events file is gone from QNX" "" "$(ls "$events"* 2>/dev/null)"
check "one-shot --memcheck: no UBSan reports" null "$(json_field ubsan)"
FAKE_QEMU=script FAKE_PROG=rcheck:errors run --memcheck "$tmp/prog"
check "one-shot plain --memcheck: the summary after the status line" \
  "$(printf '%s\n' 'qnx-mac: memcheck found 1 error and 1 leak (100 bytes)' '  error: in memset: pointer points to heap but not to a user writable area (a 32-byte block from malloc)' '    #0 main')" \
  "$(sed -n '/^qnx-mac: exit status 0 after/,$p' "$tmp/err" | sed -n '2,4p')"
check "one-shot plain --memcheck: librcheck's lines are out of the console's output" "0 1 1" \
  "$(grep -cE '^(MALLOC_(VERBOSE=1|EVENTFILE=.*|DUMP_LEAKS=1)|info: rcheck, dumping memory leaks\.\.\.)$' "$tmp/out") $(grep -c '^MALLOC_VERBOSE=12$' "$tmp/out") $(grep -c "^the program's own error$" "$tmp/out")"
# --memcheck-status: a status for findings when the program exited 0, and only then.
FAKE_QEMU=script FAKE_PROG=rcheck:errors run --json --memcheck --memcheck-status 3 "$tmp/prog"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck-status 3, with findings: 3" "3 3 false true" "$status $(json_field exit_code) $(json_field ok) $(mc '$m->{status_applied}')"
FAKE_QEMU=script FAKE_PROG=rcheck:clean run --json --memcheck --memcheck-status 3 "$tmp/prog"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck-status 3, nothing found: 0" "0 0 0 false" "$status $(mc '"$m->{error_count} $m->{leak_count}"') $(mc '$m->{status_applied}')"
FAKE_QEMU=script FAKE_PROG=rcheck:exit5 run --json --memcheck --memcheck-status 3 "$tmp/prog"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck-status 3, the program exited 5: 5" "5 false" "$status $(mc '$m->{status_applied}')"
FAKE_QEMU=script FAKE_PROG=rcheck:errors run --memcheck --memcheck-status 3 "$tmp/prog"
check "one-shot plain --memcheck-status: the status line is the program's, then says why 3" "3 1 1" \
  "$status $(grep -c '^qnx-mac: exit status 0 after' "$tmp/err") $(grep -c "^qnx-mac: exiting with 3 (--memcheck-status), for memcheck's findings$" "$tmp/err")"
# A user's own LD_PRELOAD goes after librcheck's, and their MALLOC_ settings win, their lines filtered too.
FAKE_QEMU=script FAKE_PROG=rcheck:errors run --json --memcheck --env LD_PRELOAD=libmine.so --env MALLOC_CKACCESS=0 --env OTHER=x "$tmp/prog"
check "one-shot --memcheck --env: LD_PRELOAD after librcheck, the user's MALLOC_CKACCESS" \
  "LD_PRELOAD=librcheck.so:libmine.so MALLOC_CKACCESS=0 MALLOC_CKALLOC=1 MALLOC_DUMP_LEAKS=1 MALLOC_EVENTBTDEPTH=20 MALLOC_FILE=$events MALLOC_TRACEBTDEPTH=20 MALLOC_VERBOSE=1" "$(rcheck_env)"
check "one-shot --memcheck --env: the user's MALLOC_CKACCESS line is librcheck's too" "$(printf 'MALLOC_VERBOSE=12\nthe program'"'"'s own error')" "$(json_field stderr)"
check "one-shot --memcheck --env: the user's other variables are exported as before" 1 "$(grep -c "export .*OTHER='x'" "$home/vm/payload/.qnx-mac-run")"
FAKE_QEMU=script FAKE_PROG=rcheck:errors run --json --memcheck=abort --memcheck-stacks "$tmp/prog"
check "one-shot --memcheck=abort --memcheck-stacks: MALLOC_ACTION=1, MALLOC_START_TRACING=1" \
  "LD_PRELOAD=librcheck.so MALLOC_ACTION=1 MALLOC_CKACCESS=1 MALLOC_CKALLOC=1 MALLOC_DUMP_LEAKS=1 MALLOC_EVENTBTDEPTH=20 MALLOC_FILE=$events MALLOC_START_TRACING=1 MALLOC_TRACEBTDEPTH=20 MALLOC_VERBOSE=1" "$(rcheck_env)"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck=abort --memcheck-stacks: the mode, and the lines that come with them filtered" "abort true MALLOC_VERBOSE=12" \
  "$(mc '"$m->{mode} " . ($m->{stacks} ? "true" : "false")') $(json_field stderr | head -1)"
FAKE_QEMU=script FAKE_PROG=rcheck:errors run --json --memcheck=leaks --env MALLOC_EVENTBTDEPTH=8 "$tmp/prog"
check "one-shot --memcheck=leaks: the checks of calls off, the user's depth" \
  "LD_PRELOAD=librcheck.so MALLOC_CKACCESS=0 MALLOC_CKALLOC=0 MALLOC_DUMP_LEAKS=1 MALLOC_EVENTBTDEPTH=8 MALLOC_FILE=$events MALLOC_TRACEBTDEPTH=20 MALLOC_VERBOSE=1" "$(rcheck_env)"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck=leaks: the mode, the lines filtered" "leaks MALLOC_VERBOSE=12" "$(mc '$m->{mode}') $(json_field stderr | head -1)"
FAKE_QEMU=script FAKE_PROG=rcheck:none run --json --memcheck "$tmp/prog"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck, no events written: said, not fatal" "0 yes" "$status $(mc '$m->{error} =~ /librcheck wrote no events/ ? "yes" : $m->{error}')"
FAKE_QEMU=script FAKE_PROG=rcheck:errors run --json --memcheck --env MALLOC_FILE=/tmp/mine.events "$tmp/prog"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck --env MALLOC_FILE: said why there's nothing" "0 yes" "$status $(mc '$m->{error} =~ /--env MALLOC_FILE=\/tmp\/mine\.events sends librcheck.s events there/ ? "yes" : $m->{error}')"
rm -f /tmp/mine.events
# The console brings at most 1 MB of events (after the per-call ones are left out): the rest is cut,
# and the result says so.
FAKE_QEMU=script FAKE_PROG=rcheck:big FAKE_RCHECK_LEAKS=15000 run --json --memcheck "$tmp/prog"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck, 1.4 MB of events: cut at 1 MB, and said" "0 true yes yes" \
  "$status $(mc '$m->{truncated}') $(mc '$m->{leak_count} > 10000 && $m->{leak_count} < 15000 ? "yes" : $m->{leak_count}') $(mc '$m->{error} =~ /larger than 1.0 MB/ ? "yes" : $m->{error}')"
check "one-shot --memcheck, cut: the program's status and output are unharmed" "the program's own output" "$(json_field stdout)"
# What came over the console is checked: gzip data that isn't the size announced is damaged.
FAKE_BASE64_DROP=1 FAKE_QEMU=script FAKE_PROG=rcheck:errors run --json --memcheck "$tmp/prog"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck, a line of the events lost: damaged, by its size" "0 0 yes" \
  "$status $(mc '$m->{error_count}') $(mc '$m->{error} =~ /\Alibrcheck.s events arrived damaged over the console \([0-9]+ of [0-9]+ bytes\)\z/ ? "yes" : $m->{error}')"
# A crash: librcheck's handler catches the SIGSEGV and ends the program with SIGABRT. The status is
# the SIGSEGV's, as without --memcheck; the error in librcheck's unwinder is left out, the signal
# listed, the leaks not looked for, and librcheck's lines about its unwinder taken out of stderr.
FAKE_QEMU=script FAKE_PROG=rcheck:crash run --json --memcheck "$tmp/prog"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck, a crash: 139, SIGSEGV, from librcheck's event" "139 SIGSEGV memcheck SIGSEGV SIGABRT" \
  "$status $(json_field signal) $(json_field signal_source) $(mc '"$m->{signal} $m->{ended_by_signal}"')"
# shellcheck disable=SC2016  # a Perl expression
check "one-shot --memcheck, a crash: the signal the one error, the unwinder's left out, not complete" "1 15 1 false" \
  "$(mc '"$m->{error_count} $m->{errors}[0]{code} $m->{internal_error_count} " . ($m->{complete} ? "true" : "false")')"
check "one-shot --memcheck, a crash: librcheck's lines out of stderr" "$(printf 'MALLOC_VERBOSE=12\nthe program'"'"'s own error')" "$(json_field stderr)"
FAKE_QEMU=script FAKE_PROG=rcheck:crash run --memcheck "$tmp/prog"
check "one-shot plain --memcheck, a crash: the status line" 1 \
  "$(grep -c '^qnx-mac: exit status 139 (SIGSEGV, caught by librcheck, which ended the program with SIGABRT) after' "$tmp/err")"
FAKE_QEMU=script FAKE_PROG=rcheck:crash run --json "$tmp/prog"
check "one-shot, the same exit 134 without --memcheck: 134" "134 SIGABRT status" "$status $(json_field signal) $(json_field signal_source)"
# UBSan's reports become the result's ubsan, without --memcheck too, which then isn't in force, for a
# program built with UBSan's runtime (NEEDED libubsan.so.1), and only for one.
rm -f "$tmp/rcheck-env"
FAKE_QEMU=script FAKE_PROG=rcheck:ubsan QNX_MAC_SYSROOT="$build_sysroot" run --json "$tmp/ub/prog"
check "one-shot: UBSan's report" "src/ub.c 3 14 signed integer overflow: 2147483647 + 1 cannot be represented in type 'int'" \
  "$(perl -MJSON::PP -e 'local $/; my $u = decode_json(<STDIN>)->{ubsan}[0]; print "$u->{file} $u->{line} $u->{column} $u->{message}"' < "$tmp/out")"
check "one-shot without --memcheck: memcheck null, no librcheck" "null " "$(json_field memcheck) $(rcheck_env)"
check "one-shot without --memcheck: stderr whole" 3 "$(json_field stderr | grep -c .)"
FAKE_QEMU=script FAKE_PROG=rcheck:ubsan QNX_MAC_SYSROOT="$build_sysroot" run "$tmp/ub/prog"
check "one-shot plain: UBSan's reports are counted" 1 "$(grep -c '^qnx-mac: UBSan reported 1 runtime error (above)$' "$tmp/err")"
FAKE_QEMU=script FAKE_PROG=rcheck:ubsan run --json "$tmp/prog"
check "one-shot, a program without UBSan's runtime: its 'runtime error' lines aren't UBSan's" "null 3" "$(json_field ubsan) $(json_field stderr | grep -c .)"

# --coverage in a one-shot run: the program, and only it, gets LLVM_PROFILE_FILE, in a directory of
# QNX's /tmp; the run's script sends the profiles over the console after it, and removes them; on the
# Mac they go into the coverage directory, merged and summarised with llvm-cov.
# A field of the result's coverage object: a Perl expression on $c.
cov() {
  perl -MJSON::PP -e 'local $/; my $c = JSON::PP->new->decode(<STDIN>)->{coverage}; my $v = eval $ARGV[0];
    print defined $v ? (JSON::PP::is_bool($v) ? ($v ? "true" : "false") : $v) : "null"' "$1" < "$tmp/out" 2>/dev/null
}
# The summary llvm-cov gives for the macOS profile with the QNX binary's mapping, as the run should.
cov_lines="$("$llvm_bin/llvm-profdata" merge -o "$tmp/cov-mac/cov.profdata" "$FAKE_COVERAGE_PROFILE" &&
  "$llvm_bin/llvm-cov" export -summary-only "$tmp/cov/prog" -instr-profile="$tmp/cov-mac/cov.profdata" |
  perl -MJSON::PP -e 'local $/; my $t = decode_json(<STDIN>)->{data}[0]{totals}; print "$t->{lines}{count} $t->{lines}{covered} $t->{functions}{count} $t->{functions}{covered}"')"
# The checks below give Perl expressions in single quotes.
# shellcheck disable=SC2016
coverage_oneshot_checks() {
  covdir="$tmp/coverage out"
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$covdir" "$tmp/cov/prog"
  check "one-shot --coverage: the program's status, one profile, complete, no error" "0 true 1 true null null" \
    "$status $(json_field ok) $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{complete}') $(cov '$c->{error}') $(cov '$c->{warning}')"
  check "one-shot --coverage: the program's LLVM_PROFILE_FILE, in QNX's /tmp" "$tmp/oneshot-coverage/%m.profraw" "$(cat "$tmp/coverage-env")"
  check "one-shot --coverage: the variable is the program's alone" 1 "$(grep -c "export .*LLVM_PROFILE_FILE='/tmp/.qnx-mac-coverage/%m.profraw'" "$home/vm/payload/.qnx-mac-run")"
  check "one-shot --coverage: the profile, named after the program, in the directory" "yes" \
    "$(grep -qE "^$covdir/prog-[0-9]+-[0-9]+\.profraw$" <<<"$(cov '$c->{profiles}[0]')" && cmp -s "$(cov '$c->{profiles}[0]')" "$FAKE_COVERAGE_PROFILE" && echo yes)"
  check "one-shot --coverage: the directory, the merged profile, a copy of the binary" "$covdir $covdir/coverage.profdata yes" \
    "$(cov '$c->{dir}') $(cov '$c->{profdata}') $(cmp -s "$covdir/binaries/$(build_id "$tmp/cov/prog")/prog" "$tmp/cov/prog" && echo yes)"
  check "one-shot --coverage: the summary is llvm-cov's" "$cov_lines" \
    "$(cov '"$c->{summary}{lines}{count} $c->{summary}{lines}{covered} $c->{summary}{functions}{count} $c->{summary}{functions}{covered}"')"
  check "one-shot --coverage: the profiles are gone from QNX" "" "$(ls -d "$tmp/oneshot-coverage" 2>/dev/null)"
  check "one-shot --coverage: stdout is the program's" "the program's own output" "$(json_field stdout)"
  # The runs in a directory accumulate.
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$covdir" "$tmp/cov/prog"
  check "one-shot --coverage, a second run: two profiles in the directory, merged" "2 2" \
    "$(find "$covdir" -name '*.profraw' | wc -l | tr -d ' ') $("$llvm_bin/llvm-profdata" show --function=main "$covdir/coverage.profdata" | sed -n 's/^ *Function count: //p')"
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --coverage="$covdir" "$tmp/cov/prog"
  check "one-shot plain --coverage: the summary after the exit status" "1 1" \
    "$(grep -c '^qnx-mac: exit status 0 after' "$tmp/err") $(grep -cE "^qnx-mac: coverage: [0-9.]+% of [0-9]+ lines, [0-9]+ of [0-9]+ functions; qnx-mac coverage report '$covdir' for the details$" "$tmp/err")"
  FAKE_QEMU=script FAKE_PROG=coverage:two run --json --coverage="$tmp/cov-two" "$tmp/cov/prog"
  check "one-shot --coverage: a profile per module" 2 "$(cov 'scalar @{ $c->{profiles} }')"
  # The default directory is ./qnx-coverage, or QNX_MAC_COVERAGE.
  (cd "$tmp/cov" && FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage "$tmp/cov/prog")
  check "one-shot --coverage: ./qnx-coverage by default" "$tmp/cov/qnx-coverage 1" "$(cov '$c->{dir}') $(cov 'scalar @{ $c->{profiles} }')"
  (cd "$tmp/cov" && QNX_MAC_COVERAGE="$tmp/cov-env" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json "$tmp/cov/prog")
  check "one-shot: QNX_MAC_COVERAGE turns coverage on, into its directory" "$tmp/cov-env 1" "$(cov '$c->{dir}') $(cov 'scalar @{ $c->{profiles} }')"
  (cd "$tmp/cov" && QNX_MAC_COVERAGE="$tmp/cov-env" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage=mine "$tmp/cov/prog")
  check "one-shot: --coverage=<dir> wins over QNX_MAC_COVERAGE" "$tmp/cov/mine" "$(cov '$c->{dir}')"
  # A crash: no profile in plain mode, and what keeps the counts.
  FAKE_QEMU=script FAKE_PROG=coverage:crash run --json --no-core --coverage="$tmp/cov-crash" "$tmp/cov/prog"
  check "one-shot --coverage, a crash: 139, no profile, not complete, the way to keep the counts" "139 0 false yes" \
    "$status $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{complete}') $(cov '$c->{error} =~ /killed by SIGSEGV before it could write its profile: build with -fprofile-continuous and run with --coverage-continuous/ ? "yes" : $c->{error}')"
  FAKE_QEMU=script FAKE_PROG=coverage:none run --json --coverage="$tmp/cov-none" "$tmp/cov/prog"
  check "one-shot --coverage, no profile directory: why" "0 yes" "$status $(cov '$c->{error} =~ /profile runtime didn.t start/ ? "yes" : $c->{error}')"
  # Continuous mode: %c, for a binary built with -fprofile-continuous; one built without it runs in plain
  # mode, with a warning, since QNX's runtime would write nothing at all.
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-cont" --coverage-continuous "$tmp/cov/continuous/prog"
  check "one-shot --coverage-continuous: %c, continuous, the profile" "$tmp/oneshot-coverage/%c%m.profraw true 1 true" \
    "$(cat "$tmp/coverage-env") $(cov '$c->{continuous}') $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{complete}')"
  FAKE_QEMU=script FAKE_PROG=coverage:crash run --json --no-core --coverage-continuous --coverage="$tmp/cov-cont-crash" "$tmp/cov/prog"
  check "one-shot --coverage-continuous, a binary not built for it: plain mode, said" "$tmp/oneshot-coverage/%m.profraw false yes" \
    "$(cat "$tmp/coverage-env") $(cov '$c->{continuous}') $(cov '$c->{warning} =~ /wasn.t built with -fprofile-continuous, without which .* it runs in plain mode instead/ ? "yes" : $c->{warning}')"
  FAKE_QEMU=script FAKE_PROG=coverage:continuous-error run --json --coverage="$tmp/cov-cont-error" --env 'LLVM_PROFILE_FILE=%c%m.profraw' "$tmp/cov/prog"
  check "one-shot --coverage, %c the runtime refused: why there is nothing" "$tmp/oneshot-coverage/%c%m.profraw yes" \
    "$(cat "$tmp/coverage-env") $(cov '$c->{error} =~ /wasn.t built with -fprofile-continuous, which --coverage-continuous needs/ ? "yes" : $c->{error}')"
  # The person's own LLVM_PROFILE_FILE: a file name alone goes in the run's directory; a directory
  # elsewhere means nothing comes back.
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-user" --env 'LLVM_PROFILE_FILE=%p-%m.profraw' --env OTHER=x "$tmp/cov/prog"
  check "one-shot --coverage --env LLVM_PROFILE_FILE=<name>: in the run's directory, brought back" "$tmp/oneshot-coverage/%p-%m.profraw 1" \
    "$(cat "$tmp/coverage-env") $(cov 'scalar @{ $c->{profiles} }')"
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-user2" --env 'LLVM_PROFILE_FILE=/data/mine/%m.profraw' "$tmp/cov/prog"
  check "one-shot --coverage --env LLVM_PROFILE_FILE=<path>: theirs, and said that none comes back" "/data/mine/%m.profraw 0 yes" \
    "$(cat "$tmp/coverage-env") $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{error} =~ /brings back only those in its own directory/ ? "yes" : $c->{error}')"
  # A name of the person's own that can't come back: refused with the rule, before the VM boots.
  for name in 'a b %m.profraw' '.hidden-%m.profraw' "%m$(printf 'a%.0s' $(seq 1 240)).profraw" '%t%m.profraw'; do
    FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-names" --env "LLVM_PROFILE_FILE=$name" "$tmp/cov/prog"
    check "one-shot --coverage --env LLVM_PROFILE_FILE=${name:0:24}: refused before the boot, with the rule" "126 yes no" \
      "$status $(grep -q 'come back only with names of letters, digits and . _ % + -, not starting with a dot, of at most 255 bytes' <<<"$(json_field error)" && echo yes) $([[ -e "$tmp/qemu-pid" ]] && echo yes || echo no)"
  done
  # A coverage directory, or its binaries/, that can't be written: refused before the VM boots.
  mkdir -p "$tmp/cov-ro" "$tmp/cov-ro-bin/binaries"
  chmod 555 "$tmp/cov-ro" "$tmp/cov-ro-bin/binaries"
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-ro" "$tmp/cov/prog"
  check "one-shot --coverage into a directory that can't be written: 126 before the boot, why" "126 yes no" \
    "$status $(grep -q "can't write in the coverage directory $tmp/cov-ro: the profiles and the binaries they need go there" <<<"$(json_field error)" && echo yes) $([[ -e "$tmp/qemu-pid" ]] && echo yes || echo no)"
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-ro-bin" "$tmp/cov/prog"
  check "one-shot --coverage, its binaries/ can't be written: 126 before the boot, why" "126 yes no" \
    "$status $(grep -q "can't write in the coverage directory $tmp/cov-ro-bin (its binaries directory)" <<<"$(json_field error)" && echo yes) $([[ -e "$tmp/qemu-pid" ]] && echo yes || echo no)"
  chmod 755 "$tmp/cov-ro" "$tmp/cov-ro-bin/binaries"
  # What isn't a profile, or can't come back, is left out, and said.
  FAKE_QEMU=script FAKE_PROG=coverage:junk run --json --coverage="$tmp/cov-junk" "$tmp/cov/prog"
  check "one-shot --coverage: a file that isn't a profile is left out, the counts still complete" "1 true yes" \
    "$(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{complete}') $(cov '$c->{warning} =~ /1 file in the run.s profile directory on QNX wasn.t a profile/ ? "yes" : $c->{warning}')"
  FAKE_QEMU=script FAKE_PROG=coverage:badname run --json --coverage="$tmp/cov-badname" "$tmp/cov/prog"
  check "one-shot --coverage: a file with another kind of name is left out" "1 yes" \
    "$(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{warning} =~ /wasn.t a profile/ ? "yes" : $c->{warning}')"
  echo "the victim's own text" > "$tmp/victim"
  FAKE_QEMU=script FAKE_PROG=coverage:zlink run --json --coverage="$tmp/cov-zlink" "$tmp/cov/prog"
  check "one-shot --coverage: nothing is written through links the program left" "1 the victim's own text" \
    "$(cov 'scalar @{ $c->{profiles} }') $(cat "$tmp/victim")"
  rm -f "$tmp/oneshot-coverage.z" "$tmp/oneshot-coverage.gz"
  FAKE_QEMU=script FAKE_PROG=coverage:link run --json --coverage="$tmp/cov-link" "$tmp/cov/prog"
  check "one-shot --coverage: a link isn't followed" "1 null" "$(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{warning}')"
  QNX_MAC_COVERAGE_CONSOLE_MAX=1 FAKE_QEMU=script FAKE_PROG=coverage:big run --json --coverage="$tmp/cov-big" "$tmp/cov/prog"
  check "one-shot --coverage: profiles over QNX_MAC_COVERAGE_CONSOLE_MAX are left out, and said" "0 1 false yes" \
    "$status $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{complete}') $(cov '$c->{warning} =~ /1 of the profiles was larger than the run may bring back \(1 MB gzipped\)/ ? "yes" : $c->{warning}')"
  # A profile in another LLVM's raw format, or with a header that makes no sense: left out as it
  # arrives, said, not complete.
  FAKE_QEMU=script FAKE_PROG=coverage:otherllvm run --json --coverage="$tmp/cov-otherllvm" "$tmp/cov/prog"
  check "one-shot --coverage: a profile from another LLVM's runtime is left out, said, not complete" "0 0 false yes" \
    "$status $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{complete}') $(cov '$c->{warning} =~ /1 of the profiles was written by the profile runtime of another LLVM version \(raw profile format version 10; Homebrew.s LLVM reads version \d+\) and was left out/ ? "yes" : $c->{warning}')"
  FAKE_QEMU=script FAKE_PROG=coverage:badheader run --json --coverage="$tmp/cov-badheader" "$tmp/cov/prog"
  check "one-shot --coverage: a profile whose header makes no sense: damaged, left out" "0 0 false yes" \
    "$status $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{complete}') $(cov '$c->{warning} =~ /1 of the profiles arrived damaged/ ? "yes" : $c->{warning}')"
  # A profile of the run's own that arrives whole but can't be read: kept, said, not complete.
  FAKE_QEMU=script FAKE_PROG=coverage:cut run --json --coverage="$tmp/cov-cut" "$tmp/cov/prog"
  check "one-shot --coverage: the run's own profile can't be read: said, not complete" "0 1 false yes" \
    "$status $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{complete}') $(cov '$c->{warning} =~ /1 profile is damaged and was left out: prog-[0-9-]+\.profraw \(/ ? "yes" : $c->{warning}')"
  # A directory that holds a profile that can't be read: the run says so, and its own counts are whole.
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-unreadable" "$tmp/cov/prog"
  head -c 100 "$(cov '$c->{profiles}[0]')" > "$tmp/cov-unreadable/cut.profraw"
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-unreadable" "$tmp/cov/prog"
  check "one-shot --coverage: the directory's damaged profile is left out of the summary, and said" "1 true yes $cov_lines" \
    "$(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{complete}') $(cov '$c->{warning} =~ /1 profile is damaged and was left out: cut\.profraw \(.+\); qnx-mac coverage clean removes them/ ? "yes" : $c->{warning}') $(cov '"$c->{summary}{lines}{count} $c->{summary}{lines}{covered} $c->{summary}{functions}{count} $c->{summary}{functions}{covered}"')"
  FAKE_BASE64_DROP=1 FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-damaged" "$tmp/cov/prog"
  check "one-shot --coverage, a line of the profile lost: damaged, left out" "0 0 yes" \
    "$status $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{warning} =~ /arrived damaged/ ? "yes" : $c->{warning}')"
  # Builds: each binary is kept under its build ID, and a program is the path it ran from. Two
  # programs of one name from two directories, into one directory: both are kept and reported.
  FAKE_COVERAGE_PROFILE="$tmp/cov/same/a/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-same" "$tmp/cov/same/a/prog"
  FAKE_COVERAGE_PROFILE="$tmp/cov/same/b/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-same" "$tmp/cov/same/b/prog"
  check "one-shot --coverage: two programs of one name: both kept, under their build IDs, no warning" "2 yes yes null" \
    "$(find "$tmp/cov-same/binaries" -type f -name prog | wc -l | tr -d ' ') $([[ -f "$tmp/cov-same/binaries/$(build_id "$tmp/cov/same/a/prog")/prog" ]] && echo yes) $([[ -f "$tmp/cov-same/binaries/$(build_id "$tmp/cov/same/b/prog")/prog" ]] && echo yes) $(cov '$c->{warning}')"
  QNX_MAC_HOME="$home" "$root/bin/qnx-mac" coverage report "$tmp/cov-same" --format lcov > "$tmp/cov-same.lcov" 2>/dev/null
  check "one-shot --coverage: two programs of one name: the report has both" "FNDA:1,cov.c:twice FNDA:1,other.c:doubled" \
    "$(grep -E '^FNDA:[0-9]+,.*(twice|doubled)$' "$tmp/cov-same.lcov" | sort | tr '\n' ' ' | sed 's/ $//')"
  # A program rebuilt with a condition changed, its function's hash the same: the earlier build's two
  # profiles are left out of the counts, kept, and said; its copy goes.
  cp "$tmp/cov/same/a/prog" "$tmp/cov/same/a/prog.profraw" "$tmp/cov/rebuilt/"
  old_id="$(build_id "$tmp/cov/rebuilt/prog")"
  for i in 1 2; do
    FAKE_COVERAGE_PROFILE="$tmp/cov/rebuilt/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-rebuilt" "$tmp/cov/rebuilt/prog"
  done
  cov_build "$tmp/cov/rebuilt" "$tmp/cov/rebuilt/changed.c" || exit 1
  FAKE_COVERAGE_PROFILE="$tmp/cov/rebuilt/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-rebuilt" "$tmp/cov/rebuilt/prog"
  check "one-shot --coverage, a rebuilt program: another build ID" yes "$([[ -n "$old_id" && "$(build_id "$tmp/cov/rebuilt/prog")" != "$old_id" ]] && echo yes)"
  check "one-shot --coverage, a rebuilt program: the earlier build's profiles left out, said, kept" "yes 3 1" \
    "$(cov '$c->{warning} =~ m{\A2 profiles from an earlier build of \S+/cov/rebuilt/prog were left out; qnx-mac coverage clean removes them\z} ? "yes" : $c->{warning}') $(find "$tmp/cov-rebuilt" -maxdepth 1 -name '*.profraw' | wc -l | tr -d ' ') $("$llvm_bin/llvm-profdata" show --function=main "$tmp/cov-rebuilt/coverage.profdata" | sed -n 's/^ *Function count: //p')"
  check "one-shot --coverage, a rebuilt program: only the latest build's copy is kept" "$(build_id "$tmp/cov/rebuilt/prog")" \
    "$(cd "$tmp/cov-rebuilt/binaries" && find . -type f ! -name '.*' | sed 's|^\./||; s|/prog$||')"
  QNX_MAC_HOME="$home" "$root/bin/qnx-mac" coverage report "$tmp/cov-rebuilt" --format json > "$tmp/cov-rebuilt.json" 2>/dev/null
  check "coverage report, a rebuilt program: 0, the latest build's counts, the warning" "0 1 yes" \
    "$? $(perl -MJSON::PP -e 'local $/; my $r = decode_json(<STDIN>); my ($f) = grep { $_->{name} eq "main" } map { @{ $_->{functions} } } @{ $r->{files} }; print $f->{count}, " ", ($r->{warning} =~ m{2 profiles from an earlier build of \S+/cov/rebuilt/prog were left out} ? "yes" : $r->{warning} // "null")' < "$tmp/cov-rebuilt.json")"
  QNX_MAC_HOME="$home" "$root/bin/qnx-mac" coverage clean "$tmp/cov-rebuilt" > /dev/null 2>&1
  # A program rebuilt and not run since (ctest -R running one of three tests): its file is another
  # build than the one that last ran, so its profiles are left out, and said with its path, until it
  # runs again. Three programs of one structure (main's hash is the same) run, are all rebuilt with a
  # condition changed, and only the first runs: main's count is the first's new build's alone.
  real_tmp="$(cd "$tmp" && pwd -P)"
  n=0
  for t in a b c; do
    mkdir -p "$tmp/cov/ct/$t"
    sed "s/argc > 5/argc > 1$n/" "$tmp/cov/cov.c" > "$tmp/cov/ct/$t/test.c"
    n=$((n + 1))
    cov_build "$tmp/cov/ct/$t" "$tmp/cov/ct/$t/test.c" || exit 1
    FAKE_COVERAGE_PROFILE="$tmp/cov/ct/$t/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-ct" "$tmp/cov/ct/$t/prog"
  done
  for t in a b c; do
    sed -i '' 's/argc > 1\([0-9]\)/argc > 2\1/' "$tmp/cov/ct/$t/test.c"
    cov_build "$tmp/cov/ct/$t" "$tmp/cov/ct/$t/test.c" || exit 1
  done
  FAKE_COVERAGE_PROFILE="$tmp/cov/ct/a/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-ct" "$tmp/cov/ct/a/prog"
  check "one-shot --coverage, two programs rebuilt and not run since: their profiles left out, each said with its path" "yes yes yes 1" \
    "$(cov '$c->{warning} =~ m{\A1 profile from an earlier build of \S+/cov/ct/a/prog was left out; qnx-mac coverage clean removes them; } ? "yes" : $c->{warning}') $(for t in b c; do cov '$c->{warning} =~ m{\Q'"$real_tmp/cov/ct/$t/prog"'\E was rebuilt since it last ran: run it again \(or qnx-mac coverage clean\); its 1 profile was left out} ? "yes" : $c->{warning}'; printf ' '; done)$("$llvm_bin/llvm-profdata" show --function=main "$tmp/cov-ct/coverage.profdata" | sed -n 's/^ *Function count: //p')"
  QNX_MAC_HOME="$home" "$root/bin/qnx-mac" coverage report "$tmp/cov-ct" --format json > "$tmp/cov-ct.json" 2>/dev/null
  check "coverage report, programs rebuilt and not run since: 0, the run program's counts, said" "0 1 yes" \
    "$? $(perl -MJSON::PP -e 'local $/; my $r = decode_json(<STDIN>); my ($f) = grep { $_->{name} eq "main" } map { @{ $_->{functions} } } @{ $r->{files} }; print $f->{count}, " ", ($r->{warning} =~ /ct\/b\/prog was rebuilt since it last ran/ && $r->{warning} =~ /ct\/c\/prog was rebuilt since it last ran/ ? "yes" : $r->{warning} // "null")' < "$tmp/cov-ct.json")"
  # Run again, the rebuilt programs' new builds count, and nothing is said.
  for t in b c; do
    FAKE_COVERAGE_PROFILE="$tmp/cov/ct/$t/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-ct" "$tmp/cov/ct/$t/prog"
  done
  check "one-shot --coverage, the rebuilt programs run again: their new builds counted" "3" \
    "$("$llvm_bin/llvm-profdata" show --function=main "$tmp/cov-ct/coverage.profdata" | sed -n 's/^ *Function count: //p')"
  # A program whose file is gone keeps its latest build's counts.
  mv "$tmp/cov/ct/b/prog" "$tmp/cov/ct/b/prog.moved"
  FAKE_COVERAGE_PROFILE="$tmp/cov/ct/a/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-ct" "$tmp/cov/ct/a/prog"
  check "one-shot --coverage, a program whose file is gone: its latest build still counts, nothing said" "4 1 null" \
    "$("$llvm_bin/llvm-profdata" show --function=main "$tmp/cov-ct/coverage.profdata" | sed -n 's/^ *Function count: //p') $(cov 'my @p = $c->{warning} =~ m{1 profile from an earlier build of \S+/cov/ct/[abc]/prog was left out; qnx-mac coverage clean removes them}g; @p == 3 ? 1 : $c->{warning}') $(cov '$c->{warning} =~ m{ct/b/prog (?:was rebuilt|is older)} ? $c->{warning} : undef')"
  mv "$tmp/cov/ct/b/prog.moved" "$tmp/cov/ct/b/prog"
  # For cargo --json (its runner sets it), a run's warning leaves out what the directory's summary
  # says, which cargo's summary says once.
  QNX_MAC_COVERAGE_SUMMARY_WARNING=0 FAKE_COVERAGE_PROFILE="$tmp/cov/ct/a/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-ct" "$tmp/cov/ct/a/prog"
  check "one-shot --coverage, QNX_MAC_COVERAGE_SUMMARY_WARNING=0: the directory's warnings left out, its summary there" "null yes" \
    "$(cov '$c->{warning}') $(cov '$c->{summary}{lines}{count} > 0 ? "yes" : "no"')"
  # One binary run through a link and by its real path is one program: after a rebuild, the run
  # through the link is its earlier build, left out.
  mkdir -p "$tmp/cov/sym/real" "$tmp/cov/sym/link"
  cp "$tmp/cov/cov.c" "$tmp/cov/sym/real/sym.c"
  cov_build "$tmp/cov/sym/real" "$tmp/cov/sym/real/sym.c" || exit 1
  ln -s ../real/prog "$tmp/cov/sym/link/prog"
  FAKE_COVERAGE_PROFILE="$tmp/cov/sym/real/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-sym" "$tmp/cov/sym/link/prog"
  sed -i '' 's/argc > 5/argc > 9/' "$tmp/cov/sym/real/sym.c"
  cov_build "$tmp/cov/sym/real" "$tmp/cov/sym/real/sym.c" || exit 1
  FAKE_COVERAGE_PROFILE="$tmp/cov/sym/real/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-sym" "$tmp/cov/sym/real/prog"
  check "one-shot --coverage, a program run through a link, then rebuilt and run by its path: one program, its earlier build left out" "yes 1 1" \
    "$(cov '$c->{warning} =~ m{\A1 profile from an earlier build of \S+/cov/sym/real/prog was left out; qnx-mac coverage clean removes them\z} ? "yes" : $c->{warning}') $("$llvm_bin/llvm-profdata" show --function=main "$tmp/cov-sym/coverage.profdata" | sed -n 's/^ *Function count: //p') $(cut -f4 "$tmp/cov-sym/.qnx-coverage-builds" | sort -u | wc -l | tr -d ' ')"
  # Two programs built from one source, which is then edited, and only the first rebuilt and run: the
  # second is older than its source, so its counts are of code that is gone; they are left out, and
  # said, until it is built and run again.
  mkdir -p "$tmp/cov/shared/a" "$tmp/cov/shared/b"
  cp "$tmp/cov/cov.c" "$tmp/cov/shared/shared.c"
  for t in a b; do
    cov_build "$tmp/cov/shared/$t" "$tmp/cov/shared/shared.c" || exit 1
    FAKE_COVERAGE_PROFILE="$tmp/cov/shared/$t/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-shared" "$tmp/cov/shared/$t/prog"
  done
  sed -i '' 's/argc > 5/argc > 8/' "$tmp/cov/shared/shared.c"
  cov_build "$tmp/cov/shared/a" "$tmp/cov/shared/shared.c" || exit 1
  FAKE_COVERAGE_PROFILE="$tmp/cov/shared/a/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-shared" "$tmp/cov/shared/a/prog"
  check "one-shot --coverage, a program older than its edited source: its profiles left out, said" "yes 1" \
    "$(cov '$c->{warning} =~ m{\Q'"$real_tmp/cov/shared/b/prog"'\E is older than its source \S*shared/shared\.c: build it and run it again \(or qnx-mac coverage clean\); its 1 profile was left out} ? "yes" : $c->{warning}') $("$llvm_bin/llvm-profdata" show --function=main "$tmp/cov-shared/coverage.profdata" | sed -n 's/^ *Function count: //p')"
  # The run's own program older than its source: its profile is left out, and the run says why.
  sed -i '' 's/argc > 8/argc > 7/' "$tmp/cov/shared/shared.c"
  FAKE_COVERAGE_PROFILE="$tmp/cov/shared/a/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-shared" "$tmp/cov/shared/a/prog"
  check "one-shot --coverage, the program older than its source: not complete, no summary, why" "0 false null yes" \
    "$status $(cov '$c->{complete}') $(cov '$c->{summary}') $(cov '$c->{error} =~ /shared\/a\/prog is older than its source \S*shared\.c: build it and run it again/ ? "yes" : $c->{error}')"
  # A program linked without a build ID (--build-id=none overrides qnx-clang's): its profiles can't be
  # told from another build's, so when it is rebuilt their counts add up; the run says so, and that
  # the earlier build's copy was replaced.
  mkdir -p "$tmp/cov/noid"
  sed 's/argc > 5/argc > 4/' "$tmp/cov/cov.c" > "$tmp/cov/noid/noid.c"
  noid_build() {
    (cd "$tmp/cov/noid" &&
      QNX_MAC_SYSROOT="$build_sysroot" "$root/bin/qnx-clang" -g -fprofile-instr-generate -fcoverage-mapping -c noid.c -o prog.o &&
      QNX_MAC_SYSROOT="$build_sysroot" "$root/bin/qnx-clang" -Wl,--build-id=none prog.o "$tmp/cov/runtime.o" -o prog)
  }
  noid_build || exit 1
  check "a program linked with --build-id=none: no build ID" "" "$(build_id "$tmp/cov/noid/prog")"
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-noid" "$tmp/cov/noid/prog"
  check "one-shot --coverage, a program without a build ID, its first run: nothing said" "1 null" "$(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{warning}')"
  sed -i '' 's/argc > 4/argc > 3/' "$tmp/cov/noid/noid.c"
  noid_build || exit 1
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-noid" "$tmp/cov/noid/prog"
  check "one-shot --coverage, a program without a build ID, rebuilt: the counts add up, said, the earlier copy replaced" "yes 2 1" \
    "$(cov '$c->{warning} =~ m{\A\S+/cov/noid/prog was built without a build ID \(linked with --build-id=none\) before this build, so the profiles of that earlier build can.t be told from this one.s: their counts are added together, and its copy in \S+/cov-noid/binaries was replaced by this build.s; qnx-mac coverage clean starts over\z} ? "yes" : $c->{warning}') $("$llvm_bin/llvm-profdata" show --function=main "$tmp/cov-noid/coverage.profdata" | sed -n 's/^ *Function count: //p') $(find "$tmp/cov-noid/binaries" -type f -name prog | wc -l | tr -d ' ')"
  # A binary missing from binaries/: the report fails, naming it; --object stands in for it.
  FAKE_COVERAGE_PROFILE="$tmp/cov/rebuilt/prog.profraw" FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-rebuilt" "$tmp/cov/rebuilt/prog"
  rm "$tmp/cov-rebuilt/binaries/$(build_id "$tmp/cov/rebuilt/prog")/prog"
  QNX_MAC_HOME="$home" "$root/bin/qnx-mac" coverage report "$tmp/cov-rebuilt" --format json > "$tmp/cov-missing.json" 2>/dev/null
  check "coverage report, a binary missing: 1, naming it and its build ID" "1 yes" \
    "$? $(perl -MJSON::PP -e 'local $/; my $r = decode_json(<STDIN>); print $r->{error} =~ /binaries is missing the binary that some of its profiles need.*: prog \(build ID \Q$ARGV[0]\E\) for 1 profile/ ? "yes" : $r->{error}' "$(build_id "$tmp/cov/rebuilt/prog")" < "$tmp/cov-missing.json")"
  QNX_MAC_HOME="$home" "$root/bin/qnx-mac" coverage report "$tmp/cov-rebuilt" > /dev/null 2> "$tmp/cov-missing.err"
  check "coverage report, a binary missing, text: 1, on standard error" "1 1" "$? $(grep -c 'binaries is missing the binary' "$tmp/cov-missing.err")"
  QNX_MAC_HOME="$home" "$root/bin/qnx-mac" coverage report "$tmp/cov-rebuilt" --object "$tmp/cov/rebuilt/prog" > /dev/null 2>&1
  check "coverage report, a binary missing, named with --object: 0" 0 "$?"
  # A profile whose build no run recorded: the report says which build ID it needs.
  mkdir -p "$tmp/cov-unknown"
  cp -R "$tmp/cov-same/." "$tmp/cov-unknown/"
  perl "$root/tests/coverage/with-build-id.pl" "$tmp/cov/same/a/mac.profraw" 0123456789abcdef "$tmp/cov-unknown/stray.profraw"
  QNX_MAC_HOME="$home" "$root/bin/qnx-mac" coverage report "$tmp/cov-unknown" --format json > "$tmp/cov-unknown.json" 2>/dev/null
  check "coverage report, a profile of a build no run recorded: 1, its build ID" "1 yes" \
    "$? $(perl -MJSON::PP -e 'local $/; my $r = decode_json(<STDIN>); print $r->{error} =~ /a binary with build ID 0123456789abcdef, which no run recorded, for 1 profile/ ? "yes" : $r->{error}' < "$tmp/cov-unknown.json")"
  # A program not built with coverage: said; the program gets no variable and nothing is sent.
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$tmp/cov-plain" "$tmp/prog"
  check "one-shot --coverage, a program not built with coverage: its status, why, nothing collected" "0 yes unset 0" \
    "$status $(cov '$c->{error} =~ /\Aprog isn.t built with coverage: build with -fprofile-instr-generate -fcoverage-mapping/ ? "yes" : $c->{error}') $(cat "$tmp/coverage-env") $(grep -c 'coverage' "$home/vm/payload/.qnx-mac-run")"
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json "$tmp/cov/prog"
  check "one-shot without --coverage: coverage null, no LLVM_PROFILE_FILE" "null unset" "$(json_field coverage) $(cat "$tmp/coverage-env")"
  # A directory whose name JSON must escape.
  odd="$tmp/cov \"odd\" \\ $(printf '\303\251')"
  FAKE_QEMU=script FAKE_PROG=coverage:ok run --json --coverage="$odd" "$tmp/cov/prog"
  check "one-shot --coverage: an odd directory name, in valid JSON" "valid yes" \
    "$(valid_json "$tmp/out") $([[ "$(cov '$c->{dir}')" == "$odd" ]] && echo yes)"
  run --json --coverage= "$tmp/cov/prog"
  check "--coverage= without a directory: 126" "126 yes" "$status $(grep -q 'needs a directory' <<<"$(json_field error)" && echo yes)"
  : > "$tmp/cov-file"
  run --json --coverage="$tmp/cov-file" "$tmp/cov/prog"
  check "--coverage=<a file>: 126" "126 yes" "$status $(grep -q 'is a file' <<<"$(json_field error)" && echo yes)"
}
coverage_oneshot_checks
FAKE_QEMU=script FAKE_PROG=rcheck:ubsan run "$tmp/prog"
check "one-shot plain, a program without UBSan's runtime: nothing counted" 0 "$(grep -c 'UBSan reported' "$tmp/err")"
# What can't be done is refused before anything is built.
for bad in "--memcheck=bogus|--memcheck=bogus: --memcheck takes report (the default: report every error and let the program go on), leaks" "--memcheck-stacks|--memcheck-stacks needs --memcheck" \
  "--memcheck-status 3|--memcheck-status needs --memcheck" "--memcheck --memcheck-status 124|from 1 to 123" \
  "--memcheck --memcheck-status 0|from 1 to 123" "--memcheck --memcheck-status x|from 1 to 123" "--memcheck --memcheck-status|needs a status"; do
  : > "$tmp/docker-args"
  # shellcheck disable=SC2086  # the options are words
  run --json ${bad%%|*} "$tmp/prog"
  check "refused: ${bad%%|*}" "126 yes" "$status $(if [[ "$(json_field error)" == *"${bad#*|}"* ]]; then echo yes; else json_field error; fi)"
done
check "a refused --memcheck builds no image" "" "$(cat "$tmp/docker-args" 2>/dev/null)"
# UBSan's runtime goes into the image with a program that needs it, from the target files, and isn't
# kept with a crash's core (it is QNX's, not the program's).
FAKE_QEMU=exit:0 QNX_MAC_SYSROOT="$build_sysroot" run --json "$tmp/ub/prog"
check "one-shot, a UBSan program: libubsan.so.1 and libstdc++.so.6 installed with it" "same same" \
  "$(same_file "$sysroot_lib/libubsan.so.1" "$home/vm/payload/libubsan.so.1") $(same_file "$sysroot_lib/libstdc++.so.6" "$home/vm/payload/libstdc++.so.6")"
check "one-shot, a UBSan program: in the image's /system/qnx-mac" 2 "$(grep -cE '^\[perms=755\] qnx-mac/lib(ubsan\.so\.1|stdc\+\+\.so\.6)=' "$home/vm/image/local/snippets/system_files.custom")"
check "one-shot, a UBSan program: not among the files a core keeps" 0 "$(tr '\0' '\n' < "$home/vm/core-run" | sed -n 2p)"
FAKE_QEMU=exit:0 run --json "$tmp/prog"
check "one-shot, a program without UBSan: no runtime" 0 "$(grep -c 'libubsan' "$home/vm/image/local/snippets/system_files.custom")"
echo "the user's own libubsan" > "$tmp/libubsan.so.1"
FAKE_QEMU=exit:0 QNX_MAC_SYSROOT="$build_sysroot" run --json --file "$tmp/libubsan.so.1" "$tmp/ub/prog"
check "one-shot, a UBSan program with its own --file libubsan.so.1: that one, and libstdc++.so.6" "1 1" \
  "$(grep -c '^\[perms=755\] qnx-mac/libubsan.so.1=' "$home/vm/image/local/snippets/system_files.custom") $(grep -c 'qnx-mac/libstdc++.so.6=' "$home/vm/image/local/snippets/system_files.custom")"
check "one-shot, a UBSan program with its own --file libubsan.so.1: the user's file, not the SDP's" "the user's own libubsan same" \
  "$(cat "$home/vm/payload/libubsan.so.1") $(same_file "$sysroot_lib/libstdc++.so.6" "$home/vm/payload/libstdc++.so.6")"

# Names in the image.
mkdir "$tmp/other"
cp "$tmp/prog" "$tmp/other/prog"
cp "$tmp/prog" "$tmp/my prog"
run --file "$tmp/other/prog" "$tmp/prog"
check "duplicate names: 126" 126 "$status"
check "duplicate names: message" 1 "$(grep -c 'two of the files to install are named prog' "$tmp/err")"
run "$tmp/my prog"
check "a space in a name: 126" 126 "$status"

# A program or file whose name starts with a dash, given after --.
cp "$tmp/prog" "$tmp/-prog"
cp "$tmp/prog" "$tmp/-lib"
(cd "$tmp" && FAKE_QEMU=exit:0 QNX_MAC_HOME="$home" "$root/bin/qnx-mac" run --json --file -lib -- -prog >"$tmp/out" 2>"$tmp/err")
check "a program named -prog: runs" 0 "$?"
check "a program named -prog: installed" 1 "$(grep -c "^\[perms=755\] qnx-mac/-prog=" "$snippets/system_files.custom")"
check "a file named -lib: installed" 1 "$(grep -c "^\[perms=755\] qnx-mac/-lib=" "$snippets/system_files.custom")"

# qnx-mac's own errors: 126, and JSON with --json, even when --json comes after the bad option.
run --bogus --json "$tmp/prog"
check "unknown option: 126" 126 "$status"
check "unknown option: JSON error" "unknown run option: --bogus" "$(json_field error)"
check "unknown option: JSON exit_code" 126 "$(json_field exit_code)"
run --timeout 0 "$tmp/prog"
check "--timeout 0 is refused" 126 "$status"
FAKE_DOCKER_STATUS=1 run --json "$tmp/prog"
check "a failed build: 126" 126 "$status"
check "a failed build: valid JSON" valid "$(valid_json "$tmp/out")"
check "the build container passes on Ctrl-C" 1 "$(grep -c -- '--init -e TINI_KILL_PROCESS_GROUP=1' "$tmp/docker-args")"
FAKE_DOCKER_STATUS=130 FAKE_QEMU=exit:0 run "$tmp/prog"
check "an interrupted build: 130" 130 "$status"
check "an interrupted build: no boot" "not started" "$(qemu_left)"
check "an interrupted build: lock removed" removed "$(lock)"

# The lock: a held lock is reported as busy, in JSON too, and a dead holder doesn't block anyone.
holdlock() {
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die; sleep 60' "$1" &
  holder=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [[ "$(perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; print flock($f, LOCK_EX|LOCK_NB) ? "free" : "held"' "$1" 2>/dev/null)" == held ]] && return
    sleep 0.1
  done
}
mkdir -p "$home/vm"
holdlock "$home/vm/vm.lock"
echo 4242 > "$home/vm/vm.lock.owner"
run --json "$tmp/prog"
check "a busy lock: 126" 126 "$status"
check "a busy lock: valid JSON" valid "$(valid_json "$tmp/out")"
check "a busy lock names its holder" 1 "$(grep -c 'process 4242' "$tmp/out")"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
FAKE_QEMU=exit:0 run --json "$tmp/prog"
check "a dead holder doesn't block a run" 0 "$status"
if command -v cc >/dev/null; then
  # A run killed with kill -9 left its QEMU behind: the next run stops it, but nothing else.
  mkdir "$tmp/orphan"
  printf '#include <unistd.h>\nint main(void) { sleep(60); return 0; }\n' > "$tmp/orphan/s.c"
  cc -o "$tmp/orphan/qemu-system-aarch64" "$tmp/orphan/s.c"
  for kind in qemu other; do
    if [[ $kind == qemu ]]; then "$tmp/orphan/qemu-system-aarch64" & else sleep 60 & fi
    orphan=$!
    disown "$orphan"    # no "Terminated" notice when it's stopped
    { echo "$orphan"; ps -p "$orphan" -o lstart=; } > "$home/vm/oneshot-qemu"
    FAKE_QEMU=die run "$tmp/prog"
    alive="$(kill -0 "$orphan" 2>/dev/null && echo running || echo stopped)"
    kill "$orphan" 2>/dev/null
    check "a stale lock's $kind process" "$([[ $kind == qemu ]] && echo stopped || echo running)" "$alive"
  done
else
  echo "skipped: a stale lock's QEMU (needs cc)"
fi

# --json promises exactly one JSON result, also when something fails unexpectedly: here a file blocks
# the image directory, which makes qnx-mac's own mkdir fail.
blocker="$home/vm/image"
rm -rf "$blocker"
: > "$blocker"
run --json "$tmp/prog"
check "an unexpected failure: 126" 126 "$status"
check "an unexpected failure: one JSON result" valid "$(valid_json "$tmp/out")"
check "an unexpected failure: one line" 1 "$(grep -c . "$tmp/out")"
check "an unexpected failure: JSON exit_code" 126 "$(json_field exit_code)"
run "$tmp/prog"
check "an unexpected failure without --json: 126" 126 "$status"
rm -f "$blocker"
FAKE_DOCKER_STATUS=130 FAKE_QEMU=exit:0 run --json "$tmp/prog"
check "an interrupted --json: 130" 130 "$status"
check "an interrupted --json: one JSON result" valid "$(valid_json "$tmp/out")"
check "an interrupted --json: message" interrupted "$(json_field error)"

# The console watcher keeps a one-shot run's output in files too: 10 MB of console output.
perl -e 'print "boot\r\nT start\r\n"; for my $i (0 .. 163839) { printf(($i % 10 == 9 ? "T err " : "") . "%010d %052d\r\n", $i, 0) }
  print "T exit 0\r\n"' > "$tmp/big-console.log"
mkdir -p "$tmp/spool"
/usr/bin/time -l perl "$root/libexec/qnx-mac/watch-console.pl" "$tmp/big-console.log" T $$ 60 0 1 "" "$tmp/mark" "$tmp/spool" \
  >"$tmp/out" 2>"$tmp/time"
check "one-shot: 10 MB of output, all of it" "147456 16384" \
  "$(json_field stdout | grep -c .) $(json_field stderr | grep -c .)"
check "one-shot: 10 MB of output in under 50 MB of memory" yes "$([[ "$(peak_rss "$tmp/time")" -lt 50 ]] && echo yes || echo "no: $(peak_rss "$tmp/time") MB")"
# --max-output keeps the first quarter and the last three quarters of a longer field, at line ends,
# with a marker line where the rest was, and still reads the output from files.
QNX_MAC_RUN_MAX_OUTPUT=65536 /usr/bin/time -l perl "$root/libexec/qnx-mac/watch-console.pl" "$tmp/big-console.log" T $$ 60 0 1 "" \
  "$tmp/mark" "$tmp/spool" >"$tmp/out" 2>"$tmp/time"
check "one-shot --max-output: stdout cut" ok "$(cut_check stdout 65536 $((147456 * 64 - 1)))"
check "one-shot --max-output: stderr cut" ok "$(cut_check stderr 65536 $((16384 * 64 - 1)))"
check "one-shot --max-output: output cut" ok "$(cut_check output 65536 $((163840 * 64 - 1)))"
check "one-shot --max-output: whole lines, the first and the last" "0 0000000000 0000163838" \
  "$(json_field stdout | grep -cv -e '^[0-9]\{10\} 0\{52\}$' -e '^\[… [0-9]* bytes left out by qnx-mac run --max-output …\]$') $(json_field stdout | head -1 | cut -c1-10) $(json_field stdout | tail -1 | cut -c1-10)"
check "one-shot --max-output: the head is a quarter" yes \
  "$(n="$(json_field stdout | sed -n '/^\[… /q;p' | wc -c)"; [[ $n -gt 12000 && $n -le 16384 ]] && echo yes || echo "no: $n")"
check "one-shot --max-output: in under 50 MB of memory" yes "$([[ "$(peak_rss "$tmp/time")" -lt 50 ]] && echo yes || echo "no: $(peak_rss "$tmp/time") MB")"
# A cut never splits a UTF-8 character: 2- and 4-byte ones, without line ends to cut at, with each
# head and tail size modulo 4.
for char in 'é' '😀'; do
  perl -e 'print $ARGV[0] x 3000' "$char" > "$tmp/utf8"
  for max in 300 301 302 303 304 305 306 307; do
    perl -I"$root/libexec/qnx-mac" -MRunResult=print_json_file -e 'print "{\"stdout\":"; print_json_file(\*STDOUT, @ARGV); print "}"' \
      "$tmp/utf8" "$max" > "$tmp/out"
    check "--max-output $max: $char isn't split" "$char" \
      "$(json_field stdout | grep -v '^\[… ' | perl -CS -0777 -ne 's/\n//g; my %c = map { $_ => 1 } split //; print sort keys %c')"
  done
done

# Many runs at once: exactly one result each, in valid JSON, and never more than one QEMU at a time.
rm -rf "$home/vm"
runs=40
pids=()
FAKE_DOCKER_SLEEP=0.02
export FAKE_DOCKER_SLEEP
for i in $(seq 1 "$runs"); do
  (
    sleep "0.0$((RANDOM % 9))"
    FAKE_QEMU=exit:0 QNX_MAC_HOME="$home" "$root/bin/qnx-mac" run --json "$tmp/prog" >"$tmp/race.$i.out" 2>"$tmp/race.$i.err"
    echo $? > "$tmp/race.$i.status"
  ) &
  pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done
FAKE_DOCKER_SLEEP=0
broken=""
for i in $(seq 1 "$runs"); do
  [[ "$(cat "$tmp/race.$i.status")" =~ ^(0|126)$ && "$(valid_json "$tmp/race.$i.out")" == valid && \
    "$(grep -c . "$tmp/race.$i.out")" == 1 ]] || broken="$broken $i"
done
check "contention: every run gives one JSON result" "" "$broken"
check "contention: lock free afterwards" removed "$(lock)"

# The timeout includes the image build.
start=$SECONDS
FAKE_DOCKER_SLEEP=3 FAKE_QEMU=hang run --timeout 2 "$tmp/prog"
check "timeout: 124" 124 "$status"
check "timeout counted from the build" yes "$([[ $((SECONDS - start)) -le 4 ]] && echo yes || echo no)"
check "timeout: QEMU stopped" stopped "$(qemu_left)"
check "timeout: lock removed" removed "$(lock)"
check "timeout: no job message from bash" "" "$(grep -i terminated "$tmp/err")"

# An image that boots another run's script (its start marker has another token) never gives this
# run's start marker: the run stops at once with 126, rather than at its timeout.
start=$SECONDS
FAKE_QEMU=stale run --json --timeout 60 "$tmp/prog"
check "another run's image: 126" 126 "$status"
check "another run's image: at once, not at the timeout" yes "$([[ $((SECONDS - start)) -le 10 ]] && echo yes || echo no)"
check "another run's image: says so" 1 "$(json_field error | grep -c "^QNX booted an image that holds another run's script (qnx-mac-0123456789abcdef, not this run's qnx-mac-[0-9a-f]\{16\})")"
check "another run's image: the console's last lines" 1 "$(json_field console_tail | grep -c '^qnx-mac-0123456789abcdef start$')"
check "another run's image: not booted" null "$(json_field boot_seconds)"
check "another run's image: QEMU stopped" stopped "$(qemu_left)"
check "another run's image: lock removed" removed "$(lock)"
FAKE_QEMU=stale run --timeout 60 "$tmp/prog"
check "another run's image, text: 126" 126 "$status"
check "another run's image, text: says so" 1 "$(grep -c "^qnx-mac: QNX booted an image that holds another run's script" "$tmp/err")"
check "another run's image, text: nothing on standard output" "" "$(cat "$tmp/out")"

# The image holds this run's snippets even when mkqnximage's copies of the last run's look newer
# than them, as when the container saw the snippets as they were before they were rewritten: mkqnximage
# would keep its copies, and QNX would boot the last run's script.
FAKE_QEMU=exit:0 run --json "$tmp/prog"
check "a first run, whose snippets the next one replaces" 0 "$status"
FAKE_SNIPPETS_KEPT=1 FAKE_QEMU=exit:4 run --json --timeout 60 "$tmp/prog"
check "the last run's snippets look newer: this run's script runs" "4 null" "$status $(json_field error)"
check "the last run's snippets look newer: the image has this run's post_start" "" \
  "$(diff "$home/vm/image-files/snippets/post_start.custom" "$home/vm/image/output/option_files/post_start.custom" 2>&1)"
check "the last run's snippets look newer: the image has this run's system_files" "" \
  "$(diff "$home/vm/image-files/snippets/system_files.custom" "$home/vm/image/output/option_files/system_files.custom" 2>&1)"
check "the image directory's snippets are this run's" "" \
  "$(diff -r "$home/vm/image-files/snippets" "$home/vm/image/local/snippets" 2>&1)"
# The build waits until it sees the files qnx-mac wrote for it as written: a container could see the
# last run's post_start for a moment, written a second before, and QNX booted the last run's script.
FAKE_QEMU=exit:0 run --json "$tmp/prog"
FAKE_VIEW_LAG=1 FAKE_QEMU=exit:5 run --json --timeout 60 "$tmp/prog"
check "the build sees the last run's post_start for a second: this run's script runs" "5 null" "$status $(json_field error)"
check "the build sees the last run's post_start for a second: it waited" 1 \
  "$(grep -c '^qnx-mac: the container saw the files qnx-mac wrote for the image as written at check [0-9]* (at first, not: image-files/snippets/post_start.custom)$' "$home/vm/image-build.log")"
check "the build sees the files as written at once: no wait" 0 \
  "$(FAKE_QEMU=exit:0 run --json "$tmp/prog"; grep -c '^qnx-mac: the container saw' "$home/vm/image-build.log")"
FAKE_VIEW_LAG=always FAKE_SYNC_SECONDS=1 FAKE_QEMU=exit:0 run --json --timeout 60 "$tmp/prog"
check "the build never sees this run's post_start: 126" 126 "$status"
check "the build never sees this run's post_start: the error names the file" 1 \
  "$(json_field error | grep -c "^building the image failed: after 1s, the container still sees these files of the image as they were before qnx-mac wrote them: image-files/snippets/post_start.custom; the log is $home/vm/image-build.log$")"
check "the build never sees this run's post_start: the log says which file" "1 1" \
  "$(grep -c "^qnx-mac: after 1s, the container still sees these files of the image as they were before qnx-mac wrote them:$" "$home/vm/image-build.log") $(grep -c '^image-files/snippets/post_start.custom: FAILED$' "$home/vm/image-build.log")"
check "the build never sees this run's post_start: QNX not booted" "not started" "$(qemu_left)"
# The same for the run's script in the payload, which the image build reads last and which lagged
# most often of all.
FAKE_QEMU=exit:0 run --json "$tmp/prog"
FAKE_VIEW_LAG=1 FAKE_VIEW_LAG_FILE=payload FAKE_QEMU=exit:6 run --json --timeout 60 "$tmp/prog"
check "the build sees the last run's script for a second: this run's script runs" "6 null" "$status $(json_field error)"
check "the build sees the last run's script for a second: it waited" 1 \
  "$(grep -c '^qnx-mac: the container saw the files qnx-mac wrote for the image as written at check [0-9]* (at first, not: payload/.qnx-mac-run)$' "$home/vm/image-build.log")"
FAKE_VIEW_LAG=always FAKE_VIEW_LAG_FILE=payload FAKE_SYNC_SECONDS=1 FAKE_QEMU=exit:0 run --json --timeout 60 "$tmp/prog"
check "the build never sees this run's script: 126, naming it" "126 1" \
  "$status $(json_field error | grep -c "^building the image failed: after 1s, the container still sees these files of the image as they were before qnx-mac wrote them: payload/.qnx-mac-run; the log is $home/vm/image-build.log$")"
check "the build never sees this run's script: QNX not booted" "not started" "$(qemu_left)"
FAKE_BUILD_INPUT=none FAKE_QEMU=exit:0 run --json --timeout 60 "$tmp/prog"
check "a build given no manifest: 126, saying so" "126 1" \
  "$status $(json_field error | grep -c "^building the image failed: the build got no list of the image's files on its standard input; the log is $home/vm/image-build.log$")"
# The manifest goes on the build's standard input: in one argument, Linux would take at most 128 KiB
# of it, about 800 --file files with long names.
mkdir "$tmp/many"
many=()
for i in $(seq -w 1 800); do
  name="$tmp/many/f${i}_$(printf '%096d' 0)"
  echo "$i" > "$name"
  many+=(--file "$name")
done
FAKE_QEMU=exit:4 run --json --timeout 60 "${many[@]}" "$tmp/prog"
check "800 --file files with long names: the program runs" "4 null" "$status $(json_field error)"
check "800 --file files with long names: the manifest isn't in the container's arguments" 0 \
  "$(grep -c "$(shasum -a 256 "$tmp/prog" | cut -d' ' -f1)" "$tmp/docker-args")"
check "800 --file files with long names: all of them in the image" 800 \
  "$(grep -c '^\[perms=755\] qnx-mac/f[0-9]*_0*=' "$home/vm/image-files/snippets/system_files.custom")"
rm -rf "${tmp:?}/many"
# The snippets are written in a directory made anew for each build, never rewritten in place.
inode="$(stat -f %i "$home/vm/image-files/snippets")"
FAKE_QEMU=exit:0 run --json "$tmp/prog"
check "each build's snippets are in a directory of its own" new \
  "$([[ "$(stat -f %i "$home/vm/image-files/snippets")" != "$inode" ]] && echo new || echo same)"

# A one-shot run interrupted while booting, or while the image is built: one JSON result with the
# signal's status, and QEMU stopped. Usage: interrupt_oneshot <signal> group|process|watcher <seconds> [run options...]
interrupt_oneshot() {
  local signal="$1" target="$2" delay="$3"
  shift 3
  rm -f "$tmp/qemu-pid"
  # INTERRUPT_STDOUT=closed runs it with its standard output closed.
  local wrap=()
  [[ "${INTERRUPT_STDOUT:-}" != closed ]] || wrap=("$tmp/closed-stdout")
  perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash -c 'QNX_MAC_HOME="$1" exec "${@:2}"' _ "$home" \
    ${wrap[@]+"${wrap[@]}"} "$root/bin/qnx-mac" run "$@" "$tmp/prog" >"$tmp/out" 2>"$tmp/err" &
  local runner=$!
  sleep "$delay"
  case "$target" in
    group) kill -"$signal" -- "-$runner" ;;
    watcher) pkill -"$signal" -f "watch-console.pl $home/" ;;
    *) kill -"$signal" "$runner" ;;
  esac
  wait "$runner" 2>/dev/null
  status=$?
}
for case in "INT group 130" "TERM process 143" "HUP process 129"; do
  read -r signal target code <<< "$case"
  FAKE_QEMU=hang interrupt_oneshot "$signal" "$target" 1 --json
  check "one-shot, SIG$signal while booting: status $code" "$code" "$status"
  check "one-shot, SIG$signal while booting: one JSON result" "valid 1" "$(valid_json "$tmp/out") $(grep -c . "$tmp/out")"
  check "one-shot, SIG$signal while booting: QEMU stopped" stopped "$(qemu_left)"
  check "one-shot, SIG$signal while booting: lock removed" removed "$(lock)"
done
FAKE_DOCKER_SLEEP=5 FAKE_QEMU=hang interrupt_oneshot TERM process 1 --json
check "one-shot, SIGTERM during the image build: 143" 143 "$status"
check "one-shot, SIGTERM during the image build: one JSON result" "valid 1" "$(valid_json "$tmp/out") $(grep -c . "$tmp/out")"
check "one-shot, SIGTERM during the image build: no boot" "not started" "$(qemu_left)"
check "one-shot, SIGTERM during the image build: lock removed" removed "$(lock)"
FAKE_QEMU=hang interrupt_oneshot KILL watcher 1 --json
check "one-shot, kill -9 of watch-console.pl: 126" 126 "$status"
check "one-shot, kill -9 of watch-console.pl: one JSON result" "valid 1" "$(valid_json "$tmp/out") $(grep -c . "$tmp/out")"
check "one-shot, kill -9 of watch-console.pl: says so" 1 "$(grep -c 'watch-console.pl stopped' "$tmp/out")"
check "one-shot, kill -9 of watch-console.pl: QEMU stopped" stopped "$(qemu_left)"
# With its standard output closed, an interrupted run still cleans up and exits with the signal's
# status: the result it can't write ends neither qnx-mac's EXIT trap nor the watcher with SIGPIPE.
FAKE_DOCKER_SLEEP=5 FAKE_QEMU=hang INTERRUPT_STDOUT=closed interrupt_oneshot TERM process 1 --json
check "one-shot, stdout closed, SIGTERM during the image build: 143" 143 "$status"
check "one-shot, stdout closed, SIGTERM during the image build: lock removed" removed "$(lock)"
FAKE_QEMU=hang INTERRUPT_STDOUT=closed interrupt_oneshot TERM process 1 --json
check "one-shot, stdout closed, SIGTERM while booting: 143" 143 "$status"
check "one-shot, stdout closed, SIGTERM while booting: QEMU stopped" stopped "$(qemu_left)"
check "one-shot, stdout closed, SIGTERM while booting: lock removed" removed "$(lock)"
sleep 0.3
check "one-shot, SIGTERM during the image build: the build is stopped" "" "$(pgrep -f "$tmp/bin/docker .*mkqnximage")"

# ------------------------------------------------------------------------------------- persistent VM
vm="$home/vm/persistent"
qemu() { seed_reader; QNX_MAC_HOME="$home" QNX_MAC_SYSROOT="$tmp/sysroot" "$root/bin/qnx-mac" "$@"; }
vm_cmd() { qemu vm "$@" >"$tmp/out" 2>"$tmp/err"; status=$?; }
vm_field() { json_field "$1"; }
vm_stop_all() { qemu vm stop >/dev/null 2>&1; rm -rf "$home"; }
# Runs qnx-mac's internal functions, by sourcing it: usage: helper <command> [args...]
helper() { (
  export QNX_MAC_HOME="$home"
  # shellcheck source=/dev/null
  source "$root/bin/qnx-mac"
  "$@"
) }
mkdir -p "$tmp/sysroot"
echo target > "$tmp/sysroot/libc.so"
export QNX_MAC_SYSROOT="$tmp/sysroot"  # for helper too
rm -rf "$home"
qemu_left2() { local p; p="$1"; kill -0 "$p" 2>/dev/null && echo running || echo stopped; }

# A QNX_MAC_HOME with doubled and trailing slashes (one built from $TMPDIR, say) is the plain path:
# docker cleans the build's working directory up, and the image build's script finds its place in
# the VM directory by taking QNX_MAC_HOME's vm directory off the front of it.
slashed="${home%/*}//${home##*/}/"
# What the image build's script computes in the container: docker's working directory (VM_P/image,
# cleaned up) with the VM directory taken off the front, under its link. Usage: build_dir
build_dir() {
  # shellcheck disable=SC2016  # expanded by the bash that sources qnx-mac
  QNX_MAC_HOME="$slashed" /bin/bash -c 'source "$1"
    workdir="$(printf "%s" "$VM_P/image" | tr -s /)"
    echo "$VM_P $CONTAINER_VM${workdir#"$VM_HOME"}"' _ "$root/bin/qnx-mac"
}
check "QNX_MAC_HOME with // and a trailing /: the plain path, and the image build finds its directory" \
  "$home/vm/persistent /tmp/qnx-mac-vm/persistent/image" "$(build_dir)"

# Port forwarding, restrict and the key. vm start's output is a pipe here, as in vm start | jq: QEMU
# must not keep a copy of it, or the pipe never ends.
FAKE_QEMU=hang qemu vm start --json 2>"$tmp/err" | cat >"$tmp/out" &
for _ in $(seq 1 50); do [[ -s "$tmp/out" ]] && break; sleep 0.1; done
check "QEMU keeps no copy of vm start's output" "" "$(lsof -p "$(cat "$tmp/qemu-pid")" 2>/dev/null | awk '$5 == "PIPE"')"
qemu vm stop >/dev/null 2>&1
wait
rm -rf "$home"
: > "$tmp/docker-args"
FAKE_QEMU=hang vm_cmd start --json
check "vm start succeeds" 0 "$status"
check "vm start: valid JSON" valid "$(valid_json "$tmp/out")"
check "vm start: the console log, with programs' output, is private" 600 "$(stat -f %Lp "$home/vm/persistent/console.log")"
check "vm start: running" running "$(vm_field state)"
check "vm start: built the image" true "$(json_field image_built)"
port="$(vm_field ssh_port)"
pid="$(vm_field pid)"
check "SSH is forwarded on 127.0.0.1 only, to the port in the state" 1 \
  "$(grep -c "^user,id=net0,restrict=on,hostfwd=tcp:127.0.0.1:$port-:22$" "$tmp/qemu-args")"
check "the state file records the port" "$port" "$(sed -n 's/^ssh_port=//p' "$vm/state")"
check "the private key is mode 600" 600 "$(stat -f %Lp "$vm/id_ed25519")"
check "the VM's disk is read as raw" 1 "$(grep -c "^file=$vm/image/output/disk-qemu,format=raw," "$tmp/qemu-args")"
check "the public key is mode 600" 600 "$(stat -f %Lp "$vm/id_ed25519.pub")"
# The container reaches the VM's directory through a link with no space in its path (see below).
check "the image build has this VM's key" 1 "$(grep -c -- "_ $home/vm $home/vm/persistent/image-files/snippets 30 .*--ssh-ident=/tmp/qnx-mac-vm/persistent/id_ed25519.pub" "$tmp/docker-args")"
check "the image build has this VM's key in its manifest, on its standard input" "1 1" \
  "$(grep -c '^[0-9a-f]\{64\}  persistent/id_ed25519.pub$' "$tmp/build-input") $(grep -c '^[0-9a-f]\{64\}  persistent/image-files/snippets/post_start.custom$' "$tmp/build-input")"
check "the image build names sshd-auth" 1 "$(grep -c 'sshd-auth' "$tmp/docker-args" | head -1)"
check "sshd-auth comes from the SDP" 1 "$(grep -c 'usr/libexec/sshd-auth' "$vm/image/local/snippets/system_files.custom")"
check "the dumper script goes in the persistent image" 1 \
  "$(grep -c '^\[perms=755\] etc/qnx-mac/dumper.sh=/tmp/qnx-mac-vm/persistent/image-files/dumper.sh$' "$vm/image/local/snippets/system_files.custom")"
check "the persistent image's dumper script is the one-shot's" "" \
  "$(diff "$vm/image-files/dumper.sh" <(helper vm_dumper_script) 2>&1)"
check "dumper is restarted before sshd" "sh /system/etc/qnx-mac/dumper.sh" \
  "$(sed -n '/^\/system\/bin\/sshd /q; /^[^#]/p' "$vm/image/local/snippets/post_start.custom")"
# Only root, with the VM's key: the image also has a qnxuser account with a known password.
sshd_line="$(grep '^/system/bin/sshd ' "$vm/image/local/snippets/post_start.custom") "
# mkqnximage runs snippets through the C preprocessor, which mangles lines ending in a backslash.
check "no continued lines in the image's snippets" "" "$(grep '\\$' "$vm/image/local/snippets/post_start.custom")"
for option in AuthenticationMethods=publickey PasswordAuthentication=no KbdInteractiveAuthentication=no \
  AllowUsers=root AllowTcpForwarding=local AllowAgentForwarding=no; do
  check "sshd: $option" yes "$([[ "$sshd_line" == *"-o $option "* ]] && echo yes || echo no)"
done
# sshd's own log goes to /dev/null: in slog2, each connection left four buffer sets on slogger2's queue
# of 16 for exited processes, pushing a finished program's entries out (docs/design/log.md).
check "sshd: its log isn't the system log's" yes "$([[ "$sshd_line" == *" -E /dev/null "* ]] && echo yes || echo no)"

# vm start again does nothing, and vm status tells the truth.
: > "$tmp/docker-args"
FAKE_QEMU=hang vm_cmd start --json
check "vm start again: already running" true "$(json_field already_running)"
check "vm start again: no rebuild" "" "$(cat "$tmp/docker-args")"
FAKE_SSH=up vm_cmd status --json
check "vm status: running" running "$(vm_field state)"
check "vm status: exit 0" 0 "$status"
FAKE_SSH=down vm_cmd status --json
check "vm status: SSH not answering is not running" unhealthy "$(vm_field state)"
check "vm status: exit 1 when unhealthy" 1 "$status"
# One connection reset as silently as QEMU's backlog of one does doesn't make a running VM unhealthy.
rm -f "$tmp/silent"
FAKE_SSH_SILENT=1 vm_cmd status --json
check "vm status: one silent reset: still running" "running 0 1" "$(vm_field state) $status $(cat "$tmp/silent")"
rm -f "$tmp/silent"

# A running VM is used by run, and the JSON says so; arguments with spaces and quotes survive.
FAKE_PROG=args run --json "$tmp/prog" "two words" "it's" 'say "hi"'
check "run: uses the persistent VM" persistent "$(json_field vm)"
check "run: arguments intact" "$(printf '[two words]\n[it'"'"'s]\n[say "hi"]')" "$(json_field stdout)"
# -h and --help after the program are the program's, as is a program after --.
FAKE_PROG=args run --json "$tmp/prog" --help -h
check "run: --help and -h after the program are its arguments" "0 $(printf '[--help]\n[-h]')" "$status $(json_field stdout)"
FAKE_PROG=args run --json -- "$tmp/prog" --help
check "run: after --, the program and its --help" "0 [--help]" "$status $(json_field stdout)"
FAKE_PROG=streams run --json "$tmp/prog"
check "run: status 3" 3 "$status"
check "run: separate stdout" "to stdout" "$(json_field stdout)"
check "run: separate stderr" "to stderr" "$(json_field stderr)"
check "run: output has both" "$(printf 'to stdout\nto stderr')" "$(json_field output)"
# A crash in the persistent VM: the core is copied over SSH into the store with the program, and
# removed from QNX.
rm -rf "$home/cores" "$tmp/dumper"
FAKE_PROG=crash run --json "$tmp/prog" x
check "persistent crash: the program's status" "139 SIGSEGV core" "$status $(json_field signal) $(json_field signal_source)"
id="$(core_field id)"
check "persistent crash: the core is kept intact" same "$(same_file "$tmp/last-core" "$home/cores/$id/core")"
check "persistent crash: the program is kept with it" same "$(same_file "$tmp/prog" "$home/cores/$id/program/prog")"
check "persistent crash: info.json" "persistent SIGSEGV [x] /data/var/dumper/prog-$(core_field pid).core" \
  "$(for f in vm signal args qnx_path; do printf '%s ' "$(info_field "$id" "$f")"; done | sed 's/ $//')"
check "persistent crash: the core is gone from QNX" "" "$(ls "$tmp/dumper")"
check "persistent crash: the output is the program's" crashing "$(json_field stdout)"
FAKE_PROG=crash run "$tmp/prog"
check "persistent crash, plain: says where the core is" 1 "$(grep -cE '^qnx-mac: core file kept as prog-[0-9-]+ \([0-9]+ KB\): qnx-mac core show prog-[0-9-]+$' "$tmp/err")"
check "persistent crash, plain: the status line" 1 "$(grep -c '^qnx-mac: exit status 139 (SIGSEGV) after' "$tmp/err")"
FAKE_PROG=exit:139 run --json "$tmp/prog"
check "persistent 139 without a core: core null" "139 null status" "$status $(json_field core) $(json_field signal_source)"
FAKE_PROG=exit:0 run --json "$tmp/prog"
check "persistent success: no core" "0 null null" "$status $(json_field core) $(json_field signal_source)"
# A program that a stop signal stopped, in the persistent VM: as in a one-shot run.
for pair in STOP:151 TSTP:152 TTIN:154 TTOU:155; do
  rm -f "$tmp/fake-jobs"
  FAKE_PROG="stop:${pair%%:*}" run --json "$tmp/prog"
  check "persistent, stopped by SIG${pair%%:*}: its status, signal and source" "${pair#*:} false SIG${pair%%:*} stop stopping" \
    "$status $(json_field ok) $(json_field signal) $(json_field signal_source) $(json_field stdout)"
done
rm -f "$tmp/fake-jobs"
FAKE_PROG=stop:TTIN run "$tmp/prog"
check "persistent, stopped: says so" "154 qnx-mac: exit status 154 (SIGTTIN) after
qnx-mac: the program was stopped by SIGTTIN (by itself or another process), so qnx-mac ended it as soon as it stopped" \
  "$status $(grep -E '^qnx-mac: (exit status|the program was stopped)' "$tmp/err" | sed 's/after [0-9.]*s$/after/')"
rm -f "$tmp/fake-jobs"
FAKE_PROG=exit:151 run --json "$tmp/prog"
check "persistent exit 151 of its own: not a stop" "151 SIGSTOP status" "$status $(json_field signal) $(json_field signal_source)"
before="$(core_ids)"
FAKE_PROG=crash run --json --no-core "$tmp/prog"
check "persistent --no-core: skipped" "139 --no-core core" "$status $(core_field skipped) $(json_field signal_source)"
check "persistent --no-core: nothing kept, the core gone from QNX" "$before|" "$(core_ids)|$(ls "$tmp/dumper")"
# Retention: the newest cores within the count and the size, the oldest removed first.
rm -rf "$home/cores"
for i in 1 2 3; do QNX_MAC_CORE_KEEP=2 FAKE_PROG=crash run --json "$tmp/prog"; ids[i]="$(core_field id)"; done
check "retention: QNX_MAC_CORE_KEEP=2 keeps the two newest" "$(sorted_ids "${ids[2]}" "${ids[3]}")" "$(core_ids)"
QNX_MAC_CORE_MAX_MB=0.01 FAKE_PROG=crash run --json "$tmp/prog"
check "retention: QNX_MAC_CORE_MAX_MB keeps the newest, even alone over it" "$(core_field id) " "$(core_ids)"
# The oldest go first: a small old core goes with the larger, newer one that passed the size, rather
# than outliving it. Each entry is its core and a copy of the program.
rm -rf "$home/cores"
FAKE_CORE_BYTES=1000 FAKE_PROG=crash run --json "$tmp/prog"
FAKE_CORE_BYTES=60000 FAKE_PROG=crash run --json "$tmp/prog"
max="$(perl -e 'printf "%.6f", (2 * $ARGV[0] + 30000) / 1048576' "$(wc -c < "$tmp/prog")")"
QNX_MAC_CORE_MAX_MB="$max" FAKE_CORE_BYTES=1000 FAKE_PROG=crash run --json "$tmp/prog"
check "retention: past the size, everything older goes" "$(core_field id) " "$(core_ids)"
# A store that can't be written: the run still gives the program's status, says why, and leaves the
# core on QNX for core pull.
rm -rf "$home/cores"
echo blocked > "$home/cores"
FAKE_PROG=crash run --json "$tmp/prog"
check "an unwritable store: the program's status" "139 null" "$status $(core_field id)"
check "an unwritable store: says why" "the core store couldn't take it" "$(core_field skipped | cut -c1-31)"
check "an unwritable store: the core is left on QNX" 1 "$(find "$tmp/dumper" -type f | grep -c .)"
dumper_files() { (cd "$tmp/dumper" 2>/dev/null && for f in *; do [[ ! -e "$f" ]] || printf '%s\n' "$f"; done); }
check "an unwritable store: under its own name, for core pull" 1 "$(dumper_files | grep -cE '^prog-[0-9]+\.core$')"
# A run claims its core on QNX (renamed to <core>.run) before it copies it, so that core pull leaves
# it alone.
# shellcheck disable=SC2016  # the remote command's own text
check "persistent crash: the core is claimed before it is copied" yes "$(grep -q 'mv -f "$f" "$f.run"' "$tmp/ssh-log" && echo yes || echo no)"
# Interrupted while the core is copied: one result, which says the core is still on QNX, where it has
# its name back.
rm -rf "$home/cores" "$tmp/dumper" "$tmp/copying"
mkdir -p "$tmp/dumper"
perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash -c 'QNX_MAC_HOME="$1" FAKE_PROG=crash FAKE_CORE_COPY_SLEEP=5 exec "${@:2}"' _ "$home" \
  "$root/bin/qnx-mac" run --json "$tmp/prog" >"$tmp/out" 2>"$tmp/err" &
runner=$!
for _ in $(seq 1 100); do [[ -e "$tmp/copying" ]] && break; sleep 0.1; done
kill -INT -- "-$runner"
wait "$runner" 2>/dev/null
status=$?
check "SIGINT while the core is copied: 130, one result" "130 valid" "$status $(valid_json "$tmp/out")"
check "SIGINT while the core is copied: the result says where the core is" yes \
  "$([[ "$(core_field skipped)" == "the run was interrupted while the core file was copied from QNX; it is still at /data/var/dumper/prog-"*.core" on QNX: qnx-mac core pull copies it" ]] && echo yes || echo "no: $(core_field skipped)")"
check "SIGINT while the core is copied: it has its name back on QNX" 1 "$(dumper_files | grep -cE '^prog-[0-9]+\.core$')"
rm -rf "$tmp/dumper" "$tmp/copying"
# core pull: the cores in dumper's directory that no run kept (a program started by hand, a child of
# a run's program), each removed from QNX once it is kept.
rm -rf "$home/cores" "$tmp/dumper"
mkdir -p "$tmp/dumper"
echo a > "$tmp/dumper/app-123.core"
echo b > "$tmp/dumper/old.core"
echo c > "$tmp/dumper/notes.txt"
pull() { QNX_MAC_HOME="$home" "$root/bin/qnx-mac" core pull "$@" >"$tmp/out" 2>"$tmp/err"; status=$?; }
pull --json
check "core pull: both cores" "0 2" "$status $(perl -MJSON::PP -e 'local $/; print scalar @{JSON::PP->new->decode(<STDIN>)->{pulled}}' < "$tmp/out")"
check "core pull: named after the program, with the pid" yes "$([[ "$(core_ids)" =~ ^app-[0-9]{8}-[0-9]{6}-123\ old-[0-9]{8}-[0-9]{6}\ $ ]] && echo yes || echo "no: $(core_ids)")"
check "core pull: kept intact" a "$(cat "$home/cores"/app-*/core)"
check "core pull: removed from QNX, other files left" notes.txt "$(ls "$tmp/dumper")"
check "core pull: no binary for a pulled core" "null persistent /data/var/dumper/app-123.core" \
  "$(id="$(cd "$home/cores" && echo app-*)"; for f in program_copy vm qnx_path; do printf '%s ' "$(info_field "$id" "$f")"; done | sed 's/ $//')"
pull --json /data/var/dumper/missing.core
check "core pull: a missing core: 126" 126 "$status"
check "core pull: a missing core: says which" /data/var/dumper/missing.core \
  "$(perl -MJSON::PP -e 'local $/; print JSON::PP->new->decode(<STDIN>)->{failed}[0]{qnx_path}' < "$tmp/out")"
pull relative.core
check "core pull: a relative path: 1" "1 1" "$status $(grep -c 'needs an absolute path' "$tmp/err")"
pull
check "core pull: nothing there" "0 1" "$status $(grep -c 'no core files in /data/var/dumper' "$tmp/err")"
# A core that a run (or another pull) takes between the listing and the copy is theirs: neither kept
# twice nor a failure.
echo g > "$tmp/dumper/race-77.core"
echo h > "$tmp/dumper/other-78.core"
FAKE_CORE_VANISH=race-77.core pull --json
check "core pull racing a run: not a failure" "0 true 0" "$status $(json_field ok) $(perl -MJSON::PP -e 'local $/; print scalar @{JSON::PP->new->decode(<STDIN>)->{failed}}' < "$tmp/out")"
check "core pull racing a run: the other core is kept, the raced one isn't" "yes no" \
  "$([[ "$(core_ids)" == *other-*-78\ * ]] && echo yes || echo no) $([[ "$(core_ids)" == *race-* ]] && echo yes || echo no)"
# Odd names: a pid with leading zeros is a number; more digits than a pid has stay in the name; a name
# too long for a file name (macOS allows 255 bytes) gives an id with its first 100 bytes.
rm -rf "$home/cores"
long="$(printf 'M%.0s' $(seq 1 240))"
echo d > "$tmp/dumper/zeros-0123.core"
echo e > "$tmp/dumper/digits-99999999999.core"
echo f > "$tmp/dumper/$long-4242.core"
pull --json
check "core pull, odd names: all kept" "0 3" "$status $(perl -MJSON::PP -e 'local $/; print scalar @{JSON::PP->new->decode(<STDIN>)->{pulled}}' < "$tmp/out")"
QNX_MAC_HOME="$home" "$root/bin/qnx-mac" core list --json >"$tmp/out" 2>/dev/null
list_pid() {  # The pid of the kept core whose id starts with <prefix>, as core list --json writes it.
  perl -e 'local $/; $_ = <STDIN>; my ($p) = /\{"id":"\Q$ARGV[0]\E[^"]*"[^{}]*?"pid":(null|"[^"]*"|[0-9]+)/; print $p // "none"' "$1" < "$tmp/out"
}
check "core pull: leading zeros: the pid is a number" 123 "$(list_pid zeros-)"
check "core pull: more digits than a pid: no pid" null "$(list_pid digits-)"
check "core pull: more digits than a pid: kept in the name" yes "$([[ "$(core_ids)" == *digits-99999999999-* ]] && echo yes || echo "no: $(core_ids)")"
check "core pull: a long name: its first 100 bytes in the id" yes \
  "$([[ "$(core_ids)" =~ (^| )M{100}-[0-9]{8}-[0-9]{6}-4242\  ]] && echo yes || echo "no: $(core_ids)")"
check "core pull: a long name: kept whole in info.json" "$long" "$(info_field "$(cd "$home/cores" && echo M*)" name)"
check "core pull, odd names: removed from QNX" notes.txt "$(ls "$tmp/dumper")"
rm -rf "$home/cores" "$tmp/dumper"
FAKE_PROG=bytes run --json "$tmp/prog"
check "run: bad UTF-8 and control characters: valid JSON" valid "$(valid_json "$tmp/out")"
printf 'data\n' > "$tmp/data.txt"
rm -f "$tmp/ssh-log"
FAKE_PROG=exit:0 run --json --file "$tmp/data.txt" "$tmp/prog"
check "run: --file is deployed" 0 "$status"
check "run: a deploy directory in /tmp" 1 "$(grep -c 'scp .*:/tmp/qnx-mac-' "$tmp/ssh-log")"
FAKE_PROG=exit:0 run --json "$tmp/prog"
check "run: each run gets its own deploy directory" 2 "$(sed -n 's/^scp .*:\/tmp\///p' "$tmp/ssh-log" | sort -u | grep -c .)"
check "run: nothing left behind after a run" "" "$(ls "$tmp/remote")"
rm -f "$tmp/ssh-log" "$tmp/refused"
FAKE_SSH_REFUSE=2 FAKE_PROG=exit:0 run --json "$tmp/prog"
check "run: survives connections refused under load" 0 "$status"
# A reset that ssh doesn't report (QEMU's backlog of one; LogLevel=ERROR): status 255 with nothing
# printed. Before the run's command started, it is tried again, once a new connection has made sure
# that the attempt never started and now can't; after it started, never, so that the program never
# runs twice.
rm -f "$tmp/ssh-log" "$tmp/silent" "$tmp/runs"
FAKE_SSH_SILENT=1 FAKE_PROG=count run --json "$tmp/prog"
check "run: a silent reset before the program started is tried again" "0 counted" "$status $(json_field stdout)"
check "run: a silent reset before the program started: the program ran once" 1 "$(cat "$tmp/runs" 2>/dev/null | grep -c run)"
check "run: a silent reset before the program started: the attempt was claimed first" 1 "$(grep -c "mkdir \"\$c\"" "$tmp/ssh-log")"
check "run: a silent reset before the program started: nothing left behind" "" "$(ls -A "$tmp/remote")"
rm -f "$tmp/ssh-log" "$tmp/silent" "$tmp/runs" "$tmp/lost"
FAKE_SSH_LOSE=1 FAKE_COUNT_SLEEP=2 FAKE_PROG=count run --json "$tmp/prog"
check "run: a silent loss after the program started: 126" 126 "$status"
check "run: a silent loss after the program started: says so" \
  "lost the connection to the VM (ssh failed without a message, after the program had started)" "$(json_field error)"
sleep 2.5
check "run: a silent loss after the program started: the program ran once" 1 "$(cat "$tmp/runs" 2>/dev/null | grep -c run)"
check "run: a silent loss after the program started: nothing left behind" "" "$(ls -A "$tmp/remote")"
# Silent resets of every connection: the run's tries and the checks run out, and it says so.
rm -f "$tmp/silent" "$tmp/runs"
FAKE_SSH_SILENT=1000 FAKE_PROG=count run --json --timeout 20 "$tmp/prog"
check "run: silent resets of every connection: 126" 126 "$status"
check "run: silent resets of every connection: never ran" 0 "$(cat "$tmp/runs" 2>/dev/null | grep -c run)"
check "run: silent resets of every connection: says why it gave up, and what to do" \
  "lost the connection to the VM (ssh failed without a message, and a new connection couldn't tell whether the program had started); it may still start in the VM: run qnx-mac vm stop before running it again" \
  "$(json_field error)"
# Its directory couldn't be removed either, as on a VM that no longer answers.
rm -rf "${tmp:?}/remote" "$tmp/silent"

# The program runs in its deploy directory.
FAKE_PROG=cwd run --json "$tmp/prog"
check "run: the working directory is the deploy directory" yes \
  "$([[ "$(json_field stdout)" == "$tmp/remote/qnx-mac-"* ]] && echo yes || echo "no: $(json_field stdout)")"

# The deploy directory goes first on the library path, as /system/qnx-mac does in a one-shot run.
env -u LD_LIBRARY_PATH FAKE_PROG=libpath QNX_MAC_HOME="$home" "$root/bin/qnx-mac" run --json "$tmp/prog" >"$tmp/out" 2>"$tmp/err"
deployed="$(json_field stdout | sed -n 1p)"
check "run: the deploy directory is on QNX's library path" "$deployed:/proc/boot:/system/lib:/system/lib/dll" \
  "$(json_field stdout | sed -n 2p)"
# The program's environment is a one-shot run's, without the variables sshd adds.
SSH_CLIENT=x SSH_CONNECTION=x USER=x LOGNAME=x SHELL=/bin/sh FAKE_PROG=env run --json "$tmp/prog"
check "run: no variables from sshd" "" "$(json_field stdout | grep -E '^(SSH_[A-Z_]*|USER|LOGNAME|SHELL|MAIL)=')"
LD_LIBRARY_PATH=/other FAKE_PROG=libpath run --json "$tmp/prog"
deployed="$(json_field stdout | sed -n 1p)"
check "run: the existing library path is kept after it" "$deployed:/other" "$(json_field stdout | sed -n 2p)"
# --env in the persistent VM: the variables are the program's, intact, and LD_LIBRARY_PATH's value
# goes after the deploy directory.
FAKE_PROG=vars run --json --env "${envs[0]}" --env "${envs[1]}" --env "${envs[2]}" --env "${envs[3]}" "$tmp/prog"
check "run --env: the run's status" 0 "$status"
check "run --env: the variables reach the program intact" "$(sed '$d' <<< "$expected_env")" "$(json_field stdout | sed '$d')"
FAKE_PROG=libpath run --json --env LD_LIBRARY_PATH=/mine "$tmp/prog"
deployed="$(json_field stdout | sed -n 1p)"
check "run --env LD_LIBRARY_PATH: after the deploy directory" "$deployed:/mine" "$(json_field stdout | sed -n 2p)"
FAKE_PROG=vars run --json --env E1=first --env E1=last "$tmp/prog"
check "run --env twice: the last one wins" "[last]" "$(json_field stdout | sed -n 1p)"
FAKE_PROG=exit:0 run --json --env 'd=x' --env 's=7' --env 'p=1' "$tmp/prog"
check "run --env with the deploy shell's own names: no harm" "0 []" "$status [$(ls "$tmp/remote")]"
run --json --env 2X=1 "$tmp/prog"
check "run --env: a bad name is refused in the VM too" 126 "$status"

# --memcheck in the persistent VM: librcheck's variables are assignments for the program alone, its
# events file is next to the run's directory and comes back over SSH, then goes from QNX.
remote_events() { (cd "$tmp/remote" && ls -d -- *.memcheck* 2>/dev/null); }
# What a run left on QNX: the program, a deploy directory, an events file.
memcheck_left() {
  local left=""
  kill -0 "$(cat "$tmp/fake-prog-pid" 2>/dev/null)" 2>/dev/null && left+=" program"
  local entry
  for entry in "$tmp/remote"/*; do [[ ! -e "$entry" ]] || left+=" ${entry##*/}"; done
  echo "${left# }"
}
rm -f "$tmp/rcheck-env"
FAKE_PROG=rcheck:errors run --json --memcheck "$tmp/prog"
check "persistent --memcheck: the run" "0 persistent" "$status $(json_field vm)"
check "persistent --memcheck: librcheck's variables, the events next to the run's directory" \
  "LD_PRELOAD=librcheck.so MALLOC_CKACCESS=1 MALLOC_CKALLOC=1 MALLOC_DUMP_LEAKS=1 MALLOC_EVENTBTDEPTH=20 MALLOC_FILE=$tmp/remote/qnx-mac-X.memcheck MALLOC_TRACEBTDEPTH=20 MALLOC_VERBOSE=1" \
  "$(rcheck_env | sed 's/qnx-mac-[0-9a-f]*\.memcheck/qnx-mac-X.memcheck/')"
# shellcheck disable=SC2016  # a Perl expression
check "persistent --memcheck: the findings, symbolised" "1 1 memset main" \
  "$(mc '"$m->{error_count} $m->{leak_count} $m->{errors}[0]{function} $m->{errors}[0]{stack}[0]{function}"')"
check "persistent --memcheck: stderr without librcheck's lines" "$(printf 'MALLOC_VERBOSE=12\nthe program'"'"'s own error')" "$(json_field stderr)"
check "persistent --memcheck: the events file is gone from QNX" "" "$(remote_events)"
check "persistent --memcheck: the copy is filtered on QNX" 1 "$(grep -c "grep -v -E '^EV=\[{\]" "$tmp/ssh-log")"
FAKE_PROG=rcheck:errors run --memcheck --memcheck-status 9 "$tmp/prog"
check "persistent plain --memcheck: the program's stderr without librcheck's lines" "$(printf 'MALLOC_VERBOSE=12\nthe program'"'"'s own error')" \
  "$(grep -v '^qnx-mac: \|^  ' "$tmp/err")"
check "persistent plain --memcheck-status 9: 9, and the summary" "9 1 1" \
  "$status $(grep -c '^qnx-mac: memcheck found 1 error and 1 leak (100 bytes)$' "$tmp/err") $(grep -c '^qnx-mac: exiting with 9 (--memcheck-status)' "$tmp/err")"
FAKE_PROG=rcheck:errors run --json --memcheck --env LD_PRELOAD=a.so:b.so --env MALLOC_VERBOSE=0 "$tmp/prog"
check "persistent --memcheck --env: LD_PRELOAD after librcheck, the user's MALLOC_VERBOSE" \
  "LD_PRELOAD=librcheck.so:a.so:b.so MALLOC_CKACCESS=1 MALLOC_CKALLOC=1 MALLOC_DUMP_LEAKS=1 MALLOC_EVENTBTDEPTH=20 MALLOC_TRACEBTDEPTH=20 MALLOC_VERBOSE=0" \
  "$(rcheck_env | sed 's/ MALLOC_FILE=[^ ]*//')"
: > "$tmp/ssh-log"
FAKE_PROG=rcheck:errors run --json "$tmp/prog"
check "persistent without --memcheck: memcheck null, no librcheck, no events copied" "null  0" \
  "$(json_field memcheck) $(rcheck_env) $(grep -c 'memcheck' "$tmp/ssh-log" | head -1)"
: > "$tmp/ssh-log"
# A timeout: the program is killed, but the events it wrote so far are read; leaks weren't looked for.
FAKE_PROG=rcheck:killed run --json --memcheck --timeout 2 "$tmp/prog"
# shellcheck disable=SC2016  # a Perl expression
check "persistent --memcheck, a timeout: 124, the error found before it" "124 1 0 false" \
  "$status $(mc '"$m->{error_count} $m->{leak_count}"') $(mc '$m->{complete}')"
check "persistent --memcheck, a timeout: nothing left on QNX" "" "$(memcheck_left)"

# run --log in the persistent VM: the capture is made by the run's own script, before the program's
# process group is killed, and copied back; a process still running elsewhere isn't the program's.
log_reset
printf '%8d %6d %s\n' 4003 4003 system/bin/unrelated > "$tmp/pidin-alive"
touch "$tmp/shmem/slogger2/unrelated.4003"
FAKE_PROG=slog run --json --log "$tmp/prog"
# shellcheck disable=SC2016
check "persistent --log: the program's and its child's entries" "0 persistent prog:the program wrote this,null:and its child this" \
  "$status $(json_field vm) $(log_field 'map { ($_->{process} // "null") . ":$_->{message}" } @{$l->{entries}}')"
# shellcheck disable=SC2016  # the remote command's own text
check "persistent --log: captured in the run's own connection" 1 "$(grep -c "ssh .*qnx-mac-slog' -l .*wait \$p; s=\$?; .*qnx-mac-slog' -e -N " "$tmp/ssh-log")"
check "persistent --log: the capture's files are gone from QNX" "" "$(cd "$tmp/remote" && ls -d -- *.slog* 2>/dev/null)"
# shellcheck disable=SC2016  # the remote command's own text
check "persistent --log: the reader's text cut at 16 MB, and 1 MB more copied at most" "1 1" \
  "$(grep 'wait \$p; s=\$?' "$tmp/ssh-log" | grep -c "head -c 16777216 '/tmp/qnx-mac-[0-9a-f]*\.slog\.entries'") $(grep -c "head -c 17825792 '/tmp/qnx-mac-[0-9a-f]*\.slog'; s=" "$tmp/ssh-log")"
log_reset
FAKE_PROG=slog run --json --log --max-output 256 "$tmp/prog"
# shellcheck disable=SC2016
check "persistent --log --max-output: the newest entries that fit" "2 0" "$(log_field '"$l->{matched} $l->{omitted}"')"
log_reset
FAKE_PROG=slog run --log "$tmp/prog"
check "persistent --log, text" "qnx-mac: 2 system log entries from the program and its children (slog2):" \
  "$(grep '^qnx-mac: 2 system' "$tmp/err")"
log_reset
: > "$tmp/ssh-log"
FAKE_PROG=slog run --json "$tmp/prog"
check "persistent without --log: log null, nothing captured" "null 0" "$(json_field log) $(grep -c slogger2 "$tmp/ssh-log")"
# A timeout: the program is killed by qnx-mac, and the capture is made then.
log_reset
FAKE_PROG=slogsleep run --json --log --timeout 3 "$tmp/prog"
# shellcheck disable=SC2016
check "persistent --log, a timeout: 124, the entries written before it" "124 2" "$status $(log_field '$l->{matched}')"
check "persistent --log, a timeout: nothing left on QNX" "" "$(memcheck_left)"
# The capture comes after the program's status: it counts neither against --timeout nor in
# run_seconds. A reader that takes 4 seconds, with a timeout of 3.
log_reset
FAKE_READER=slow:4 FAKE_PROG=slog run --json --log --timeout 3 "$tmp/prog"
# shellcheck disable=SC2016
check "persistent --log: a capture longer than the time left: the program's status, its entries, the run's time" \
  "0 2 null yes" "$status $(log_field '"$l->{matched} " . ($l->{error} // "null")') $(json_field run_seconds | perl -ne 'print $_ < 2 ? "yes" : "no: $_"')"
check "persistent --log: nothing left on QNX after it" "" "$(memcheck_left)"
# A capture that runs out of its own time: the reader is killed, the log says why it's missing, and the
# status is the program's.
log_reset
QNX_MAC_LOG_CAPTURE_SECONDS=1 FAKE_READER=slow:30 FAKE_PROG=slog run --json --log "$tmp/prog"
# shellcheck disable=SC2016
check "persistent --log: a capture out of its time: the program's status, why, the reader stopped" \
  "0 qnx-mac's reader of the system log didn't finish within 1s, so the run's log is missing (QNX_MAC_LOG_CAPTURE_SECONDS gives it longer) gone" \
  "$status $(log_field '$l->{error}') $(kill -0 "$(cat "$tmp/reader-pid" 2>/dev/null)" 2>/dev/null && echo running || echo gone)"
check "persistent --log: a capture out of its time: nothing left on QNX" "" "$(memcheck_left)"
# What follows the program (here a capture that takes 30 s) passes the helper's backstop
# (QNX_MAC_TEST_AFTER_SECONDS, a test's stand-in for its 30 s and the capture's time): the remote
# command is stopped, the status is the program's, and librcheck's events, complete since the
# program ended, are still read, then removed.
log_reset
started=$SECONDS
QNX_MAC_TEST_AFTER_SECONDS=2 FAKE_READER=slow:30 FAKE_PROG=rcheck:errors run --json --memcheck --log "$tmp/prog"
# shellcheck disable=SC2016  # Perl expressions
check "persistent backstop: the program's status, librcheck's findings, why the log is missing, soon" \
  "0 1 1 null the system log's capture didn't finish within 2s of the program's end yes" \
  "$status $(mc '"$m->{error_count} $m->{leak_count} " . ($m->{error} // "null")') $(log_field '$l->{error}') \
$([[ $((SECONDS - started)) -lt 15 ]] && echo yes || echo "no: $((SECONDS - started))s")"
check "persistent backstop: nothing left on QNX, the events included" "" "$(memcheck_left)"
check "persistent backstop: the reader stopped" gone \
  "$(kill -0 "$(cat "$tmp/reader-pid" 2>/dev/null)" 2>/dev/null && echo running || echo gone)"
log_reset
QNX_MAC_LOG_CAPTURE_SECONDS=0 FAKE_PROG=slog run --json --log "$tmp/prog"
# shellcheck disable=SC2016
check "persistent --log, QNX_MAC_LOG_CAPTURE_SECONDS=0: the run's JSON valid, one warning on stderr, its entries" "0 valid 1 2" \
  "$status $(valid_json "$tmp/out") $(grep -c 'warning: QNX_MAC_LOG_CAPTURE_SECONDS' "$tmp/err") $(log_field '$l->{matched}')"
log_reset
FAKE_READER=fail FAKE_PROG=slog run --json --log "$tmp/prog"
# shellcheck disable=SC2016
check "persistent --log, the reader fails on QNX: the program's status, the reason" \
  "0 qnx-mac's reader of the system log failed: can't read the system log: No such file or directory" "$status $(log_field '$l->{error}')"
log_reset
rm -rf "$tmp/data/qnx-mac/slog"
# Another checkout's reader, installed in the same VM: it stays (VmKit.pm).
mkdir -p "$tmp/data/qnx-mac/slog/fedcba9876543210"
touch "$tmp/data/qnx-mac/slog/fedcba9876543210/.complete"
: > "$tmp/ssh-log"
FAKE_PROG=slog run --json --log "$tmp/prog"
# shellcheck disable=SC2016
check "persistent --log: the reader installed in the VM once, then used" "0 2 1" \
  "$status $(log_field '$l->{matched}') $(grep -c "^scp .*qnx-mac-slog-$reader_key .*/data/qnx-mac/slog/$reader_key\.qnx-mac-" "$tmp/ssh-log")"
check "persistent --log: the reader's directory" "$(printf '%s\n' .complete qnx-mac-slog)" "$(ls -A "$tmp/data/qnx-mac/slog/$reader_key")"
check "persistent --log: another checkout's reader stays, no lock left" "$(printf '%s\n' "$reader_key" fedcba9876543210 | sort)" \
  "$(ls -A "$tmp/data/qnx-mac/slog")"
# The reader can't be built (no target files): the run goes on, and its log says why.
mv "$home/tools" "$home/tools.kept"
log_reset
FAKE_PROG=slog run --json --log "$tmp/prog"
# shellcheck disable=SC2016
check "persistent --log, the reader can't be built: the program's status, why" "0 logged couldn't build qnx-mac's reader of the system log" \
  "$status $(json_field stdout) $(log_field '$l->{error} =~ s/ \(.*//r')"
mv "$home/tools.kept" "$home/tools"
rm -rf "$tmp/shmem/slogger2" "$tmp/slog-lines" "$tmp/pidin-alive"
FAKE_PROG=rcheck:killed run --memcheck --timeout 2 "$tmp/prog"
check "persistent plain --memcheck, a timeout: the error, and that leaks weren't looked for" "1 1" \
  "$(grep -c '^qnx-mac: memcheck found 1 error$' "$tmp/err") $(grep -c "^qnx-mac: the program didn't exit normally, so librcheck didn't look for leaks$" "$tmp/err")"
# Ctrl-C: the events file goes with the program.
rm -f "$tmp/fake-prog-pid"
perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash -c 'QNX_MAC_HOME="$1" FAKE_PROG=rcheck:killed exec "${@:2}"' _ "$home" \
  "$root/bin/qnx-mac" run --json --memcheck "$tmp/prog" >"$tmp/out" 2>"$tmp/err" &
runner=$!
for _ in $(seq 1 50); do [[ -s "$tmp/fake-prog-pid" ]] && break; sleep 0.1; done
kill -INT -- "-$runner"
wait "$runner" 2>/dev/null
status=$?
sleep 0.5
check "persistent --memcheck, Ctrl-C: 130, one result" "130 valid" "$status $(valid_json "$tmp/out")"
check "persistent --memcheck, Ctrl-C: nothing left on QNX, the events included" "" "$(memcheck_left)"
# SSH carries up to 16 MB of events; beyond that the result says they were cut.
FAKE_PROG=rcheck:big FAKE_RCHECK_LEAKS=230000 run --json --memcheck "$tmp/prog"
# shellcheck disable=SC2016  # a Perl expression
check "persistent --memcheck, 20 MB of events: cut at 16 MB, and said" "0 true yes" \
  "$status $(mc '$m->{truncated}') $(mc '$m->{error} =~ /larger than 16.0 MB/ ? "yes" : $m->{error}')"
# shellcheck disable=SC2016  # a Perl expression
check "persistent --memcheck, cut: 100 leaks listed" 100 "$(mc 'scalar @{ $m->{leaks} }')"
FAKE_PROG=rcheck:ubsan QNX_MAC_SYSROOT="$build_sysroot" run --json "$tmp/ub/prog"
check "persistent: UBSan's report" "src/ub.c:3" "$(perl -MJSON::PP -e 'local $/; my $u = decode_json(<STDIN>)->{ubsan}[0]; print "$u->{file}:$u->{line}"' < "$tmp/out")"
FAKE_PROG=rcheck:ubsan run --json "$tmp/prog"
check "persistent, a program without UBSan's runtime: no ubsan" null "$(json_field ubsan)"
# A crash, as in a one-shot run.
FAKE_PROG=rcheck:crash run --json --memcheck "$tmp/prog"
# shellcheck disable=SC2016  # a Perl expression
check "persistent --memcheck, a crash: 139, SIGSEGV, the signal the one error" "139 SIGSEGV memcheck 1 15 1 false" \
  "$status $(json_field signal) $(json_field signal_source) $(mc '"$m->{error_count} $m->{errors}[0]{code} $m->{internal_error_count} " . ($m->{complete} ? "true" : "false")')"
check "persistent --memcheck, a crash: librcheck's lines out of stderr" "$(printf 'MALLOC_VERBOSE=12\nthe program'"'"'s own error')" "$(json_field stderr)"
FAKE_PROG=rcheck:crash run --memcheck "$tmp/prog"
check "persistent plain --memcheck, a crash: the status line, and why no leaks" "1 1" \
  "$(grep -c '^qnx-mac: exit status 139 (SIGSEGV, caught by librcheck, which ended the program with SIGABRT) after' "$tmp/err") $(grep -c "^qnx-mac: the program got SIGSEGV, and librcheck doesn't look for leaks then$" "$tmp/err")"
# The events can't be copied: said, not fatal, and the file is removed from QNX all the same.
FAKE_MEMCHECK_COPY=fail FAKE_PROG=rcheck:errors run --json --memcheck "$tmp/prog"
# shellcheck disable=SC2016  # a Perl expression
check "persistent --memcheck, the copy fails: said, the program's status" "0 yes" \
  "$status $(mc '$m->{error} =~ /\Acouldn.t copy librcheck.s events from the VM: Connection to 127.0.0.1 closed/ ? "yes" : $m->{error}')"
check "persistent --memcheck, the copy fails: the events are gone from QNX" "" "$(memcheck_left)"

# --coverage in the persistent VM: LLVM_PROFILE_FILE is an assignment for the program alone, in a
# directory next to the run's; the profiles come back over SSH after the program, also after a
# timeout, and go from QNX however the run ends.
# shellcheck disable=SC2016
coverage_persistent_checks() {
  FAKE_PROG=coverage:ok run --json --coverage="$tmp/pcov" "$tmp/cov/prog"
  check "persistent --coverage: the run, one profile, complete" "0 persistent 1 true null" \
    "$status $(json_field vm) $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{complete}') $(cov '$c->{error}')"
  check "persistent --coverage: LLVM_PROFILE_FILE next to the run's directory" "$tmp/remote/qnx-mac-X.coverage/%m.profraw" \
    "$(sed 's/qnx-mac-[0-9a-f]*\.coverage/qnx-mac-X.coverage/' "$tmp/coverage-env")"
  check "persistent --coverage: the profile, the summary" "yes $cov_lines" \
    "$(cmp -s "$(cov '$c->{profiles}[0]')" "$FAKE_COVERAGE_PROFILE" && echo yes) $(cov '"$c->{summary}{lines}{count} $c->{summary}{lines}{covered} $c->{summary}{functions}{count} $c->{summary}{functions}{covered}"')"
  check "persistent --coverage: nothing left on QNX" "" "$(memcheck_left)"
  # A timeout: the program is killed; what it wrote comes back. In plain mode that is what it wrote
  # itself (or a child): said. In continuous mode the counts are kept, and complete.
  FAKE_PROG=coverage:hang run --json --timeout 2 --coverage="$tmp/pcov-timeout" "$tmp/cov/prog"
  check "persistent --coverage, a timeout: 124, the profile it wrote, not complete, said" "124 1 false yes" \
    "$status $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{complete}') $(cov '$c->{warning} =~ /killed at the timeout before it could write its own profile/ ? "yes" : $c->{warning}')"
  check "persistent --coverage, a timeout: nothing left on QNX" "" "$(memcheck_left)"
  FAKE_PROG=coverage:hang run --json --timeout 2 --coverage="$tmp/pcov-timeout2" --coverage-continuous "$tmp/cov/continuous/prog"
  check "persistent --coverage-continuous, a timeout: the counts kept, complete" "124 1 true true" \
    "$status $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{continuous}') $(cov '$c->{complete}')"
  # Ctrl-C: one result, and the profiles go with the program.
  rm -f "$tmp/fake-prog-pid"
  perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash -c 'QNX_MAC_HOME="$1" FAKE_PROG=coverage:hang exec "${@:2}"' _ "$home" \
    "$root/bin/qnx-mac" run --json --coverage="$tmp/pcov-int" "$tmp/cov/prog" >"$tmp/out" 2>"$tmp/err" &
  local runner=$!
  for _ in $(seq 1 50); do [[ -s "$tmp/fake-prog-pid" ]] && break; sleep 0.1; done
  kill -INT -- "-$runner"
  wait "$runner" 2>/dev/null
  status=$?
  sleep 0.5
  check "persistent --coverage, Ctrl-C: 130, one result, no profile" "130 valid 0" "$status $(valid_json "$tmp/out") $(cov 'scalar @{ $c->{profiles} // [] }')"
  check "persistent --coverage, Ctrl-C: nothing left on QNX, the profiles included" "" "$(memcheck_left)"
  # The copy's time: it goes on while its data keeps coming, so that a large profile has the time it
  # needs (QNX_MAC_COVERAGE_SSH_IDLE: the seconds with nothing new that end it), and when it stops, the
  # files that came whole (those of at most 1 MB come first) are kept.
  printf '%s\n' '$| = 1;' 'my ($stall, $pause) = split /,/, $ENV{FAKE_COVERAGE_PACE};' 'my ($n, $stalled) = (0, 0);' \
    'while (my $line = <STDIN>) {' '  print $line;' '  select(undef, undef, undef, $pause) if $pause > 0 && ++$n % 5000 == 0;' \
    '  if ($stall > 0 && !$stalled && $line =~ /coverage-file-end/) { $stalled = 1; sleep $stall }' '}' > "$tmp/pace.pl"
  QNX_MAC_COVERAGE_SSH_IDLE=1 FAKE_COVERAGE_PACE=0,0.4 FAKE_PROG=coverage:bigsmall run --json --coverage="$tmp/pcov-slow" "$tmp/cov/prog"
  check "persistent --coverage, a copy longer than the idle time, its data coming: every file" "0 1 yes" \
    "$status $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{warning} =~ /\A1 file in the run.s profile directory on QNX wasn.t a profile/ ? "yes" : $c->{warning}')"
  QNX_MAC_COVERAGE_SSH_IDLE=2 FAKE_COVERAGE_PACE=8,0 FAKE_PROG=coverage:bigsmall run --json --coverage="$tmp/pcov-stall" "$tmp/cov/prog"
  check "persistent --coverage, a copy that stops coming: the small profile kept, said, not complete" "0 1 false yes yes" \
    "$status $(cov 'scalar @{ $c->{profiles} }') $(cov '$c->{complete}') $(cov '$c->{warning} =~ /only 1 of the run.s profiles came back before the copy stopped \(couldn.t copy the profiles from the VM \(nothing came for 2s, after \d+s\)\); the rest were lost/ ? "yes" : $c->{warning}') $(cmp -s "$(cov '$c->{profiles}[0]')" "$FAKE_COVERAGE_PROFILE" && echo yes)"
  check "persistent --coverage, a copy that stops coming: nothing left on QNX" "" "$(memcheck_left)"
  # A profile directory whose run is gone (a process the program left wrote it again) goes at the
  # next run; one of a run still going (its directory on the Mac, with its token) stays.
  mkdir -p "$tmp/remote/qnx-mac-00000000deadbeef.coverage" "$tmp/remote/qnx-mac-1111111111111111.coverage" "$vm/run.$$.live"
  : > "$tmp/remote/qnx-mac-00000000deadbeef.coverage/1_0.profraw"
  echo qnx-mac-1111111111111111 > "$vm/run.$$.live/token"
  FAKE_PROG=exit:0 run --json "$tmp/prog"
  check "persistent run: another run's profile directory: gone if that run is, kept if not" "qnx-mac-1111111111111111.coverage" \
    "$(find "$tmp/remote" -mindepth 1 -maxdepth 1 -name '*.coverage' -exec basename {} \; | sort | tr '\n' ' ' | sed 's/ $//')"
  rm -rf "$tmp/remote/qnx-mac-1111111111111111.coverage" "$vm/run.$$.live"
  # The copy fails: said, not fatal, and the profiles are removed from QNX all the same.
  FAKE_COVERAGE_COPY=fail FAKE_PROG=coverage:ok run --json --coverage="$tmp/pcov-fail" "$tmp/cov/prog"
  check "persistent --coverage, the copy fails: said, the program's status" "0 yes" \
    "$status $(cov '$c->{error} =~ /\Acouldn.t copy the profiles from the VM: Connection to 127.0.0.1 closed/ ? "yes" : $c->{error}')"
  check "persistent --coverage, the copy fails: the profiles are gone from QNX" "" "$(memcheck_left)"
}
coverage_persistent_checks

# UBSan's runtime: installed once in the VM's /data/qnx-mac/lib/<checksum>, from the target files, put
# on the library path. Other versions stay until they have gone unused for 30 days (the modification
# time of their .complete, or of the directory without one), since checkouts that share the VM may
# each use theirs: only <16 hex digits> directories go, never an install under way.
# Usage: aged <days> <path>...: sets their modification time to <days> ago.
aged() {
  local days="$1"
  shift
  touch -t "$(date -v-"${days}"d +%Y%m%d%H%M.%S)" "$@"
}
lib="$tmp/data/qnx-mac/lib"
rm -rf "$lib"
mkdir -p "$tmp/sysroot/target/qnx/aarch64le/lib" "$lib/0123456789abcdef" "$lib/0123456789abcde0" "$lib/0123456789abcde1" \
  "$lib/notakey" "$lib/0123456789abcde2.qnx-mac-123"
touch "$lib/0123456789abcdef/.complete" "$lib/0123456789abcde0/.complete"
aged 29 "$lib/0123456789abcdef/.complete"
aged 31 "$lib/0123456789abcde0/.complete" "$lib/0123456789abcde1"
aged 40 "$lib/notakey" "$lib/0123456789abcde2.qnx-mac-123"
echo ubsan > "$tmp/sysroot/target/qnx/aarch64le/lib/libubsan.so.1"
echo stdcxx > "$tmp/sysroot/target/qnx/aarch64le/lib/libstdc++.so.6"
: > "$tmp/ssh-log"
FAKE_PROG=libpath run --json "$tmp/ub/prog"
libs_dir="$(cd "$lib" 2>/dev/null && for d in *; do [[ ! -d "$d" || "$d" == 0123456789abcde* || "$d" == notakey ]] || printf '%s ' "$d"; done | sed 's/ $//')"
check "persistent, a UBSan program: runs" 0 "$status"
check "persistent, a UBSan program: one directory, named by checksum" yes "$([[ "$libs_dir" =~ ^[0-9a-f]{16}$ ]] && echo yes || echo "no: $libs_dir")"
check "persistent, a UBSan program: versions unused for 30 days gone, the rest kept, no lock left" \
  "$(printf '%s\n' "$libs_dir" 0123456789abcde2.qnx-mac-123 0123456789abcdef notakey | LC_ALL=C sort)" "$(cd "$lib" && find . -mindepth 1 -maxdepth 1 | sed 's|^\./||' | LC_ALL=C sort)"
check "persistent, a UBSan program: the libraries, complete" "ubsan stdcxx yes" \
  "$(cat "$tmp/data/qnx-mac/lib/$libs_dir/libubsan.so.1" "$tmp/data/qnx-mac/lib/$libs_dir/libstdc++.so.6" 2>/dev/null | tr '\n' ' ')$([[ -f "$tmp/data/qnx-mac/lib/$libs_dir/.complete" ]] && echo yes)"
deployed="$(json_field stdout | sed -n 1p)"
check "persistent, a UBSan program: on the library path, after the program's directory" "$deployed:/data/qnx-mac/lib/$libs_dir:" \
  "$(json_field stdout | sed -n 2p | sed "s#$tmp/data#/data#" | cut -d: -f1,2):"
check "persistent, a UBSan program: copied once" 1 "$(grep -c '^scp .*libubsan.so.1' "$tmp/ssh-log")"
# Each use marks it: a run of its own after 40 days keeps it, and starts its 30 days again.
aged 40 "$lib/$libs_dir/.complete"
FAKE_PROG=libpath run --json "$tmp/ub/prog"
check "persistent, a UBSan program again: not copied again" "0 1" "$status $(grep -c '^scp .*libubsan.so.1' "$tmp/ssh-log")"
# The kit's check, reset silently: tried again (it only marks the kit, and is safe to repeat).
rm -f "$tmp/reset-on"
FAKE_SSH_RESET_ON='qk_d=' FAKE_PROG=libpath run --json "$tmp/ub/prog"
check "persistent, a UBSan program, the kit's check reset silently: tried again" "0 1 yes" \
  "$status $(grep -c '^scp .*libubsan.so.1' "$tmp/ssh-log") $([[ -e "$tmp/reset-on" ]] && echo yes || echo no)"
check "persistent, a UBSan program again: its version marked as used" yes \
  "$([[ -f "$lib/$libs_dir/.complete" && -z "$(find "$lib/$libs_dir/.complete" -mtime +60s)" ]] && echo yes || echo no)"
# The lock: one that another call holds is waited for, then the unused versions go; one left behind
# (older than 10 seconds) is taken over.
mkdir -p "$lib/0123456789abcde3" "$lib/.qnx-mac-lock"
aged 31 "$lib/0123456789abcde3"
(sleep 1.5; rmdir "$lib/.qnx-mac-lock") &
started=$SECONDS
FAKE_PROG=libpath run --json "$tmp/ub/prog"
wait
check "persistent, the kits' lock held by another call: waited for" "0 gone yes" \
  "$status $([[ -e "$lib/0123456789abcde3" ]] && echo there || echo gone) $([[ $((SECONDS - started)) -ge 1 ]] && echo yes || echo no)"
mkdir -p "$lib/0123456789abcde3" "$lib/.qnx-mac-lock"
aged 31 "$lib/0123456789abcde3"
touch -t "$(date -v-20S +%Y%m%d%H%M.%S)" "$lib/.qnx-mac-lock"
FAKE_PROG=libpath run --json "$tmp/ub/prog"
check "persistent, the kits' lock left behind: taken over, then released" "0 gone gone" \
  "$status $([[ -e "$lib/0123456789abcde3" ]] && echo there || echo gone) $([[ -e "$lib/.qnx-mac-lock" ]] && echo there || echo gone)"
FAKE_PROG=libpath run --json "$tmp/prog"
check "persistent, a program without UBSan: not on its path" 0 "$(json_field stdout | grep -c 'qnx-mac/lib')"
rm "$tmp/sysroot/target/qnx/aarch64le/lib/libstdc++.so.6"
run --json "$tmp/ub/prog"
check "persistent, a UBSan program, the runtime not in the target files: 126, says so" "126 yes" \
  "$status $(if [[ "$(json_field error)" == *"needs libstdc++.so.6 (UBSan's runtime"*"qnx-mac setup --sync-only"* ]]; then echo yes; else json_field error; fi)"
echo stdcxx > "$tmp/sysroot/target/qnx/aarch64le/lib/libstdc++.so.6"

# The claims of a run's attempts (vm-run.pl's claim_prefix) stay until the run's end, beside its
# directory: a step lost silently once it had run is never run again (a new connection can't take a
# finished attempt for one that never started), and a program can't remove its own run's claim.
claims_reset() {
  rm -f "$tmp/ssh-log" "$tmp/dropped" "$tmp/reset-on" "$tmp/silent" "$tmp/runs" "$tmp/lost" "$tmp/late" \
    "$tmp/blackout" "$tmp/late-pids"
}
# How many connections' commands held <text>, and the claims left on QNX.
sent() { grep -c -- "$1" "$tmp/ssh-log"; }
claims_left() { find "$tmp/remote" -maxdepth 1 -name '*.claim.*' 2>/dev/null | sed 's#.*/##' | tr '\n' ' '; }
# shellcheck disable=SC2016  # the remote commands' own text
{
  claims_reset; rm -rf "$tmp/dumper"
  FAKE_SSH_DROP='rm -f "$f"' FAKE_PROG=crash run --json --no-core "$tmp/prog"
  check "--no-core, the core's removal lost once it had run: not run again" "139 1 1" \
    "$status $(sent 'rm -f "$f"') $(sent "mkdir \"\$c\"")"
  check "--no-core, the core's removal lost once it had run: no claim left" "" "$(claims_left)"
  claims_reset; rm -rf "$tmp/dumper"
  FAKE_SSH_RESET_ON='rm -f "$f"' FAKE_PROG=crash run --json --no-core "$tmp/prog"
  check "--no-core, the core's removal reset before it ran: claimed, run again" "139 --no-core 2" \
    "$status $(core_field skipped) $(sent 'rm -f "$f"')"
  check "--no-core, the core's removal reset before it ran: no claim left" "" "$(claims_left)"
  claims_reset; rm -rf "$tmp/dumper" "$home/cores"
  FAKE_SSH_DROP='exec cat "$f.run"' FAKE_PROG=crash run --json "$tmp/prog"
  skipped="$(core_field skipped)"
  [[ "$skipped" != "couldn't copy it from QNX: ssh failed without a message, after the command had started; it is still at /data/var/dumper/prog-"* ]] ||
    skipped=said
  check "a core's copy lost once it had run: not run again, said, given back" "139 1 said yes" \
    "$status $(sent 'exec cat "$f.run"') $skipped $([[ -n "$(ls "$tmp/dumper" 2>/dev/null)" ]] && echo yes || echo no)"
  rm -rf "$tmp/dumper"
  claims_reset
  FAKE_SSH_DROP="grep -v -E '^EV=" FAKE_PROG=rcheck:errors run --json --memcheck "$tmp/prog"
  check "--memcheck, the events' copy lost once it had run: not run again, said" "0 1 yes" \
    "$status $(sent "grep -v -E '^EV=") $(mc '$m->{error} =~ /\Acouldn.t copy librcheck.s events from the VM: ssh failed without a message/ ? "yes" : $m->{error}')"
  check "--memcheck, the events' copy lost: nothing left on QNX" "" "$(memcheck_left)"
  claims_reset
  FAKE_SSH_DROP=coverage-file-end FAKE_PROG=coverage:ok run --json --coverage="$tmp/pcov-drop" "$tmp/cov/prog"
  check "--coverage, the profiles' copy lost once it had run: not run again, said" "0 1 false yes" \
    "$status $(sent coverage-file-end) $(cov '$c->{complete}') $(cov '$c->{error} =~ /ssh failed without a message/ ? "yes" : $c->{error}')"
  check "--coverage, the profiles' copy lost: nothing left on QNX" "" "$(memcheck_left)"
  claims_reset; log_reset
  FAKE_SSH_DROP=".slog'; s=" FAKE_PROG=slog run --json --log "$tmp/prog"
  check "--log, the capture's copy lost once it had run: not run again, said" "0 1 couldn't copy the system log's entries from the VM: ssh failed without a message, after the command had started" \
    "$status $(sent ".slog'; s=") $(log_field '$l->{error}')"
  check "--log, the capture's copy lost: nothing left on QNX" "" "$(memcheck_left)"
  claims_reset; log_reset
  FAKE_SSH_RESET_ON=".slog'; s=" FAKE_PROG=slog run --json --log "$tmp/prog"
  check "--log, the capture's copy reset before it ran: claimed, run again" "0 2 2" \
    "$status $(sent ".slog'; s=") $(log_field '$l->{matched}')"
  check "--log, the capture's copy reset: nothing left on QNX" "" "$(memcheck_left)"
  rm -rf "$tmp/shmem/slogger2" "$tmp/slog-lines"
}
# The run's own claim is beside its directory: a program that removes what qnx-mac keeps in its
# directory, and whose connection is then lost silently, still runs once.
claims_reset
FAKE_SSH_LOSE=1 FAKE_COUNT_SLEEP=2 FAKE_PROG=countrm run --json "$tmp/prog"
check "run: a program that removes qnx-mac's files in its directory, then a silent loss: 126, started" \
  "126 lost the connection to the VM (ssh failed without a message, after the program had started)" "$status $(json_field error)"
sleep 2.5
check "run: a program that removes qnx-mac's files in its directory: ran once" 1 "$(cat "$tmp/runs" 2>/dev/null | grep -c run)"
check "run: a program that removes qnx-mac's files in its directory: nothing left behind" "" "$(ls -A "$tmp/remote")"
# The run's command removes its own claims as it ends, after its directory: a run that ended well
# makes no connection after its own, and one whose output was lost once it had run to its end is
# taken for one that started, never run again.
claims_reset
FAKE_PROG=count run --json "$tmp/prog"
check "run: a plain run: one connection, the run's own, and nothing left behind" "0 1 1|" \
  "$status $(cat "$tmp/runs" 2>/dev/null | grep -c run) $(grep -c '^ssh ' "$tmp/ssh-log")|$(ls -A "$tmp/remote")"
claims_reset
FAKE_SSH_DROP='.qnx-mac-shell' FAKE_PROG=count run --json "$tmp/prog"
check "run: the output lost once the run's command had ended: 126, started, ran once, nothing left" \
  "126 lost the connection to the VM (ssh failed without a message, after the program had started) 1|" \
  "$status $(json_field error) $(cat "$tmp/runs" 2>/dev/null | grep -c run)|$(ls -A "$tmp/remote")"
# A claim that QNX won't let qnx-mac make (a full or read-only /tmp): the program never runs, and the
# run says why.
claims_reset
FAKE_SSH_RO_ON='.qnx-mac-shell' FAKE_PROG=count run --json "$tmp/prog"
error="$(json_field error)"
[[ "$error" != "couldn't start the program in the VM: qnx-mac couldn't mark its attempt as started (mkdir: "*"Permission denied)" ]] ||
  error=said
check "run: the run's claim can't be made: 126, why" "126 said" "$status $error"
check "run: the run's claim can't be made: never ran, nothing left behind" "0|" "$(cat "$tmp/runs" 2>/dev/null | grep -c run)|$(ls -A "$tmp/remote")"
claims_reset; log_reset
# shellcheck disable=SC2016
FAKE_SSH_RO_ON=".slog'; s=" FAKE_PROG=slog run --json --log "$tmp/prog"
# shellcheck disable=SC2016
check "--log: the copy's claim can't be made: the program's status, why" "0 yes" \
  "$status $(log_field '$l->{error} =~ /\Acouldn.t copy the system log.s entries from the VM: qnx-mac couldn.t mark its attempt as started \(mkdir: .*Permission denied\)\z/ ? "yes" : $l->{error}')"
rm -rf "$tmp/shmem/slogger2" "$tmp/slog-lines"
# An attempt whose command QNX's sshd starts only after its connection failed silently, with no
# connection getting through for a while: a check that can't be made gives up (126); the program
# never runs, since the run's directory was removed before the attempt started.
claims_reset
FAKE_SSH_LATE='.qnx-mac-shell' FAKE_SSH_LATE_SECONDS=7 FAKE_SSH_BLACKOUT=4 FAKE_PROG=count run --json "$tmp/prog"
check "run: an attempt started late, after the checks failed: 126" "126 lost the connection to the VM (ssh failed without a message, and a new connection couldn't tell whether the program had started)" \
  "$status $(json_field error)"
while read -r late; do while kill -0 "$late" 2>/dev/null; do sleep 0.2; done; done < "$tmp/late-pids"
check "run: an attempt started late, after the checks failed: never ran" 0 "$(cat "$tmp/runs" 2>/dev/null | grep -c run)"
rm -rf "${tmp:?}/remote"/qnx-mac-*.claim.*
# The open case: no connection gets through for longer than the checks and the cleanup take, so the
# run's directory stays, and the attempt that sshd starts after that runs the program once. The error
# says so, and what to do.
claims_reset
FAKE_SSH_LATE='.qnx-mac-shell' FAKE_SSH_LATE_SECONDS=16 FAKE_SSH_BLACKOUT=14 FAKE_PROG=count run --json "$tmp/prog"
check "run: an attempt started late, after the checks and the cleanup failed: 126, may still start" \
  "126 lost the connection to the VM (ssh failed without a message, and a new connection couldn't tell whether the program had started); it may still start in the VM: run qnx-mac vm stop before running it again" \
  "$status $(json_field error)"
while read -r late; do while kill -0 "$late" 2>/dev/null; do sleep 0.2; done; done < "$tmp/late-pids"
check "run: an attempt started late, after the checks and the cleanup failed: ran once, later" 1 "$(cat "$tmp/runs" 2>/dev/null | grep -c run)"
rm -rf "${tmp:?}/remote"/qnx-mac-*.claim.*
# The run's command ends (it removes its directory, then its claims) while the check of its attempt,
# after a silent loss, is between its tests: a stand-in mkdir on QNX widens that moment, in the check's
# mkdir of the attempt's claim (the second mkdir of <dir>.claim.run.1; the attempt's own is the first).
# FAKE_MKDIR_SLOW=before:<s> waits before it, so that the claim is gone and the check's mkdir makes it;
# after:<s> waits after a mkdir that failed (the claim was there), so that the claim is gone when the
# check looks again. Either way the program ran once to its end: never taken for one that didn't start.
cat > "$tmp/bin/mkdir" <<'MKDIR'
#!/bin/bash
last="${!#}"
if [[ -n "${FAKE_MKDIR_SLOW:-}" && "$last" == *.claim.run.1 ]]; then
  n="$(grep -cxF -- "$last" "$FAKE_DIR/mkdir-calls" 2>/dev/null)"
  printf '%s\n' "$last" >> "$FAKE_DIR/mkdir-calls"
  if [[ "${n:-0}" -ge 1 ]]; then
    [[ "${FAKE_MKDIR_SLOW%%:*}" != before ]] || sleep "${FAKE_MKDIR_SLOW#*:}"
    /bin/mkdir "$@" && exit 0
    s=$?
    [[ "${FAKE_MKDIR_SLOW%%:*}" != after ]] || sleep "${FAKE_MKDIR_SLOW#*:}"
    exit "$s"
  fi
fi
exec /bin/mkdir "$@"
MKDIR
chmod +x "$tmp/bin/mkdir"
for slow in before after; do
  claims_reset; rm -f "$tmp/mkdir-calls"
  FAKE_MKDIR_SLOW="$slow:4" FAKE_SSH_LOSE=1 FAKE_COUNT_SLEEP=2 FAKE_PROG=count run --json "$tmp/prog"
  check "run: the run's command ended during its attempt's check (mkdir slow $slow): 126, started" \
    "126 lost the connection to the VM (ssh failed without a message, after the program had started)" "$status $(json_field error)"
  check "run: the run's command ended during its attempt's check (mkdir slow $slow): ran once, the check's mkdir slowed" \
    "1 2" "$(cat "$tmp/runs" 2>/dev/null | grep -c run) $(grep -c 'claim[.]run[.]1$' "$tmp/mkdir-calls")"
  rm -rf "${tmp:?}/remote"/qnx-mac-*.claim.*
done
rm -f "$tmp/bin/mkdir" "$tmp/mkdir-calls"

# What the program leaves running in its process group is killed when it exits.
rm -f "$tmp/fake-orphan-pid"
FAKE_PROG=orphan run --json "$tmp/prog"
check "run: a child left running: the run's status" 0 "$status"
sleep 0.3
check "run: a child left running is killed" stopped "$(qemu_left2 "$(cat "$tmp/fake-orphan-pid")")"
# All of standard output arrives, although the status comes first on standard error.
FAKE_PROG=big run --json "$tmp/prog"
check "run: 3 MB of output, all of it" 3000000 "$(json_field stdout | wc -c | tr -d ' ')"
# With --json, the output is kept in files, not in memory: 10 MB of output (three times over, in
# output, stdout and stderr) took 150 MB.
FAKE_PROG=big FAKE_BIG_BYTES=10485760 QNX_MAC_HOME="$home" /usr/bin/time -l "$root/bin/qnx-mac" run --json "$tmp/prog" \
  >"$tmp/out" 2>"$tmp/time"
check "run: 10 MB of output, all of it" 10485760 "$(json_field stdout | wc -c | tr -d ' ')"
check "run: 10 MB of output in under 50 MB of memory" yes "$([[ "$(peak_rss "$tmp/time")" -lt 50 ]] && echo yes || echo "no: $(peak_rss "$tmp/time") MB")"
# --max-output in the VM: one 10 MB line is cut at character boundaries, still from files.
FAKE_PROG=big FAKE_BIG_BYTES=10485760 QNX_MAC_HOME="$home" /usr/bin/time -l "$root/bin/qnx-mac" run --json --max-output 65536 \
  "$tmp/prog" >"$tmp/out" 2>"$tmp/time"
check "run --max-output: the run's status" 0 "$(json_field exit_code)"
check "run --max-output: stdout cut" ok "$(cut_check stdout 65536 10485760)"
check "run --max-output: output cut" ok "$(cut_check output 65536 10485765)"
check "run --max-output: short stderr is whole" "done 0" "$(json_field stderr) $(json_field stderr_omitted_bytes)"
check "run --max-output: in under 50 MB of memory" yes "$([[ "$(peak_rss "$tmp/time")" -lt 50 ]] && echo yes || echo "no: $(peak_rss "$tmp/time") MB")"

# A crash keeps its status; a timeout kills the program on the VM and leaves the VM up.
FAKE_PROG=exit:134 run --json "$tmp/prog"
check "run: a crash's status" 134 "$status"
check "run: the signal is named" SIGABRT "$(json_field signal)"
FAKE_PROG="sleep" run --json --timeout 1 "$tmp/prog"
check "timeout: 124" 124 "$status"
check "timeout: JSON error" "the program didn't finish within 1s" "$(json_field error)"
sleep 0.3
check "timeout: the program is killed" stopped "$(qemu_left2 "$(cat "$tmp/fake-prog-pid")")"
check "timeout: its directory is removed" "" "$(ls "$tmp/remote")"
FAKE_QEMU=hang vm_cmd status
check "timeout: the VM is still up" 0 "$status"
rm -f "$tmp/refused"

# Ctrl-C (SIGINT to the process group, as a terminal sends it), SIGTERM and SIGHUP to qnx-mac alone,
# as a harness that kills its child sends them: the program and what it started are killed on QNX,
# its directory is removed, one JSON result comes out with the signal's status, and no helper is
# left to print another one later. Usage: interrupt <signal> group|process|helper [run options...]
interrupt() {
  local signal="$1" target="$2" i
  shift 2
  rm -f "$tmp/fake-prog-pid"
  local wrap=()    # as in interrupt_oneshot
  [[ "${INTERRUPT_STDOUT:-}" != closed ]] || wrap=("$tmp/closed-stdout")
  perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash -c 'QNX_MAC_HOME="$1" FAKE_PROG=sleep exec "${@:2}"' _ "$home" \
    ${wrap[@]+"${wrap[@]}"} "$root/bin/qnx-mac" run "$@" "$tmp/prog" >"$tmp/out" 2>"$tmp/err" &
  local runner=$!
  for i in $(seq 1 50); do [[ -s "$tmp/fake-prog-pid" ]] && break; sleep 0.1; done
  case "$target" in
    group) kill -"$signal" -- "-$runner" ;;
    helper) pkill -"$signal" -f "vm-run.pl .*$vm/" ;;
    *) kill -"$signal" "$runner" ;;
  esac
  wait "$runner" 2>/dev/null
  status=$?
  sleep 0.5
}
leftovers() {  # what a run left: the program, its directory, helpers on the Mac
  local left=""
  kill -0 "$(cat "$tmp/fake-prog-pid" 2>/dev/null)" 2>/dev/null && left+=" program"
  [[ -z "$(ls "$tmp/remote")" ]] || left+=" directory"
  pgrep -f "vm-run.pl .*$vm/" >/dev/null && left+=" vm-run.pl"
  pgrep -f "$vm/run\." >/dev/null && left+=" ssh"
  ls -d "$vm"/run.* >/dev/null 2>&1 && left+=" staging"
  echo "${left# }"
}
for case in "INT group 130 interrupted" "TERM process 143 interrupted_by_SIGTERM" "HUP process 129 interrupted_by_SIGHUP"; do
  read -r signal target code error <<< "$case"
  interrupt "$signal" "$target" --json
  check "SIG$signal during a run: status $code" "$code" "$status"
  check "SIG$signal during a run: one JSON result" "valid 1" "$(valid_json "$tmp/out") $(grep -c . "$tmp/out")"
  check "SIG$signal during a run: error" "${error//_/ }" "$(json_field error)"
  check "SIG$signal during a run: the output so far" waiting "$(json_field stdout)"
  check "SIG$signal during a run: nothing left" "" "$(leftovers)"
done
# With --log, the capture's files on QNX (the lists the run's script made before the program) go
# too.
log_reset
interrupt INT group --json --log
# shellcheck disable=SC2016
check "SIGINT during a run --log: 130, the log says why it's missing" "130 the run ended before the system log was read" \
  "$status $(log_field '$l->{error}')"
check "SIGINT during a run --log: nothing left, the capture's files neither" "" "$(leftovers)"
# SIGTERM once the program has ended, during the capture: the reader, which runs in a process group
# of its own, is stopped too, and nothing is left.
log_reset
rm -f "$tmp/reader-pid"
perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash -c 'QNX_MAC_HOME="$1" FAKE_PROG=slog FAKE_READER=slow:30 exec "${@:2}"' _ "$home" \
  "$root/bin/qnx-mac" run --json --log "$tmp/prog" >"$tmp/out" 2>"$tmp/err" &
runner=$!
for _ in $(seq 1 100); do [[ -s "$tmp/reader-pid" ]] && break; sleep 0.1; done
kill -TERM "$runner"
wait "$runner" 2>/dev/null
status=$?
sleep 0.5
check "SIGTERM during run --log's capture: 143, the reader stopped, nothing left" "143 gone " \
  "$status $(kill -0 "$(cat "$tmp/reader-pid" 2>/dev/null)" 2>/dev/null && echo running || echo gone) $(leftovers)"
rm -rf "$tmp/shmem/slogger2" "$tmp/slog-lines"
INTERRUPT_STDOUT=closed interrupt TERM process --json
check "stdout closed, SIGTERM during a run: 143" 143 "$status"
check "stdout closed, SIGTERM during a run: nothing left" "" "$(leftovers)"
for mode in --json ""; do
  FAKE_PROG=cwd run_closed $mode "$tmp/prog"
  check "persistent ${mode:-plain}, stdout closed, the program succeeds: 141" 141 "$status"
  check "persistent ${mode:-plain}, stdout closed: no Perl complaint" "" "$(grep -i 'flush\|broken pipe' "$tmp/err")"
  check "persistent ${mode:-plain}, stdout closed: nothing left" "" "$(leftovers)"
done
# Without --json the program's output is written as it comes: the run stops at the first write
# that fails, rather than at the program's end (120 s here).
SECONDS=0
FAKE_PROG="sleep" run_closed --timeout 60 "$tmp/prog"
check "persistent plain, stdout closed, a long program: 141" 141 "$status"
check "persistent plain, stdout closed, a long program: stopped at once" yes "$([[ $SECONDS -lt 15 ]] && echo yes || echo "no, ${SECONDS}s")"
check "persistent plain, stdout closed, a long program: says why" 1 "$(grep -c 'standard output was closed' "$tmp/err")"
sleep 0.5
check "persistent plain, stdout closed, a long program: nothing left" "" "$(leftovers)"
interrupt TERM process
check "SIGTERM without --json: 143" 143 "$status"
check "SIGTERM without --json: says so" 1 "$(grep -c 'qnx-mac: interrupted by SIGTERM' "$tmp/err")"
check "SIGTERM without --json: nothing left" "" "$(leftovers)"
interrupt INT group --json --timeout 5
sleep 5
check "Ctrl-C: still one JSON result after the timeout would have passed" 1 "$(grep -c . "$tmp/out")"
# kill -9 of qnx-mac: the helper notices that its parent is gone, stops the program and leaves.
interrupt KILL process --json
sleep 1
check "kill -9 of qnx-mac: no result from a leftover helper" "" "$(cat "$tmp/out")"
check "kill -9 of qnx-mac: nothing left" "" "$(leftovers)"
# kill -9 of the whole group, qnx-mac and its helper at once, leaves the staging directory on the
# Mac: the next run removes it, but not one whose run is still going.
interrupt KILL group --json
check "kill -9 of the group: the staging directory is left" yes "$(ls -d "$vm"/run.* >/dev/null 2>&1 && echo yes || echo no)"
mkdir "$vm/run.$$.live"
FAKE_PROG=exit:0 run --json "$tmp/prog"
check "the next run removes a dead run's staging directory" "$vm/run.$$.live" "$(ls -d "$vm"/run.*)"
rmdir "$vm/run.$$.live"
# Nothing was left to stop the program on QNX: vm start removes such directories (see below).
kill "$(cat "$tmp/fake-prog-pid")" 2>/dev/null
rm -rf "$tmp"/remote/*
# kill -9 of the helper alone: qnx-mac reports its own failure, not a program killed by SIGKILL,
# and stops the program on QNX.
interrupt KILL helper --json
check "kill -9 of vm-run.pl: 126" 126 "$status"
check "kill -9 of vm-run.pl: one JSON result" "valid 1" "$(valid_json "$tmp/out") $(grep -c . "$tmp/out")"
check "kill -9 of vm-run.pl: says so" 1 "$(grep -c 'vm-run.pl stopped' "$tmp/out")"
check "kill -9 of vm-run.pl: nothing left" "" "$(leftovers)"

# Runs at once don't interfere: each gets its own deploy directory, and its own status.
pids=()
for i in 1 2 3 4 5 6 7 8; do
  (
    FAKE_PROG="exit:$((10 + i))" QNX_MAC_HOME="$home" "$root/bin/qnx-mac" run --json "$tmp/prog" >"$tmp/par.$i.out" 2>/dev/null
    echo "$?" >"$tmp/par.$i.status"
  ) &
  pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
mixed=""
for i in 1 2 3 4 5 6 7 8; do
  [[ "$(cat "$tmp/par.$i.status")" == "$((10 + i))" && "$(valid_json "$tmp/par.$i.out")" == valid ]] || mixed="$mixed $i"
done
check "concurrent runs: each gets its own status" "" "$mixed"
check "concurrent runs: no directory left" "" "$(ls "$tmp/remote")"

# qnx-mac trace, with a fake tracelogger and traceprinter: the options, the lock, a busy tracelogger,
# and the .kev file removed from QNX's /dev/shmem however the trace ends.
trace() {
  rm -f "$tmp/tracelogger-args" "$tmp/tracelogger-pid" "$tmp/tracelogger-ended" "$tmp/tracelogger-ending" "$tmp/tracelogger-saw-end" "$tmp/fake-prog-pid" "$tmp/decoded.kev"
  (cd "$tmp/traces" && QNX_MAC_HOME="$home" "$root/bin/qnx-mac" trace "$@" >"$tmp/out" 2>"$tmp/err")
  status=$?
}
trace_field() {  # Usage: trace_field <name>: a field of the result's trace object
  perl -MJSON::PP -e 'local $/; my $t = JSON::PP->new->utf8->decode(<STDIN>)->{trace};
    my $v = ref $t ? $t->{$ARGV[0]} : "no trace"; print defined $v ? (JSON::PP::is_bool($v) ? ($v ? "true" : "false") : ref $v ? "set" : $v) : "null"' \
    "$1" < "$tmp/out" 2>/dev/null
}
trace_left() {  # what a trace left: tracelogger, a .kev file in /dev/shmem, the program, its directory
  local left=""
  kill -0 "$(cat "$tmp/tracelogger-pid" 2>/dev/null)" 2>/dev/null && left+=" tracelogger"
  [[ -z "$(ls "$tmp/shmem")" ]] || left+=" kev"
  kill -0 "$(cat "$tmp/fake-prog-pid" 2>/dev/null)" 2>/dev/null && left+=" program"
  [[ -z "$(ls "$tmp/remote")" ]] || left+=" directory"
  echo "${left# }"
}
mkdir -p "$tmp/traces"
FAKE_PROG=exit:3 trace --json "$tmp/prog"
check "trace: the program's status" 3 "$status"
check "trace: one JSON result" "valid 1" "$(valid_json "$tmp/out") $(grep -c . "$tmp/out")"
check "trace: the trace's path, by default in the current directory" "$tmp/traces/prog-trace.json" "$(trace_field path)"
check "trace: the trace is written" valid "$(valid_json "$tmp/traces/prog-trace.json")"
# The fixture's events and the program's end, which tracelogger recorded as it was stopped after it.
check "trace: the summary" "$(($(grep -c '^E ' "$FAKE_TRACE_FIXTURE") + 1)) wide emulated false null" \
  "$(for f in events mode timing truncated error; do printf '%s ' "$(trace_field "$f")"; done | sed 's/ $//')"
check "trace: the .kev file came back for traceprinter" "KEV header, then events" "$(cat "$tmp/decoded.kev")"
check "trace: tracelogger's options by default" "-w -c -S 64M -f" "$(sed 's/ \/.*//' "$tmp/tracelogger-args")"
check "trace: the .kev file is in QNX's /dev/shmem" yes \
  "$([[ "$(cat "$tmp/tracelogger-args")" == *" -f $tmp/shmem/qnx-mac-"*.kev ]] && echo yes || echo no)"
check "trace: nothing left" "" "$(trace_left)"
check "trace: the run fields are run's" "persistent 3" "$(json_field vm) $(json_field exit_code)"
# A traced program that a stop signal stops: its status says the signal, and the trace is made, from
# tracelogger's own status (the run's script keeps tracelogger's process id apart from the stop's).
rm -f "$tmp/fake-jobs"
FAKE_PROG=stop:TSTP trace --json "$tmp/prog"
check "trace of a stopped program: its status and signal, the trace made" "152 SIGTSTP stop $tmp/traces/prog-trace.json false" \
  "$status $(json_field signal) $(json_field signal_source) $(trace_field path) $(trace_field truncated)"
rm -f "$tmp/fake-jobs"
FAKE_PROG=exit:0 trace --fast --no-kernel-calls --no-interrupts --max-mb 8 -o fast.json --kev raw.kev "$tmp/prog"
check "trace --fast --no-kernel-calls --no-interrupts --max-mb 8: tracelogger's options" "0 -c -S 8M -F1 -F2 -f" \
  "$status $(sed 's/ \/.*//' "$tmp/tracelogger-args")"
check "trace -o: the trace" valid "$(valid_json "$tmp/traces/fast.json")"
check "trace --kev: the raw trace is kept" "KEV header, then events" "$(cat "$tmp/traces/raw.kev")"
check "trace: the text output" "1 1 1" \
  "$(grep -c '^qnx-mac: trace of [0-9]* events (0.0s, 2 CPUs) in fast.json: open it in https://ui.perfetto.dev$' "$tmp/err") $(grep -c '^qnx-mac: QEMU emulates the CPU' "$tmp/err") $(grep -c "^qnx-mac: the raw trace is in $tmp/traces/raw.kev$" "$tmp/err")"
check "trace: the text output counts lines not understood" 1 "$(grep -c "^qnx-mac: 2 lines of traceprinter's output weren't understood" "$tmp/err")"
QNX_MAC_TRACE_LARGE_BYTES=10000 FAKE_PROG=exit:0 trace -o large.json "$tmp/prog"
check "trace: a large trace's warning" 1 "$(grep -c '^qnx-mac: warning: the trace is 0.0 GB of JSON: Perfetto may be slow to open it, or fail' "$tmp/err")"
FAKE_PROG=exit:0 trace --ring --max-mb 2 --json "$tmp/prog"
# As on QNX: the CPUs that getconf counts, or 1 (macOS's getconf has another name for it).
cpus="$(getconf _SC_NPROCESSORS_ONLN 2>/dev/null)"
[[ "$cpus" -gt 0 ]] 2>/dev/null || cpus=1
check "trace --ring: a ring of --max-mb in the kernel's buffers, per CPU" "-w -r -k $(((128 + cpus - 1) / cpus)) -f" "$(sed 's/ \/.*//' "$tmp/tracelogger-args")"
FAKE_PROG=nap trace --json --seconds 0.5 "$tmp/prog"
check "trace --seconds with a program: tracelogger -s" "0 -w -c -S 64M -s 0.5 -f" "$status $(sed 's/ \/.*//' "$tmp/tracelogger-args")"
check "trace --seconds with a program: cut, as tracelogger stopped first" "true seconds" "$(trace_field truncated) $(trace_field truncated_by)"
FAKE_PROG=nap trace --seconds 0.5 "$tmp/prog"
check "trace --seconds with a program: says the end is missing" 1 \
  "$(grep -c '^qnx-mac: the recording stopped after --seconds 0.5 before the program ended: the trace is its first part$' "$tmp/err")"
FAKE_PROG=nap trace --ring --seconds 0.5 "$tmp/prog"
check "trace --ring --seconds: the end is missing, not the start" "1 0" \
  "$(grep -c 'stopped after --seconds 0.5 before the program ended' "$tmp/err") $(grep -c "start isn't in the trace" "$tmp/err")"
# A tracelogger whose recording ended at --seconds, but whose process is still there, without
# threads, when the program ends (QNX hasn't finished removing it): the trace is still cut.
for mode in "" --ring; do
  FAKE_TRACELOGGER=lingers FAKE_PROG=nap trace --json ${mode:+"$mode"} --seconds 0.5 "$tmp/prog"
  check "trace ${mode:+$mode }--seconds, tracelogger ended but not yet gone: cut by --seconds" "0 true seconds yes" \
    "$status $(trace_field truncated) $(trace_field truncated_by) $([[ -e "$tmp/tracelogger-ended" ]] && echo yes || echo no)"
done
check "trace --seconds, tracelogger ended but not yet gone: nothing left" "" "$(trace_left)"
# A tracelogger that has ended its recording but is still ending when the program ends, with a thread
# that pidin lists (MUTEX?, as on QNX under load): the program's end isn't in the trace, so it is cut,
# with each reason as tracelogger's own stop gives it.
for mode in "" --ring; do
  FAKE_TRACELOGGER=ending FAKE_PROG=nap trace --json ${mode:+"$mode"} --seconds 0.5 "$tmp/prog"
  check "trace ${mode:+$mode }--seconds, tracelogger still ending with a thread: cut by --seconds" "0 true seconds yes" \
    "$status $(trace_field truncated) $(trace_field truncated_by) $([[ -e "$tmp/tracelogger-ending" ]] && echo yes || echo no)"
done
FAKE_TRACE_BYTES=1000000 FAKE_TRACELOGGER=ending-early FAKE_PROG=nap trace --json --max-mb 1 "$tmp/prog"
check "trace --max-mb, tracelogger still ending with a thread: cut by --max-mb" "0 true max_mb yes" \
  "$status $(trace_field truncated) $(trace_field truncated_by) $([[ -e "$tmp/tracelogger-ending" ]] && echo yes || echo no)"
FAKE_TRACELOGGER=ending-early FAKE_PROG=nap trace --json "$tmp/prog"
check "trace, tracelogger stopping short of --max-mb and still ending: memory" "0 true memory" \
  "$status $(trace_field truncated) $(trace_field truncated_by)"
check "trace, tracelogger still ending: nothing left" "" "$(trace_left)"
# A ring without --seconds stops only when told: the program's end is in it, and the start, which the
# fixture doesn't have, is what is missing.
FAKE_PROG=nap trace --json --ring "$tmp/prog"
check "trace --ring, stopped after the program: cut by the ring alone" "0 true ring" \
  "$status $(trace_field truncated) $(trace_field truncated_by)"
FAKE_TRACE_BYTES=1000000 FAKE_TRACELOGGER=early FAKE_PROG=nap trace --json --max-mb 1 "$tmp/prog"
check "trace: tracelogger stopping at --max-mb cuts the trace" "0 true max_mb" "$status $(trace_field truncated) $(trace_field truncated_by)"
FAKE_TRACE_BYTES=1000000 FAKE_TRACELOGGER=early FAKE_PROG=nap trace --max-mb 1 "$tmp/prog"
check "trace: says --max-mb cut it" 1 "$(grep -c '^qnx-mac: the recording reached --max-mb 1 before the program ended: the trace is its first part$' "$tmp/err")"
# tracelogger stopping well short of --max-mb, with no --seconds and no error: /dev/shmem filled up.
FAKE_TRACELOGGER=early FAKE_PROG=nap trace --json "$tmp/prog"
check "trace: tracelogger stopping short of --max-mb: memory" "0 true memory" "$status $(trace_field truncated) $(trace_field truncated_by)"
FAKE_TRACELOGGER=early FAKE_PROG=nap trace "$tmp/prog"
check "trace: says /dev/shmem filled up" 1 "$(grep -c "^qnx-mac: QNX's /dev/shmem (RAM) filled up before --max-mb and before the program ended: the trace is its first part$" "$tmp/err")"
FAKE_TRACELOGGER=dies FAKE_PROG=nap trace --json "$tmp/prog"
check "trace: tracelogger failing during the run cuts the trace, with its error" \
  "0 true tracelogger tracelogger stopped with status 255: tracelogger: write: No space left on device" \
  "$status $(trace_field truncated) $(trace_field truncated_by) $(trace_field tracelogger_error)"
trace --json --seconds 1
check "trace --seconds alone: the whole system" "0 null set" "$status $(trace_field process) $(trace_field processes)"
check "trace --seconds alone: qnx-trace.json" "$tmp/traces/qnx-trace.json" "$(trace_field path)"
check "trace --seconds alone: tracelogger -s" "-w -c -S 64M -s 1 -f" "$(sed 's/ \/.*//' "$tmp/tracelogger-args")"
check "trace --seconds alone: not cut" "false" "$(trace_field truncated)"
check "trace --seconds alone: nothing left" "" "$(trace_left)"
trace --seconds 1
check "trace --seconds alone: no exit status line" "0 0" "$status $(grep -c 'exit status' "$tmp/err")"

# Refusals, all before the program starts, with 126 and one JSON result.
refused() {  # Usage: refused <expected message part> <trace arguments...>
  local expected="$1"
  shift
  trace --json "$@"
  check "trace $*: refused" "126 valid" "$status $(valid_json "$tmp/out")"
  check "trace $*: says why" yes "$([[ "$(json_field error)" == *"$expected"* ]] && echo yes || echo "no: $(json_field error)")"
  check "trace $*: the program didn't start" no "$([[ -e "$tmp/fake-prog-pid" ]] && echo yes || echo no)"
}
refused "unknown trace option: --bogus" --bogus "$tmp/prog"
refused "usage: qnx-mac trace" --max-mb 4
refused "--max-mb needs a whole number of megabytes from 1 to 512" --max-mb 0 "$tmp/prog"
refused "--max-mb needs a whole number of megabytes from 1 to 512" --max-mb 513 "$tmp/prog"
refused "--seconds needs a number of seconds from 0.1 to 3600" --seconds 0 "$tmp/prog"
refused "--seconds needs a number of seconds from 0.1 to 3600" --seconds 1e3 "$tmp/prog"
refused "--timeout must be longer than --seconds" --seconds 10 --timeout 5
refused "--file and --env need a program" --seconds 1 --env A=1
refused "can't write the trace nowhere/t.json: nowhere/t.json's directory doesn't exist" -o nowhere/t.json "$tmp/prog"
refused "can't write the .kev file $tmp: $tmp is a directory" --kev "$tmp" "$tmp/prog"
refused "isn't a QNX aarch64le program" "$tmp/prog.c"
FAKE_DOCKER_DOWN=1 refused "the container runtime isn't running" "$tmp/prog"
FAKE_TRACELOGGER=busy refused "tracelogger is already running in the VM (only one trace can be recorded at a time)" "$tmp/prog"
check "trace with tracelogger busy: no run time, trace null" "null no trace" "$(json_field run_seconds) $(trace_field path)"
check "trace with tracelogger busy: nothing left" "" "$(trace_left)"
FAKE_TRACELOGGER=busy trace "$tmp/prog"
check "trace with tracelogger busy, plain: says so" "126 1" "$status $(grep -c '^qnx-mac: tracelogger is already running in the VM' "$tmp/err")"
FAKE_TRACELOGGER=nomem refused "tracelogger couldn't start: tracelogger: tracelog_start: Not enough memory" "$tmp/prog"
check "trace with tracelogger failing after its header: nothing left" "" "$(trace_left)"
refused "--ring takes --max-mb up to 384" --ring --max-mb 385 "$tmp/prog"
# tracelogger failing while the program runs: its own last line says why the trace is missing.
printf '%s\n' "$(sed -n '1,/KERNEL EVENTS/p' "$FAKE_TRACE_FIXTURE")" > "$tmp/header-only.txt"
FAKE_TRACE_FIXTURE="$tmp/header-only.txt" FAKE_TRACELOGGER=dies FAKE_PROG=nap trace --json "$tmp/prog"
check "trace, tracelogger failing during the run: 126, with tracelogger's error" \
  "126 the program exited with status 0, but tracelogger stopped with status 255: tracelogger: write: No space left on device" \
  "$status $(json_field error | sed 's/; the raw trace is in .*//')"
holdlock "$home/vm/trace.lock"
echo 4242 > "$home/vm/trace.lock.owner"
refused "another qnx-mac trace (process 4242) is recording in the VM" "$tmp/prog"
kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null
check "trace -h: the trace part of the usage" 1 "$(QNX_MAC_HOME="$home" "$root/bin/qnx-mac" trace -h | grep -c '^  qnx-mac trace \[options\] <program>')"
check "trace -h: only trace's" "" "$(QNX_MAC_HOME="$home" "$root/bin/qnx-mac" trace -h | grep '^  qnx-mac ' | grep -v '^  qnx-mac trace ')"
FAKE_PROG=args trace --json "$tmp/prog" --help
check "trace: --help after the program is its argument" "0 [--help]" "$status $(json_field stdout)"
rm -rf "$tmp/nohome"
(cd "$tmp/traces" && QNX_MAC_HOME="$tmp/nohome" "$root/bin/qnx-mac" trace --json "$tmp/prog" >"$tmp/out" 2>"$tmp/err")
check "trace without a persistent VM: 126" "126 1" "$? $(grep -c 'start the persistent VM first: qnx-mac vm start' "$tmp/out")"

# A program that doesn't finish: the timeout stops tracelogger first, then the program, and still gives
# the trace, which shows where it was stuck.
rm -f "$tmp/traces/prog-trace.json"
FAKE_PROG="sleep" trace --json --timeout 3 "$tmp/prog"
check "trace timeout: 124, with the trace" "124 valid" "$status $(valid_json "$tmp/traces/prog-trace.json")"
check "trace timeout: the trace's summary and the error" "$(grep -c '^E ' "$FAKE_TRACE_FIXTURE") the program didn't finish within 3s" \
  "$(trace_field events) $(json_field error)"
check "trace timeout: the whole .kev came back" "KEV header, then events" "$(cat "$tmp/decoded.kev")"
check "trace timeout: the summary is about the program" "$(cat "$tmp/fake-prog-pid")" \
  "$(perl -MJSON::PP -e 'local $/; my $p = decode_json(<STDIN>)->{trace}{process}; print ref $p ? $p->{pid} : "null"' < "$tmp/out")"
check "trace timeout: nothing left" "" "$(trace_left)"
check "trace timeout: no claim that the trace was cut" "false null" "$(trace_field truncated) $(trace_field truncated_by)"
# After a timeout the program's end is never in the trace, but a file that reached --max-mb, or with
# --seconds a trace about as long as it and well short of the time the program had, was still cut.
# The fixture lasts 0.002 s; the long one 3.5 s.
FAKE_PROG="sleep" trace --json --timeout 3 --seconds 0.5 "$tmp/prog"
check "trace timeout, tracelogger stopped first by --seconds: cut by seconds" "124 true seconds" \
  "$status $(trace_field truncated) $(trace_field truncated_by)"
FAKE_TRACE_BYTES=1000000 FAKE_TRACELOGGER=early FAKE_PROG="sleep" trace --json --timeout 3 --max-mb 1 "$tmp/prog"
check "trace timeout, tracelogger stopped first at --max-mb: cut by max_mb" "124 true max_mb" \
  "$status $(trace_field truncated) $(trace_field truncated_by)"
{ cat "$FAKE_TRACE_FIXTURE"; echo 'E 3577E0 0 THREAD|THRUNNING| pid:1 tid:1 priority:0 policy:1'; } > "$tmp/long-trace.txt"
FAKE_TRACE_FIXTURE="$tmp/long-trace.txt" FAKE_PROG="sleep" trace --json --timeout 4 --seconds 0.5 "$tmp/prog"
check "trace timeout, a trace as long as the program had: no claim" "124 false null 3.5" \
  "$status $(trace_field truncated) $(trace_field truncated_by) $(trace_field seconds)"
FAKE_PROG="sleep" trace --json --timeout 4 --seconds 2 "$tmp/prog"
check "trace timeout, a trace well short of --seconds: no claim" "124 false null" \
  "$status $(trace_field truncated) $(trace_field truncated_by)"
FAKE_TRACE_BYTES=1000000 FAKE_TRACELOGGER=early FAKE_PROG="sleep" trace --json --ring --timeout 3 --max-mb 1 --seconds 0.5 "$tmp/prog"
check "trace --ring timeout, the program's start missing: cut by the ring, never max_mb" "124 true ring" \
  "$status $(trace_field truncated) $(trace_field truncated_by)"
check "trace timeout with --seconds and --max-mb: nothing left" "" "$(trace_left)"

# Decoding fails: 126, the raw trace kept next to the output, the error naming it.
FAKE_TRACEPRINTER=fail FAKE_PROG=exit:0 trace --json -o broken.json "$tmp/prog"
check "trace, decoding fails: 126" 126 "$status"
check "trace, decoding fails: the .kev is kept next to the output" "KEV header, then events" "$(cat "$tmp/traces/broken.kev" 2>&1)"
check "trace, decoding fails: the error names it" yes \
  "$([[ "$(json_field error)" == "the program exited with status 0, but traceprinter couldn't decode the trace: traceprinter: can't parse the file; the raw trace is in $tmp/traces/broken.kev" ]] && echo yes || echo "no: $(json_field error)")"
check "trace, decoding fails: trace.kev_path" "$tmp/traces/broken.kev" "$(trace_field kev_path)"
check "trace, decoding fails: no trace written" no "$([[ -e "$tmp/traces/broken.json" ]] && echo yes || echo no)"
check "trace, decoding fails: nothing left" "" "$(trace_left)"

# Ctrl-C and SIGTERM: the program and tracelogger stopped, the .kev removed, one result, no trace.
for signal in INT TERM; do
  rm -f "$tmp/traces/prog-trace.json" "$tmp/fake-prog-pid" "$tmp/tracelogger-pid"
  # shellcheck disable=SC2016  # expanded by the inner bash
  perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash -c 'cd "$1" && QNX_MAC_HOME="$2" FAKE_PROG=sleep exec "${@:3}"' _ "$tmp/traces" "$home" \
    "$root/bin/qnx-mac" trace --json "$tmp/prog" >"$tmp/out" 2>"$tmp/err" &
  runner=$!
  for _ in $(seq 1 50); do [[ -s "$tmp/fake-prog-pid" ]] && break; sleep 0.1; done
  if [[ "$signal" == INT ]]; then kill -INT -- "-$runner"; else kill -TERM "$runner"; fi
  wait "$runner" 2>/dev/null
  status=$?
  sleep 0.5
  code=130; [[ "$signal" == INT ]] || code=143
  check "SIG$signal during a trace: $code, one result" "$code valid 1" "$status $(valid_json "$tmp/out") $(grep -c . "$tmp/out")"
  check "SIG$signal during a trace: no trace" "null no" "$(json_field trace) $([[ -e "$tmp/traces/prog-trace.json" ]] && echo yes || echo no)"
  check "SIG$signal during a trace: nothing left" "" "$(trace_left)"
done
# A tracelogger that doesn't answer SIGINT (stopped, say): Ctrl-C still stops the program, at once, and
# so does a timeout, which waits for tracelogger only after the program is gone.
rm -f "$tmp/traces/prog-trace.json" "$tmp/fake-prog-pid" "$tmp/tracelogger-pid"
# shellcheck disable=SC2016  # expanded by the inner bash
perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash -c 'cd "$1" && QNX_MAC_HOME="$2" FAKE_PROG=sleep FAKE_TRACELOGGER=stuck exec "${@:3}"' _ "$tmp/traces" "$home" \
  "$root/bin/qnx-mac" trace --json "$tmp/prog" >"$tmp/out" 2>"$tmp/err" &
runner=$!
for _ in $(seq 1 50); do [[ -s "$tmp/fake-prog-pid" ]] && break; sleep 0.1; done
interrupted_at=$SECONDS
kill -INT -- "-$runner"
wait "$runner" 2>/dev/null
status=$?
check "Ctrl-C with tracelogger not answering: 130 within 5 seconds" "130 yes" "$status $([[ $((SECONDS - interrupted_at)) -le 5 ]] && echo yes || echo "no: $((SECONDS - interrupted_at))s")"
check "Ctrl-C with tracelogger not answering: nothing left, the program first" "" "$(trace_left)"
rm -f "$tmp/fake-prog-pid"
FAKE_TRACELOGGER=stuck FAKE_PROG="sleep" trace --json --timeout 3 "$tmp/prog"
check "a timeout with tracelogger not answering: 124" 124 "$status"
check "a timeout with tracelogger not answering: nothing left" "" "$(trace_left)"
# tracelogger not answering once the program has ended: its stop has the helper's backstop
# (QNX_MAC_TEST_AFTER_SECONDS for its 30 s), not the rest of --timeout; then it is sent SIGINT once
# more, killed after 10 s, and the trace is made from what it wrote. The status is the program's.
started=$SECONDS
QNX_MAC_TEST_AFTER_SECONDS=1 FAKE_TRACELOGGER=stuck FAKE_PROG=exit:3 trace --json --timeout 300 "$tmp/prog"
check "tracelogger not answering after the program: the program's status, a trace, within the backstop" "3 valid yes" \
  "$status $(valid_json "$tmp/traces/prog-trace.json") $([[ $((SECONDS - started)) -lt 25 ]] && echo yes || echo "no: $((SECONDS - started))s")"
check "tracelogger not answering after the program: nothing left" "" "$(trace_left)"

# Ctrl-C while traceprinter decodes: its container is killed too, not only the docker client.
rm -rf "$tmp/containers"
# shellcheck disable=SC2016  # expanded by the inner bash
perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash -c 'cd "$1" && QNX_MAC_HOME="$2" FAKE_PROG=exit:0 FAKE_TRACEPRINTER=slow exec "${@:3}"' _ "$tmp/traces" "$home" \
  "$root/bin/qnx-mac" trace --json "$tmp/prog" >"$tmp/out" 2>"$tmp/err" &
runner=$!
for _ in $(seq 1 100); do [[ -n "$(ls "$tmp/containers" 2>/dev/null)" ]] && break; sleep 0.1; done
container="$(ls "$tmp/containers" 2>/dev/null)"
container_pid="$(cat "$tmp/containers/$container" 2>/dev/null)"
kill -INT -- "-$runner"
wait "$runner" 2>/dev/null
status=$?
check "Ctrl-C while decoding: 130, the container named after the run" "130 yes" \
  "$status $([[ "$container" == qnx-mac-*-traceprinter ]] && echo yes || echo "no: $container")"
check "Ctrl-C while decoding: the container is gone" "gone" "$(kill -0 "$container_pid" 2>/dev/null && echo running || echo gone)"
kill -KILL "$container_pid" 2>/dev/null

# kill -9 of vm-run.pl during a trace: qnx-mac stops what it left on QNX, tracelogger and the .kev
# file too, and reports its own failure.
rm -f "$tmp/fake-prog-pid" "$tmp/tracelogger-pid"
(cd "$tmp/traces" && QNX_MAC_HOME="$home" FAKE_PROG=sleep exec "$root/bin/qnx-mac" trace --json "$tmp/prog" >"$tmp/out" 2>"$tmp/err") &
runner=$!
for _ in $(seq 1 50); do [[ -s "$tmp/fake-prog-pid" ]] && break; sleep 0.1; done
pkill -KILL -f "vm-run.pl trace .*$vm/"
wait "$runner" 2>/dev/null
status=$?
sleep 0.5
check "kill -9 of vm-run.pl during a trace: 126, one result" "126 valid 1" "$status $(valid_json "$tmp/out") $(grep -c . "$tmp/out")"
check "kill -9 of vm-run.pl during a trace: nothing left" "" "$(trace_left)"
rm -rf "$tmp/traces"

# The VM going away during a run gives 125, as QEMU stopping does in a one-shot run: vm stop, or
# QEMU killed. ssh's notice that the connection closed isn't taken for the program's stderr.
for how in stop kill; do
  rm -f "$tmp/fake-prog-pid"
  sed -n 's/^pid=//p' "$vm/state" > "$tmp/qemu-pid"  # the VM's, for the fake ssh
  QNX_MAC_HOME="$home" FAKE_PROG=sleep "$root/bin/qnx-mac" run --json "$tmp/prog" >"$tmp/out" 2>"$tmp/err" &
  runner=$!
  for _ in $(seq 1 50); do [[ -s "$tmp/fake-prog-pid" ]] && break; sleep 0.1; done
  if [[ "$how" == stop ]]; then vm_cmd stop; else kill -9 "$(cat "$tmp/qemu-pid")"; fi
  wait "$runner"
  status=$?
  check "VM $how during a run: 125" 125 "$status"
  check "VM $how during a run: one JSON result" "valid 1" "$(valid_json "$tmp/out") $(grep -c . "$tmp/out")"
  check "VM $how during a run: no ssh notice in stderr" "" "$(json_field stderr)"
  check "VM $how during a run: the output so far" waiting "$(json_field stdout)"
  [[ "$how" == kill ]] || check "vm stop during a run: says so" 1 "$(grep -c 'qnx-mac vm stop' "$tmp/out")"
  vm_cmd stop
  FAKE_QEMU=hang vm_cmd start
done

# The VM going away once the program's status has come, during run --log's capture (a reader that
# takes 10 seconds): a program that ended while vm stop was under way was ended by it, 125; one that
# ended by itself keeps its status, and the log says why it's missing.
for how in stopping ended; do
  log_reset
  rm -f "$tmp/fake-prog-pid" "$tmp/reader-pid"
  sed -n 's/^pid=//p' "$vm/state" > "$tmp/qemu-pid"
  prog=slog
  [[ "$how" == ended ]] || prog=vmstopping
  QNX_MAC_HOME="$home" FAKE_STATE="$vm/state" FAKE_PROG=$prog FAKE_READER=slow:10 "$root/bin/qnx-mac" run --json --log "$tmp/prog" \
    >"$tmp/out" 2>"$tmp/err" &
  runner=$!
  for _ in $(seq 1 100); do [[ -s "$tmp/reader-pid" ]] && break; sleep 0.1; done
  kill -9 "$(cat "$tmp/qemu-pid")"
  wait "$runner"
  status=$?
  if [[ "$how" == stopping ]]; then
    check "the VM going away during the capture, the program ended by vm stop: 125" "125 the persistent VM was stopped (qnx-mac vm stop) before the program finished" \
      "$status $(json_field error)"
  else
    # shellcheck disable=SC2016  # a Perl expression
    check "the VM going away during the capture, the program ended by itself: its status, why the log is missing" \
      "0 the connection to the VM was lost before the system log's capture finished" "$status $(log_field '$l->{error}')"
  fi
  vm_cmd stop
  FAKE_QEMU=hang vm_cmd start
done
# The connection lost during the capture, with the VM still there (the fake ssh killed with its
# remote session, whose processes hold the connection's pipes, as sshd ends a session whose
# connection dropped): the program's status stands, and librcheck's events, complete since the
# program ended, are still read.
log_reset
rm -f "$tmp/fake-prog-pid" "$tmp/reader-pid"
QNX_MAC_HOME="$home" FAKE_PROG=rcheck:errors FAKE_READER=slow:10 "$root/bin/qnx-mac" run --json --memcheck --log "$tmp/prog" \
  >"$tmp/out" 2>"$tmp/err" &
runner=$!
for _ in $(seq 1 100); do [[ -s "$tmp/reader-pid" ]] && break; sleep 0.1; done
# The run's own connection: the fake ssh (perl -MPOSIX) that the reader descends from.
lost_ssh="" p="$(cat "$tmp/reader-pid" 2>/dev/null)"
while [[ "$p" =~ ^[0-9]+$ && "$p" -gt 1 ]]; do
  p="$(ps -o ppid= -p "$p" | tr -d ' ')"
  [[ "$(ps -o command= -p "$p" 2>/dev/null)" == *-MPOSIX* ]] && { lost_ssh="$p"; break; }
done
check "the connection lost during the capture: the run's connection found" yes "$([[ -n "$lost_ssh" ]] && echo yes || echo no)"
if [[ -n "$lost_ssh" ]]; then
  lost=("$lost_ssh")
  for ((i = 0; i < ${#lost[@]}; i++)); do
    while read -r child parent; do [[ "$parent" == "${lost[i]}" ]] && lost+=("$child"); done < <(ps -axo pid=,ppid=)
  done
  kill -9 "${lost[@]}" 2>/dev/null
fi
wait "$runner"
status=$?
# shellcheck disable=SC2016  # Perl expressions
check "the connection lost during the capture: the program's status, librcheck's findings, why the log is missing" \
  "0 1 1 null the connection to the VM was lost before the system log's capture finished" \
  "$status $(mc '"$m->{error_count} $m->{leak_count} " . ($m->{error} // "null")') $(log_field '$l->{error}')"
check "the connection lost during the capture: nothing left on QNX, the events included" "" "$(memcheck_left)"
rm -rf "$tmp/shmem/slogger2" "$tmp/slog-lines"

# vm shell: runs one command, keeps its arguments and status; a dead VM is reported.
rm -f "$tmp/ssh-log"
FAKE_QEMU=hang qemu vm shell -- /bin/sh -c 'exit 5' >"$tmp/out" 2>"$tmp/err"
check "vm shell --: the command's status" 5 "$?"
# shellcheck disable=SC2016  # expanded by the remote shell
qemu vm shell -- /bin/sh -c 'printf %s "$1"' sh "two words" >"$tmp/out" 2>"$tmp/err"
check "vm shell --: exact arguments" "two words" "$(cat "$tmp/out")"

# Every connection leaves the user's own ssh configuration, keys and known_hosts out of it.
check "ssh ignores the user's config" no "$(grep -qv -- '-F /dev/null' "$tmp/ssh-raw" && echo yes || echo no)"
check "ssh uses only the VM's key" no "$(grep -qv -- 'IdentitiesOnly=yes' "$tmp/ssh-raw" && echo yes || echo no)"
check "ssh uses the VM's known hosts" no "$(grep -qv -- "UserKnownHostsFile=\"$vm/known_hosts\"" "$tmp/ssh-raw" && echo yes || echo no)"

# The internal helper a later qnx-mac debug needs, called by sourcing qnx-mac (helper).
: > "$tmp/ssh-raw"
check "vm_start_program: starts in the background" 1 "$(helper vm_start_program "/proc/boot/foo a" | grep -c .)"
check "vm_start_program: sends the command" 1 "$(grep -c '/proc/boot/foo a </dev/null >/dev/null 2>&1 & echo' "$tmp/ssh-raw")"

# debug's pdebug, started with the fakes above (which run QNX's commands here): a stand-in that
# listens, as the fake netstat shows, until it is killed. A failed attempt's pdebug is killed (it
# gives root on QNX), also when its start's connection failed silently and QNX's sshd started it
# only later.
cat > "$tmp/bin/pdebug" <<'PDEBUG'
#!/bin/bash
echo "$$" >> "$FAKE_DIR/pdebug-pids"
printf 'tcp        0      0  *.%s      *.*     LISTEN\n' "$2" >> "$FAKE_DIR/pdebug-listen"
exec perl -e 'sleep 60' "$FAKE_DIR/pdebug"
PDEBUG
# netstat -an as QNX's lists the fake pdebugs' ports; anything else is the Mac's.
cat > "$tmp/bin/netstat" <<'NETSTAT'
#!/bin/sh
[ "$*" = -an ] || exec /usr/sbin/netstat "$@"
cat "$FAKE_DIR/pdebug-listen" 2>/dev/null
NETSTAT
chmod +x "$tmp/bin/pdebug" "$tmp/bin/netstat"
pdebug_start() {  # Prints the pid of the pdebug debug_start_pdebug started, as it says.
  # shellcheck disable=SC2016  # expanded by the helper's bash
  helper eval 'DEBUG_REMOTE_DIR=""; DEBUG_ENV=(); debug_start_pdebug && echo "$DEBUG_PDEBUG_PID"' 2>/dev/null
}
pdebugs_alive() { local p n=0; while read -r p; do kill -0 "$p" 2>/dev/null && n=$((n + 1)); done < "$tmp/pdebug-pids"; echo "$n"; }
pdebugs_kill() {
  local p
  [[ ! -f "$tmp/pdebug-pids" ]] || while read -r p; do kill "$p" 2>/dev/null; done < "$tmp/pdebug-pids"
  rm -f "$tmp/pdebug-pids" "$tmp/pdebug-listen"
}
claims_reset; pdebugs_kill
# shellcheck disable=SC2016  # the remote command's own text
pid="$(FAKE_SSH_RESET_ON='netstat -an' pdebug_start)"
# Two starts (the first pdebug may be killed before it has written its pid), one left running.
check "debug's pdebug, its check reset: the first one killed, the second the session's" "1 2 1 yes" \
  "$(grep -c 'netstat -an' "$tmp/reset-on") $(grep -c 'pdebug -f' "$tmp/ssh-log") $(pdebugs_alive) $(kill -0 "$pid" 2>/dev/null && echo yes || echo "no: $pid")"
pdebugs_kill; claims_reset
pid="$(FAKE_SSH_LATE='pdebug -f' FAKE_SSH_LATE_SECONDS=1.5 pdebug_start)"
while read -r late; do while kill -0 "$late" 2>/dev/null; do sleep 0.2; done; done < "$tmp/late-pids"
sleep 0.5
check "debug's pdebug, started late after its connection failed silently: only the session's runs" "1 yes" \
  "$(pdebugs_alive) $(kill -0 "$pid" 2>/dev/null && echo yes || echo "no: $pid")"
check "debug's pdebug, started late: the marks left are only claims, which vm stop doesn't count" "" \
  "$(cd "$tmp/remote" && for m in qnx-mac-*.pdebug; do [[ ! -e "$m" || -d "$m" && ! -s "$m/pid" ]] || echo "$m"; done)"
pdebugs_kill; claims_reset
rm -rf "${tmp:?}/remote"/qnx-mac-*.pdebug
# The late start made its mark, then took longer to start pdebug than the kill of its attempt waits
# for a pid (a stand-in mkdir on QNX stops it for 3 seconds once it has made the mark; the kill's own
# mkdir of the mark waits half a second, so that the mark is there first): its pdebug never runs.
cat > "$tmp/bin/mkdir" <<'MKDIR'
#!/bin/bash
last="${!#}"
[[ "$last" == *.pdebug ]] || exec /bin/mkdir "$@"
if [[ -f "$FAKE_DIR/mkdir-calls" ]] && grep -qxF -- "$last" "$FAKE_DIR/mkdir-calls"; then
  sleep 0.5
  exec /bin/mkdir "$@"
fi
printf '%s\n' "$last" >> "$FAKE_DIR/mkdir-calls"
/bin/mkdir "$@" || exit
sleep 3
MKDIR
chmod +x "$tmp/bin/mkdir"
rm -f "$tmp/mkdir-calls"
pid="$(FAKE_SSH_LATE='pdebug -f' FAKE_SSH_LATE_SECONDS=0 pdebug_start)"
while read -r late; do while kill -0 "$late" 2>/dev/null; do sleep 0.2; done; done < "$tmp/late-pids"
sleep 1
check "debug's pdebug, started late and slow to start pdebug after its mark: only the session's runs" "1 yes" \
  "$(pdebugs_alive) $(kill -0 "$pid" 2>/dev/null && echo yes || echo "no: $pid")"
check "debug's pdebug, started late and slow: the marks left are only claims" "" \
  "$(cd "$tmp/remote" && for m in qnx-mac-*.pdebug; do [[ ! -e "$m" || -d "$m" && ! -s "$m/pid" ]] || echo "$m"; done)"
pdebugs_kill; claims_reset
rm -rf "${tmp:?}/remote"/qnx-mac-*.pdebug "$tmp/bin/mkdir" "$tmp/mkdir-calls" "$tmp/bin/pdebug" "$tmp/bin/netstat"

# A running VM keeps its lock across commands, so a one-shot run can't get in.
check "the lock is held for the VM's life" left "$(lock)"

# vm stop says how many runs and debug sessions it ends (their directories on QNX), and vm start
# removes what runs and sessions that ended with an earlier VM left in /tmp, which is on the
# persistent disk.
mkdir -p "$tmp/remote/qnx-mac-1111" "$tmp/remote/qnx-mac-2222" "$tmp/remote/other" "$tmp/remote/qnx-mac-3333.coverage" \
  "$tmp/remote/qnx-mac-1111.claim.run.1" "$tmp/remote/qnx-mac-4444.claim.core.2" "$tmp/remote/qnx-mac-5555.pdebug"
vm_cmd stop
check "vm stop: says it ends runs in progress, not what is left beside one, claims and pdebug's marks included" 1 \
  "$(grep -c 'ending 2 runs or debug sessions' "$tmp/err")"
# Its cleanup is tried again when its connection is reset silently.
rm -f "$tmp/reset-on"
FAKE_SSH_RESET_ON='rm -rf /tmp/qnx-mac-*' FAKE_QEMU=hang vm_cmd start
check "vm start: removes directories left in /tmp, after a silent reset" "other yes" \
  "$(ls "$tmp/remote") $([[ -e "$tmp/reset-on" ]] && echo yes || echo no)"
rm -rf "$tmp/remote/other"
mkdir -p "$tmp/remote/qnx-mac-3333"
vm_cmd stop --json
check "vm stop --json: active_sessions" 1 "$(json_field active_sessions)"
rm -rf "$tmp/remote/qnx-mac-3333"
FAKE_QEMU=hang vm_cmd start
pid="$(cat "$tmp/qemu-pid")"

# vm stop: the QEMU is gone, even when the guest ignores the shutdown request.
vm_cmd stop --json
check "vm stop: valid JSON" valid "$(valid_json "$tmp/out")"
check "vm stop: was running" true "$(json_field was_running)"
check "vm stop: QEMU gone" stopped "$(qemu_left2 "$pid")"
check "vm stop: lock free" removed "$(lock)"
check "vm stop: state gone" no "$([[ -e "$vm/state" ]] && echo yes || echo no)"
FAKE_QEMU=hang vm_cmd start
pid="$(cat "$tmp/qemu-pid")"
FAKE_SHUTDOWN_HANGS=1 vm_cmd stop
check "vm stop kills QEMU when the guest doesn't stop" stopped "$(qemu_left2 "$pid")"
# A shutdown request whose connection is reset silently may never have reached QNX: it is sent again,
# and the guest's shutdown stops QEMU, without the 20 seconds of waiting before a kill.
FAKE_QEMU=hang vm_cmd start
pid="$(cat "$tmp/qemu-pid")"
rm -f "$tmp/reset-on" "$tmp/ssh-log"
started=$SECONDS
FAKE_SSH_RESET_ON='shutdown -S reboot' vm_cmd stop
check "vm stop, the shutdown request reset silently: sent again, QEMU stopped by it" "2 stopped yes" \
  "$(grep -c 'shutdown -S reboot' "$tmp/ssh-log") $(qemu_left2 "$pid") $([[ $((SECONDS - started)) -lt 15 ]] && echo yes || echo "no: $((SECONDS - started))s")"
vm_cmd stop --json
check "vm stop with nothing running" false "$(json_field was_running)"

# The image: reused when nothing changed, rebuilt when the target files or settings do.
: > "$tmp/docker-args"
FAKE_QEMU=hang vm_cmd start --json
check "unchanged target files: no rebuild" false "$(json_field image_built)"
vm_cmd stop
echo more > "$tmp/sysroot/new.so"
: > "$tmp/docker-args"
FAKE_QEMU=hang vm_cmd start --json
check "changed target files: rebuilt" true "$(json_field image_built)"
rm -f "$tmp/sysroot/new.so"
pid="$(cat "$tmp/qemu-pid")"
vm_cmd stop
: > "$tmp/docker-args"
FAKE_QEMU=hang QNX_MAC_VOLUME=other-volume vm_cmd start --json
check "a changed setting: rebuilt" true "$(json_field image_built)"
vm_cmd stop
# A rebuild copies the snippets into the image even when mkqnximage's copies from the last build
# look newer than them.
echo more > "$tmp/sysroot/new.so"
FAKE_SNIPPETS_KEPT=1 FAKE_QEMU=hang vm_cmd start --json
check "a rebuild whose last snippets look newer: rebuilt" true "$(json_field image_built)"
check "a rebuild whose last snippets look newer: the image has this build's" "" \
  "$(find "$vm/image/output/option_files" -name '*.custom' -newermt 2098-01-01)"
check "a rebuild: the image directory's snippets are this build's" "" \
  "$(diff -r "$vm/image-files/snippets" "$vm/image/local/snippets" 2>&1)"
vm_cmd stop
# It waits until it sees the files written for it as written, as a one-shot run's build does.
echo again > "$tmp/sysroot/new.so"
FAKE_VIEW_LAG=1 FAKE_QEMU=hang vm_cmd start --json
check "a rebuild that sees an earlier post_start for a second: rebuilt" true "$(json_field image_built)"
check "a rebuild that sees an earlier post_start for a second: it waited" 1 \
  "$(grep -c '^qnx-mac: the container saw the files qnx-mac wrote for the image as written at check [0-9]* (at first, not: persistent/image-files/snippets/post_start.custom)$' "$vm/image-build.log")"
check "a rebuild that sees an earlier post_start for a second: the image has this build's" "" \
  "$(diff "$vm/image-files/snippets/post_start.custom" "$vm/image/output/option_files/post_start.custom" 2>&1)"
vm_cmd stop
echo once-more > "$tmp/sysroot/new.so"
rm -f "$tmp/qemu-pid"
FAKE_VIEW_LAG=always FAKE_SYNC_SECONDS=1 FAKE_QEMU=hang vm_cmd start --json
check "a rebuild that never sees this build's post_start: refused" "1 false 1" \
  "$status $(json_field ok) $(grep -c '^persistent/image-files/snippets/post_start.custom: FAILED$' "$vm/image-build.log")"
check "a rebuild that never sees this build's post_start: QNX not started" "not started" "$(qemu_left)"
check "a rebuild that never sees this build's post_start: the error names the file" 1 \
  "$(json_field error | grep -c "^building the persistent VM's image failed: after 1s, the container still sees these files of the image as they were before qnx-mac wrote them: persistent/image-files/snippets/post_start.custom; the log is $vm/image-build.log$")"
# The error names the first five files the build still saw as they were, and counts the rest.
{ echo "qnx-mac: after 30s, the container still sees these files of the image as they were before qnx-mac wrote them:"
  for i in 1 2 3 4 5 6 7; do echo "payload/f$i: FAILED"; done
  echo "sha256sum: payload/f8: No such file or directory"
  echo "payload/f8: FAILED open or read"
  echo "sha256sum: WARNING: 8 computed checksums did NOT match"; } > "$tmp/build.log"
check "a failed wait's error: five files and a count" \
  "after 30s, the container still sees these files of the image as they were before qnx-mac wrote them: payload/f1, payload/f2, payload/f3, payload/f4, payload/f5 and 3 more" \
  "$(helper image_build_error "$tmp/build.log")"
check "another build failure's error: nothing added" "" "$(echo "mkqnximage: error" > "$tmp/build.log"; helper image_build_error "$tmp/build.log")"
rm -f "$tmp/sysroot/new.so"
vm_cmd stop
# A rebuilt tools image is noticed by its ID; with docker down, the image it was built with counts.
FAKE_QEMU=hang vm_cmd start --json
vm_cmd stop
FAKE_IMAGE_ID=sha256:fake2 FAKE_QEMU=hang vm_cmd start --json
check "a rebuilt tools image: rebuilt" true "$(json_field image_built)"
vm_cmd stop
FAKE_IMAGE_ID=sha256:fake2 FAKE_QEMU=hang vm_cmd status --json
check "a rebuilt tools image: not stale afterwards" false "$(json_field image_stale)"
FAKE_IMAGE_ID=sha256:fake3 FAKE_QEMU=hang vm_cmd status --json
check "another tools image: stale" true "$(json_field image_stale)"
FAKE_DOCKER_DOWN=1 FAKE_QEMU=hang vm_cmd start --json
check "docker down: the built image is used" true "$(json_field ok)"
check "docker down: no rebuild" false "$(json_field image_built)"
vm_cmd stop
# The snippets, sshd's options among them, are part of the fingerprint.
two_fingerprints() {
  vm_fingerprint sha256:x
  eval "$(declare -f vm_snippet | sed 's/PasswordAuthentication=no/PasswordAuthentication=yes/')"
  vm_fingerprint sha256:x
}
fingerprints="$(helper two_fingerprints | sort -u | grep -c .)"
check "a changed sshd option changes the fingerprint" 2 "$fingerprints"
# So is the dumper script, with its options.
two_dumper_fingerprints() {
  vm_fingerprint sha256:x
  VM_CORE_MAX_MEMORY=64M vm_fingerprint sha256:x
}
check "a changed dumper option changes the fingerprint" 2 "$(helper two_dumper_fingerprints | sort -u | grep -c .)"

# A build error, or no sshd-auth in the SDP, is reported clearly and leaves no VM.
rm -rf "$vm/image"
FAKE_QEMU=hang FAKE_SSHD_AUTH=1 vm_cmd start --json
check "no sshd-auth: fails" 1 "$status"
check "no sshd-auth: says so" 1 "$(grep -c 'sshd-auth' "$tmp/out")"
check "no sshd-auth: valid JSON" valid "$(valid_json "$tmp/out")"
check "no sshd-auth: no QEMU started" "not started" "$(rm -f "$tmp/qemu-pid"; qemu_left)"
FAKE_QEMU=hang FAKE_DOCKER_STATUS=1 vm_cmd start
check "a failed image build: exit 1" 1 "$status"
check "a failed image build: message" 1 "$(grep -c 'building the persistent VM' "$tmp/err")"

# A killed QEMU, a dead owner or a reboot don't leave the VM stuck running.
FAKE_QEMU=hang vm_cmd start
pid="$(cat "$tmp/qemu-pid")"
kill -9 "$pid"
sleep 0.2
vm_cmd status --json
check "after kill -9: stopped" stopped "$(vm_field state)"
check "after kill -9: exit 1" 1 "$status"
check "after kill -9: lock free" removed "$(lock)"
FAKE_QEMU=exit:0 FAKE_PROG=exit:0 run --json "$tmp/prog"
check "after kill -9: run boots a one-shot VM" one-shot "$(json_field vm)"
FAKE_QEMU=hang vm_cmd start --json
check "after kill -9: vm start recovers" running "$(vm_field state)"
pid="$(cat "$tmp/qemu-pid")"
vm_cmd stop
# The VM's start time is compared whatever the locale: a VM started in one is running in another,
# as when a build tool runs qnx-mac with a clean environment. A state recorded in the locale's own
# format, as earlier versions did, is still recognised in that locale.
LC_ALL=en_GB.UTF-8 FAKE_QEMU=hang vm_cmd start --json
pid="$(cat "$tmp/qemu-pid")"
LC_ALL=C vm_cmd status --json
check "started in en_GB, status in C: running" running "$(vm_field state)"
LC_ALL=de_DE.UTF-8 vm_cmd status --json
check "started in en_GB, status in de_DE: running" running "$(vm_field state)"
sed -i '' "s/^started=.*/started=$(LC_ALL=en_GB.UTF-8 ps -p "$pid" -o lstart=)/" "$vm/state"
LC_ALL=en_GB.UTF-8 vm_cmd status --json
check "a start time recorded in the locale's format: running" running "$(vm_field state)"
# Stopped in that locale too: only there is a time in its format recognised (in C, or under env -i,
# the stop would leave the QEMU, and its lock, to the checks below).
LC_ALL=en_GB.UTF-8 vm_cmd stop
check "a start time recorded in the locale's format: stopped in that locale" stopped "$(qemu_left2 "$pid")"
# A reboot: the state survives, its process is gone (a Mac that restarted, with reused pids).
{ echo state=running; echo "pid=$$"; echo "started=Mon  1 Jan 00:00:00 2024"; echo "ssh_port=1"; } > "$vm/state"
vm_cmd status --json
check "after a reboot: stopped" stopped "$(vm_field state)"
FAKE_QEMU=hang vm_cmd start --json
check "after a reboot: vm start works" running "$(vm_field state)"
pid="$(cat "$tmp/qemu-pid")"
vm_cmd stop
# The starter died during boot (kill -9): QEMU is alive, nobody will finish starting it. status,
# start and run all take it for stale, whether SSH answers or not, and stop the leftover QEMU. So
# does an owner whose process id now belongs to another process.
stale_start() {  # Usage: stale_start dead|reused
  FAKE_QEMU=hang qemu vm start >/dev/null 2>&1
  pid="$(cat "$tmp/qemu-pid")"
  local owner owner_started
  if [[ $1 == dead ]]; then
    (exit 0) &
    owner=$!
    wait "$owner"
    owner_started=""
  else
    owner=$$ owner_started="Mon Jan  1 00:00:00 2024"
  fi
  sed -i '' -e 's/^state=running/state=starting/' "$vm/state"
  printf 'owner=%s\nowner_started=%s\n' "$owner" "$owner_started" >> "$vm/state"
}
stale_start dead
vm_cmd status --json
check "a dead starter: status says stopped" stopped "$(vm_field state)"
check "a dead starter: status exits 1" 1 "$status"
check "a dead starter: status stops the leftover VM" stopped "$(qemu_left2 "$pid")"
stale_start dead
FAKE_SSH=down vm_cmd status --json
check "a dead starter, SSH down: status says stopped" stopped "$(vm_field state)"
stale_start dead
FAKE_QEMU=hang vm_cmd start --json
check "a dead starter: vm start starts a VM" false "$(vm_field already_running)"
check "a dead starter: vm start stops the leftover VM" stopped "$(qemu_left2 "$pid")"
vm_cmd stop
stale_start reused
FAKE_QEMU=exit:0 run --json "$tmp/prog"
check "a reused owner pid: run boots a one-shot VM" one-shot "$(json_field vm)"
check "a reused owner pid: run succeeds" 0 "$status"
check "a reused owner pid: run stops the leftover VM" stopped "$(qemu_left2 "$pid")"
vm_stop_all

# Ctrl-C during vm start leaves no QEMU, no state and no lock. A background process ignores SIGINT
# unless it resets it, as a foreground command in a terminal doesn't need to.
foreground() { exec perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$@"; }
rm -f "$tmp/qemu-pid"
(FAKE_DOCKER_SLEEP=5 FAKE_QEMU=hang QNX_MAC_HOME="$home" QNX_MAC_SYSROOT="$tmp/sysroot" foreground "$root/bin/qnx-mac" vm start >"$tmp/out" 2>"$tmp/err") &
starter=$!
sleep 1
kill -INT "$starter"
wait "$starter"
check "Ctrl-C in vm start: 130" 130 "$?"
check "Ctrl-C in vm start: no QEMU" "not started" "$(qemu_left)"
check "Ctrl-C in vm start: no state" no "$([[ -e "$vm/state" ]] && echo yes || echo no)"
check "Ctrl-C in vm start: lock free" removed "$(lock)"
(FAKE_SSH=down FAKE_QEMU=hang QNX_MAC_HOME="$home" QNX_MAC_SYSROOT="$tmp/sysroot" foreground "$root/bin/qnx-mac" vm start >"$tmp/out" 2>"$tmp/err") &
starter=$!
for _ in $(seq 1 30); do [[ -e "$tmp/qemu-pid" && -e "$vm/state" ]] && break; sleep 0.1; done
sleep 0.3
pid="$(cat "$tmp/qemu-pid")"
kill -INT "$starter"
wait "$starter"
check "Ctrl-C while booting: 130" 130 "$?"
check "Ctrl-C while booting: QEMU stopped" stopped "$(qemu_left2 "$pid")"
check "Ctrl-C while booting: state gone" no "$([[ -e "$vm/state" ]] && echo yes || echo no)"
sleep 0.1
check "Ctrl-C while booting: lock free" removed "$(lock)"
# SIGTERM during the image build stops the build too.
rm -rf "$vm/image"
FAKE_DOCKER_SLEEP=5 FAKE_QEMU=hang QNX_MAC_HOME="$home" QNX_MAC_SYSROOT="$tmp/sysroot" "$root/bin/qnx-mac" vm start --json >"$tmp/out" 2>"$tmp/err" &
starter=$!
sleep 1
kill -TERM "$starter"
wait "$starter"
check "SIGTERM during vm start's image build: 143" 143 "$?"
check "SIGTERM during vm start's image build: one result" "valid 1" "$(valid_json "$tmp/out") $(grep -c . "$tmp/out")"
sleep 0.3
check "SIGTERM during vm start's image build: the build is stopped" "" "$(pgrep -f "$tmp/bin/docker .*mkqnximage")"
check "SIGTERM during vm start's image build: lock free" removed "$(lock)"
# With --json, each interrupt gives one JSON result, at any moment of the boot; SIGTERM and SIGHUP too.
# vm start polls SSH with its output sent to /dev/null; a signal then must still give a result.
for case in "INT 130 0.2" "INT 130 0.5" "INT 130 0.9" "TERM 143 0.5" "HUP 129 0.5"; do
  read -r signal code delay <<< "$case"
  rm -f "$tmp/qemu-pid"
  # In a process group of its own, which gets the signal as a terminal's foreground group does.
  FAKE_SSH=down FAKE_SSH_DELAY=0.6 FAKE_QEMU=hang QNX_MAC_HOME="$home" QNX_MAC_SYSROOT="$tmp/sysroot" perl -e '$SIG{INT} = "DEFAULT";
    setpgrp(0, 0); exec @ARGV' "$root/bin/qnx-mac" vm start --json >"$tmp/out" 2>"$tmp/err" &
  starter=$!
  for _ in $(seq 1 30); do [[ -e "$tmp/qemu-pid" && -e "$vm/state" ]] && break; sleep 0.1; done
  sleep "$delay"
  pid="$(cat "$tmp/qemu-pid")"
  kill -"$signal" -- "-$starter"
  wait "$starter" 2>/dev/null
  check "SIG$signal while booting (after ${delay}s), --json: $code" "$code" "$?"
  check "SIG$signal while booting (after ${delay}s), --json: one result" "valid 1" "$(valid_json "$tmp/out") $(grep -c . "$tmp/out")"
  check "SIG$signal while booting (after ${delay}s): QEMU stopped" stopped "$(sleep 0.3; qemu_left2 "$pid")"
done
# The same with standard output closed: vm start's signal trap writes the result, then exits.
rm -f "$tmp/qemu-pid"
FAKE_SSH=down FAKE_QEMU=hang QNX_MAC_HOME="$home" QNX_MAC_SYSROOT="$tmp/sysroot" "$tmp/closed-stdout" \
  "$root/bin/qnx-mac" vm start --json 2>"$tmp/err" &
starter=$!
for _ in $(seq 1 30); do [[ -e "$tmp/qemu-pid" && -e "$vm/state" ]] && break; sleep 0.1; done
sleep 0.5
pid="$(cat "$tmp/qemu-pid")"
kill -TERM "$starter"
wait "$starter" 2>/dev/null
check "stdout closed, SIGTERM while booting: 143" 143 "$?"
check "stdout closed, SIGTERM while booting: QEMU stopped" stopped "$(sleep 0.3; qemu_left2 "$pid")"
check "stdout closed, SIGTERM while booting: state gone" no "$([[ -e "$vm/state" ]] && echo yes || echo no)"

# QEMU runs in a session of its own: Ctrl-C or a hangup meant for the terminal, or for a script that
# ran vm start earlier, doesn't reach the VM.
perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash -c '
  trap "" INT HUP; QNX_MAC_HOME="$1" FAKE_QEMU=hang "$2" vm start >/dev/null 2>&1; sleep 30' _ "$home" "$root/bin/qnx-mac" &
script=$!
for _ in $(seq 1 50); do [[ -e "$vm/state" && "$(sed -n 's/^state=//p' "$vm/state")" == running ]] && break; sleep 0.1; done
pid="$(cat "$tmp/qemu-pid")"
check "QEMU leads its own process group" "$pid" "$(ps -o pgid= -p "$pid" | tr -d ' ')"
kill -INT -- "-$script"
kill -HUP -- "-$script"
sleep 0.3
check "Ctrl-C and a hangup in the script's group don't stop the VM" running "$(qemu_left2 "$pid")"
kill "$script" 2>/dev/null
vm_cmd stop
check "vm stop still stops a QEMU in its own session" stopped "$(qemu_left2 "$pid")"

# A failed start leaves nothing, with one JSON result.
FAKE_SSH=down FAKE_QEMU=hang vm_cmd start --json --timeout 1
check "SSH never answers: fails" 1 "$status"
check "SSH never answers: valid JSON" valid "$(valid_json "$tmp/out")"
check "SSH never answers: no QEMU" stopped "$(qemu_left2 "$(cat "$tmp/qemu-pid")")"
check "SSH never answers: no state" no "$([[ -e "$vm/state" ]] && echo yes || echo no)"

# The lock in both directions, and the messages.
holdlock "$home/vm/vm.lock"
echo 777 > "$home/vm/vm.lock.owner"
FAKE_QEMU=hang vm_cmd start --json
check "vm start while a run holds the VM: fails" 1 "$status"
check "vm start while a run holds the VM: says who" 1 "$(grep -c 'process 777' "$tmp/out")"
kill "$holder" 2>/dev/null
wait "$holder" 2>/dev/null
# Two vm starts at once: the second one says the first is starting the VM, not that a run has it.
rm -rf "$vm/image"
(FAKE_DOCKER_SLEEP=3 FAKE_QEMU=hang qemu vm start --json >"$tmp/first.out" 2>&1) &
first=$!
for _ in $(seq 1 30); do [[ "$(lock)" == left ]] && break; sleep 0.1; done
FAKE_QEMU=hang vm_cmd start --json
check "two vm starts: the second fails" 1 "$status"
check "two vm starts: the second names vm start" 1 "$(grep -c 'another qnx-mac vm start (process [0-9]*) is starting the VM' "$tmp/out")"
FAKE_QEMU=exit:0 run --json "$tmp/prog"
check "a run during vm start's image build: 126" 126 "$status"
check "a run during vm start's image build: says starting" 1 "$(grep -c 'still starting' "$tmp/out")"
wait "$first"
check "two vm starts: the first succeeds" 0 "$?"
vm_cmd stop
FAKE_QEMU=hang vm_cmd start
pid="$(cat "$tmp/qemu-pid")"
# The persistent VM is up: a run goes into it, but a vm start in progress or an unhealthy VM makes a
# one-shot run refuse, because the lock is held.
FAKE_SSH=down run --json "$tmp/prog"
check "run into a VM whose SSH has died: 126" 126 "$status"
check "run into a VM whose SSH has died: says so" 1 "$(grep -cE 'copy the program' "$tmp/out")"
sed -i '' 's/^state=running/state=starting/' "$vm/state"
printf 'owner=%s\n' "$$" >> "$vm/state"
run --json "$tmp/prog"
check "run during vm start: 126" 126 "$status"
check "run during vm start: says starting" 1 "$(grep -c 'still starting' "$tmp/out")"
sed -i '' -e 's/^state=starting/state=running/' -e '/^owner=/d' "$vm/state"
vm_cmd stop
check "stopped afterwards: QEMU gone" stopped "$(qemu_left2 "$pid")"
QNX_MAC_HOME="$home" "$root/bin/qnx-mac" core pull --json >"$tmp/out" 2>"$tmp/err"
check "core pull without a VM: 126, says so" "126 1" "$? $(grep -c 'no persistent VM is running' "$tmp/out")"

if [[ $failures -gt 0 ]]; then
  echo "run-host: $failures FAILED"
  exit 1
fi
echo "run-host: PASS"
