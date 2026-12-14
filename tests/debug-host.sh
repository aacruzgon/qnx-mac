#!/bin/bash
# Checks qnx-mac debug on the Mac alone, without QNX or a real container: fake docker, qemu-system-aarch64,
# ssh and scp stand in for them. Covers the argument handling, the mounts and GDB commands prepared,
# what stays clean on the protocol stream, the exit status, and that nothing is left however a session
# ends. Needs LLVM and the target files, to build the program. Exits 0 only if every check passes.
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT
# The person's own core store isn't this test's: its scratch QNX_MAC_HOME holds one.
unset QNX_MAC_CORE_STORE
# Nor are the caller's compiler cache and its settings: the programs below are built without one, and
# with ccache only in a cache of the test's own. A person's cache with hash_dir off (CCACHE_NOHASHDIR)
# could give them another run's objects.
unset QNX_MAC_COMPILER_LAUNCHER QNX_MAC_VERBOSE
while IFS= read -r var; do
  unset "$var"
done < <(env | sed -n 's/^\(CCACHE_[A-Za-z0-9_]*\)=.*/\1/p')

# The physical path: qnx-mac names its own files with readlink -f, so a checkout reached through a
# symlink must compare as the same directory.
root="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"
tmp="$(cd "$tmp" && pwd -P)"
# Every fake runs with $tmp in its command line, so this stops whatever a failing test leaves running,
# and only this run's: another copy of the test running at once has its own $tmp.
stop_fakes() {
  pkill -f "$tmp/" 2>/dev/null
  sleep 0.2
  pkill -9 -f "$tmp/" 2>/dev/null
}
trap 'stop_fakes; rm -rf "$tmp"' EXIT
failures=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}
contains() {  # Usage: contains <name> <fixed text> <file>
  if grep -qF -- "$2" "$3" 2>/dev/null; then
    echo "ok: $1"
  else
    echo "FAIL: $1: no [$2] in $3"
    sed 's/^/    /' "$3" 2>/dev/null | tail -20
    failures=$((failures + 1))
  fi
}
lacks() {  # Usage: lacks <name> <fixed text> <file>
  if grep -qF -- "$2" "$3" 2>/dev/null; then
    echo "FAIL: $1: found [$2] in $3"
    failures=$((failures + 1))
  else
    echo "ok: $1"
  fi
}
valid_status() { [[ "$status" == "$1" ]]; }

# The program with DWARF, in a project with sources, before QNX_MAC_HOME points elsewhere.
mkdir -p "$tmp/project/src" "$tmp/bin"
printf 'int value;\nint main(void) { return value; }\n' > "$tmp/project/src/prog.c"
(cd "$tmp/project" && "$root/bin/qnx-clang" -g src/prog.c -o prog) || exit 1
printf 'int lib(void) { return 1; }\n' > "$tmp/project/src/lib.c"
(cd "$tmp/project" && "$root/bin/qnx-clang" -shared src/lib.c -o libthing.so.1) || exit 1
program="$tmp/project/prog"
# A program with no debug information.
(cd "$tmp/project" && "$root/bin/qnx-clang" src/prog.c -o nodebug) || exit 1
# Sources named with .. in their paths: a header included as "../common/util.h", and an out-of-tree
# build (cd build && cc ../src/main.c gen.c).
mkdir -p "$tmp/inc/src" "$tmp/inc/common" "$tmp/oot/src" "$tmp/oot/build"
printf 'static inline int util(int x) { return x - 1; }\n' > "$tmp/inc/common/util.h"
printf '#include "../common/util.h"\nint main(void) { return util(1); }\n' > "$tmp/inc/src/main.c"
(cd "$tmp/inc" && "$root/bin/qnx-clang" -g src/main.c -o prog) || exit 1
printf 'int gen(void);\nint main(void) { return gen(); }\n' > "$tmp/oot/src/main.c"
printf 'int gen(void) { return 0; }\n' > "$tmp/oot/build/gen.c"
(cd "$tmp/oot/build" && "$root/bin/qnx-clang" -g ../src/main.c gen.c -o prog) || exit 1
# The same program built in two checkouts by a ccache user who shares objects between them (base_dir,
# and hash_dir off: CCACHE_BASEDIR, CCACHE_NOHASHDIR=1), in a cache of this test's own.
if command -v ccache >/dev/null 2>&1; then
  for checkout in first second; do
    mkdir -p "$tmp/ccache/$checkout/src" "$tmp/ccache/$checkout/build"
    printf 'int main(void) { return 0; }\n' > "$tmp/ccache/$checkout/src/main.c"
    (cd "$tmp/ccache/$checkout/build" && export QNX_MAC_COMPILER_LAUNCHER=ccache CCACHE_DIR="$tmp/ccache/cache" \
      CCACHE_CONFIGPATH="$tmp/ccache/ccache.conf" CCACHE_BASEDIR="$tmp/ccache" CCACHE_NOHASHDIR=1 &&
      "$root/bin/qnx-clang" -g -c ../src/main.c -o main.o && "$root/bin/qnx-clang" main.o -o prog) || exit 1
  done
fi
# A program whose debug information names files in the home directory's dot-directories and Library,
# and a source outside the project, by #line, as a crafted program could.
crafted_home="$tmp/crafted-home"
mkdir -p "$crafted_home/.ssh" "$crafted_home/.config/gh" "$crafted_home/Library/Keychains" "$crafted_home/elsewhere/lib"
echo secret > "$crafted_home/.ssh/known_hosts"
echo secret > "$crafted_home/.config/gh/hosts.yml"
echo secret > "$crafted_home/Library/Keychains/login.keychain-db"
printf 'int shared(void) { return 2; }\n' > "$crafted_home/elsewhere/lib/shared.c"
echo other > "$crafted_home/elsewhere/lib/unrelated.txt"
cat > "$tmp/project/src/crafted.c" <<EOF
#line 1 "$crafted_home/.ssh/known_hosts"
int a(void) { return 1; }
#line 1 "$crafted_home/.config/gh/hosts.yml"
int b(void) { return 2; }
#line 1 "$crafted_home/Library/Keychains/login.keychain-db"
int c(void) { return 3; }
#line 1 "$crafted_home/elsewhere/lib/shared.c"
int d(void) { return 4; }
#line 1 "$tmp/project/src/crafted.c"
int main(void) { return a() + b() + c() + d(); }
EOF
(cd "$tmp/project" && "$root/bin/qnx-clang" -g src/crafted.c -o crafted) || exit 1
# A source reached through a symbolic link to a directory outside the project (vendor -> elsewhere),
# and one through a link, without a dot in its name, to the home directory's ~/.ssh.
mkdir -p "$tmp/linked/src" "$tmp/vendorlib"
printf 'int vend(void) { return 7; }\n' > "$tmp/vendorlib/v.c"
ln -s "$tmp/vendorlib" "$tmp/linked/vendor"
ln -s "$crafted_home/.ssh" "$tmp/linked/keys"
printf 'int vend(void);\n#line 1 "%s"\nint k(void) { return 1; }\n#line 5 "%s"\nint main(void) { return vend() + k(); }\n' \
  "$tmp/linked/keys/known_hosts" "$tmp/linked/src/main.c" > "$tmp/linked/src/main.c"
(cd "$tmp/linked" && "$root/bin/qnx-clang" -g src/main.c vendor/v.c -o prog) || exit 1
# And one with two sources through that link: the vendor directory is mounted, not two copies.
printf 'int wend(void) { return 8; }\n' > "$tmp/vendorlib/w.c"
printf 'int vend(void);\nint wend(void);\nint main(void) { return vend() + wend(); }\n' > "$tmp/linked/src/two.c"
(cd "$tmp/linked" && "$root/bin/qnx-clang" -g src/two.c vendor/v.c vendor/w.c -o two) || exit 1
# A program that names Rust's pretty-printers in .debug_gdb_scripts, as rustc's programs do.
printf '__asm__(".pushsection .debug_gdb_scripts, \\"MS\\",@progbits,1\\n.byte 1\\n.asciz \\"gdb_load_rust_pretty_printers.py\\"\\n.popsection");\nint main(void) { return 0; }\n' \
  > "$tmp/project/src/rusty.c"
(cd "$tmp/project" && "$root/bin/qnx-clang" -g src/rusty.c -o rusty) || exit 1

# The docker client: records each call. "run" is GDB, whose behaviour FAKE_GDB chooses:
#   exit:<n>   exit with n
#   output     print one protocol line to stdout, one to stderr, exit 0
#   stdin      wait for end-of-file on stdin, exit 0
#   record     the same, keeping what it read in gdb-read
#   hang       wait until docker kill is called for the container
#   crash:<n>  crash as GDB does with signal n: an internal error on stdout, a fatal signal on stderr,
#              "signal <n>" in QNX_MAC_DEBUG_STATUS_FILE (as gdb-run.pl writes it), exit 128 + n
#   stay:<n>   crash as GDB can, its fatal signal's message in MI on stdout, then stay until a line
#              comes (kept in gdb-read), and end as crash:<n> does
#   stay-eof:<n>  the same, until the end of input (the lines kept in gdb-read)
cat > "$tmp/bin/docker" <<'FAKE'
#!/bin/bash
echo "docker $*" >> "$FAKE_DIR/docker-calls"
case "$1" in
  info) [[ "${FAKE_DOCKER_DOWN:-0}" == 0 ]]; exit ;;
  image) [[ "${FAKE_IMAGE_MISSING:-0}" == 0 ]]; exit ;;
  kill)
    shift
    if [[ "$1" == -s ]]; then
      echo "signal $2 $3 $(perl -MTime::HiRes=time -e 'printf "%.3f", time')" >> "$FAKE_DIR/docker-signals"
    else
      touch "$FAKE_DIR/killed-$1"
    fi
    exit 0 ;;
  run) ;;
  *) exit 0 ;;
esac
shift
# qnx-mac vm start: the check for sshd-auth and the image build.
if [[ "$*" == *mkqnximage* ]]; then
  while [[ $# -gt 0 && "$1" != -w ]]; do shift; done
  mkdir -p "$2/output"
  echo fake-image > "$2/output/ifs.bin"
  echo fake-disk > "$2/output/disk-qemu.vmdk"
  exit 0
fi
[[ "$*" != *sshd-auth* ]] || exit 0
# The SDP's coreinfo -l on a core file: what $FAKE_DIR/coreinfo holds, nothing if there's no such file.
if [[ "$*" == *"coreinfo -l"* ]]; then
  printf '%s\n' "$@" > "$FAKE_DIR/coreinfo-run"
  cat "$FAKE_DIR/coreinfo" 2>/dev/null
  exit 0
fi
printf '%s\n' "$@" > "$FAKE_DIR/docker-run"
# The session's own files that are mounted, as the container would find them: each file's mode and
# checksum, and each directory's mode, under the path it is mounted at.
: > "$FAKE_DIR/mounted"
for arg in "$@"; do
  case "$arg" in
    type=bind,*/debug.*) ;;
    *) continue ;;
  esac
  src="${arg#*\"src=}" src="${src%%\",\"dst=*}" dst="${arg#*\"dst=}" dst="${dst%%\"*}"
  find "$src" -print | while IFS= read -r f; do
    if [[ -d "$f" ]]; then
      echo "$(stat -f %Lp "$f") dir $dst${f#"$src"}"
    else
      echo "$(stat -f %Lp "$f") $(shasum < "$f" | cut -c1-12) $dst${f#"$src"}"
    fi
  done >> "$FAKE_DIR/mounted"
done
name="" session="" status_file=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [[ "${args[$i]}" == --name ]] && name="${args[$((i + 1))]}"
  [[ "${args[$i]}" == QNX_MAC_DEBUG_STATUS_FILE=* ]] && status_file="${args[$i]#*=}"
  [[ "${args[$i]}" == /opt/qnx-mac/gdb-session.sh ]] && session="${args[$((i + 1))]}"
done
[[ -z "$session" ]] || cp "$session" "$FAKE_DIR/session.gdb"
[[ -z "$session" || ! -f "$(dirname "$session")/connected.gdb" ]] || cp "$(dirname "$session")/connected.gdb" "$FAKE_DIR/connected.gdb"
case "${FAKE_GDB:-exit:0}" in
  exit:*) exit "${FAKE_GDB#exit:}" ;;
  output) echo '=gdb-protocol-line'; echo 'a line on stderr' >&2; exit 0 ;;
  stdin) cat >/dev/null; exit 0 ;;
  record) cat > "$FAKE_DIR/gdb-read"; exit 0 ;;
  crash:*)
    echo '&"../../gdb/infrun.c:6265: internal-error: finish_step_over: Assertion failed.\n"'
    echo 'Fatal signal: Aborted' >&2
    [[ -z "$status_file" ]] || echo "signal ${FAKE_GDB#crash:}" > "$status_file"
    exit $((128 + ${FAKE_GDB#crash:})) ;;
  stay:* | stay-eof:*)
    echo '=thread-group-added,id="i1"'
    printf '%s\n' '&"\n\n"' '&"Fatal signal: "' '&"Segmentation fault"' '&"\n"' \
      '&"A fatal error internal to GDB has been detected, further\ndebugging is not possible.  GDB will now terminate.\n\n"'
    if [[ "$FAKE_GDB" == stay:* ]]; then
      IFS= read -r line && printf '%s\n' "$line" > "$FAKE_DIR/gdb-read"
    else
      cat > "$FAKE_DIR/gdb-read"
    fi
    [[ -z "$status_file" ]] || echo "signal ${FAKE_GDB#*:}" > "$status_file"
    exit $((128 + ${FAKE_GDB#*:})) ;;
  hang)
    trap '' TERM HUP
    while [[ ! -e "$FAKE_DIR/killed-$name" ]]; do sleep 0.1; done
    exit 137 ;;
esac
FAKE
# QEMU: stays up until killed.
cat > "$tmp/bin/qemu-system-aarch64" <<'FAKE'
#!/bin/bash
echo $$ > "$FAKE_DIR/qemu-pid"
trap 'exit 0' TERM
while :; do sleep 0.1 & wait $!; done
FAKE
# SSH: a forward listens on the port like the real one; commands are recognised by their text, recorded,
# and answered as QNX would. The hold shell waits for end-of-file and then records what it would do.
cat > "$tmp/bin/ssh" <<'FAKE'
#!/bin/bash
args=() forward="" known="" port=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o)
      case "$2" in UserKnownHostsFile=*) known="${2#*=}" known="${known#\"}" known="${known%\"}" ;; esac
      shift 2 ;;
    -p) port="$2"; shift 2 ;;
    -i | -F) shift 2 ;;
    -L) forward="$2"; shift 2 ;;
    -N | -T | -t | -tt | -n) shift ;;
    *) args+=("$1"); shift ;;
  esac
done
remote="${args[*]:1}"
if [[ -n "$forward" ]]; then
  # qnx-mac debug makes no forward; if it did, this stays up as one would, until it is killed.
  echo "forward $forward $$" >> "$FAKE_DIR/ssh-log"
  trap 'exit 0' TERM
  while :; do sleep 0.1 & wait $!; done
fi
echo "ssh $remote" >> "$FAKE_DIR/ssh-log"
[[ "${FAKE_SSH:-up}" == up ]] || { echo "ssh: connect to host 127.0.0.1 port 22: Connection refused" >&2; exit 255; }
# FAKE_SSH_RESET_ON=<text>: the first connection (but the one that holds the session) whose command
# holds <text> is reset as QEMU's backlog of one resets one: status 255, and nothing said.
if [[ -n "${FAKE_SSH_RESET_ON:-}" && "$remote" == *"$FAKE_SSH_RESET_ON"* && "$remote" != *"read -r x"* && ! -e "$FAKE_DIR/reset-on" ]]; then
  printf '%s\n' "$remote" > "$FAKE_DIR/reset-on"
  exit 255
fi
# The VM's host key, recorded on first contact, as StrictHostKeyChecking=accept-new does.
[[ -z "$known" || -e "$known" ]] || echo "[127.0.0.1]:$port ssh-ed25519 AAAAfake${FAKE_HOST_KEY:-1}" > "$known"
case "$remote" in
  true | "") exit 0 ;;
  *"pdebug -f"* | *'pdebug)" -f'*) echo 777; exit 0 ;;
  *netstat*)
    attempts="$(cat "$FAKE_DIR/netstat-count" 2>/dev/null || echo 0)"
    attempts=$((attempts + 1))
    echo "$attempts" > "$FAKE_DIR/netstat-count"
    [[ "$attempts" -gt "${FAKE_PDEBUG_FAILS:-0}" ]]
    exit ;;
  "cat '"*)
    # The core file, read from QNX.
    [[ "${FAKE_CORE:-ok}" == ok ]] || { echo "cat: /data/x: No such file or directory" >&2; exit 1; }
    echo core
    exit 0 ;;
  *"read -r x"*)
    [[ -z "${FAKE_HOLD_LOST:-}" ]] || exit 255
    cat >/dev/null
    printf '%s\n' "$remote" >> "$FAKE_DIR/hold-ended"
    exit 0 ;;
esac
exit 0
FAKE
cat > "$tmp/bin/scp" <<'FAKE'
#!/bin/bash
files=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -P | -i | -o | -F) shift 2 ;;
    -O | -q | -r | -p) shift ;;
    *) files+=("$1"); shift ;;
  esac
done
echo "scp ${files[0]} -> ${files[1]}" >> "$FAKE_DIR/ssh-log"
[[ "${FAKE_SSH:-up}" == up ]] || { echo "lost connection" >&2; exit 255; }
case "${files[0]}" in
  *:*)
    # A file from QNX: the core file.
    [[ "${FAKE_CORE:-ok}" == ok ]] || { echo "scp: /data/x: No such file or directory" >&2; exit 1; }
    echo core > "${files[1]}" ;;
  *) ;;
esac
exit 0
FAKE
chmod +x "$tmp/bin/docker" "$tmp/bin/qemu-system-aarch64" "$tmp/bin/ssh" "$tmp/bin/scp"
export PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp"

home="$tmp/home"
mkdir -p "$tmp/sysroot"
# llvm-dwarfdump and llvm-readelf look at the real program; the sysroot only needs to exist.
export QNX_MAC_HOME="$home" QNX_MAC_SYSROOT="$tmp/sysroot"
vm_start() {
  rm -f "$tmp/qemu-pid"
  FAKE_GDB=exit:0 "$root/bin/qnx-mac" vm start >/dev/null 2>&1
}
# The token of debug-input.pl's own commands to GDB.
own=4242424242
reset_logs() {
  rm -f "$tmp/ssh-log" "$tmp/docker-calls" "$tmp/docker-run" "$tmp/session.gdb" "$tmp/hold-ended" "$tmp/docker-signals" \
    "$tmp"/killed-* "$tmp/netstat-count" "$tmp/out" "$tmp/err"
}
debug() {  # Runs qnx-mac debug with stdin from /dev/null. Leaves $status, $tmp/out, $tmp/err.
  reset_logs
  "$root/bin/qnx-mac" debug "$@" </dev/null >"$tmp/out" 2>"$tmp/err"
  status=$?
}
session_was_torn_down() {  # Usage: session_was_torn_down <name>
  local leftover
  sleep 0.3
  # This run's fakes only, by the path they run from: not another copy of this test's.
  leftover="$(ps -axo pid=,command= | awk -v ssh="$tmp/bin/ssh" -v docker="$tmp/bin/docker" \
    'index($0, ssh " ") || index($0, docker " ") { print }' | grep -v ' awk ' || true)"
  check "$1: no ssh or GDB container left" "" "$leftover"
  check "$1: the temporary files are gone" "" "$(find "$home/vm/persistent" -maxdepth 1 -name 'debug.*' 2>/dev/null)"
}

# ---------------------------------------------------------------------------------- arguments, no VM
# Each with the message it must give: every later failure is also 126, so the status alone proves nothing.
for case in "--bogus $program|unknown debug option" "--attach|--attach needs a process id" \
  "--attach abc $program|a whole number above 0" "--core|--core needs a core file" \
  "--interpreter|--interpreter needs mi2 or dap" "--interpreter vim $program|--interpreter needs mi2 or dap" \
  "--file|--file needs a file" "--env|--env needs NAME=VALUE" "--env NOVALUE $program|--env needs NAME=VALUE" \
  "--env 1A=x $program|can only use letters, digits and _" "--env =x $program|has no name before the =" \
  "--env A=1 --attach 12 $program|--env can't be given with --attach or --core" \
  "--env A=1 --core /x $program|--env can't be given with --attach or --core"; do
  bad="${case%%|*}"
  # shellcheck disable=SC2086  # split on purpose
  debug $bad
  check "'qnx-mac debug $bad': 126" 126 "$status"
  check "'qnx-mac debug $bad': nothing on stdout" "" "$(cat "$tmp/out")"
  contains "'qnx-mac debug $bad': says so" "${case#*|}" "$tmp/err"
done
for flag in --help -h "--interpreter mi2 --help"; do
  # shellcheck disable=SC2086  # split on purpose
  debug $flag
  check "'qnx-mac debug $flag': 0, the debug part of the usage" "0 Usage:|  qnx-mac debug [options] <program> [args...]" \
    "$status $(head -2 "$tmp/out" | paste -sd '|' -)"
  check "'qnx-mac debug $flag': nothing on stderr" "" "$(cat "$tmp/err")"
done
debug
check "no arguments: 126" 126 "$status"
contains "no arguments: usage" "usage: qnx-mac debug" "$tmp/err"
debug --attach 12 --core /x "$program"
check "--attach and --core together: 126" 126 "$status"
contains "--attach and --core together: says so" "can't be used together" "$tmp/err"
debug --attach 12 "$program" arg
contains "--attach with arguments: says so" "arguments can't be given" "$tmp/err"
debug "$tmp/project/does-not-exist"
contains "a missing program: says so" "program not found" "$tmp/err"
debug /bin/ls
check "not a QNX program: 126" 126 "$status"
contains "not a QNX program: says so" "isn't a QNX aarch64le program" "$tmp/err"
debug --file "$tmp/no-such.so" "$program"
contains "a missing --file: says so" "file not found" "$tmp/err"
cp "$program" "$tmp/project/my prog"
debug "$tmp/project/my prog"
contains "a space in the program's name: says so" "names on QNX can only use" "$tmp/err"

debug "$program"
check "no VM: 126" 126 "$status"
contains "no VM: names vm start" "qnx-mac vm start" "$tmp/err"
check "no VM: none started" no "$([[ -e "$tmp/qemu-pid" ]] && echo yes || echo no)"
check "no VM: docker wasn't run" "" "$(grep 'docker run' "$tmp/docker-calls" || true)"

FAKE_DOCKER_DOWN=1 debug "$program"
contains "container runtime down: says so" "container runtime" "$tmp/err"
FAKE_IMAGE_MISSING=1 debug "$program"
contains "no image: says so" "qnx-mac setup" "$tmp/err"

# An editor started from the Dock has no LANG or LC_ALL, while the VM was started from a terminal that
# has them, and ps writes the QEMU's start time in the locale's format: the session must still find it.
rm -f "$tmp/qemu-pid"
LANG=en_GB.UTF-8 LC_ALL=en_GB.UTF-8 FAKE_GDB=exit:0 "$root/bin/qnx-mac" vm start >/dev/null 2>&1
check "the fake VM is up, started in en_GB" 0 "$("$root/bin/qnx-mac" vm status >/dev/null 2>&1; echo $?)"
reset_logs
env -u LANG -u LC_ALL -u LC_CTYPE -u LC_TIME FAKE_GDB=exit:0 "$root/bin/qnx-mac" debug "$program" </dev/null >"$tmp/out" 2>"$tmp/err"
check "no LANG or LC_ALL: qnx-mac debug finds the VM" 0 "$?"
lacks "no LANG or LC_ALL: no 'no persistent VM'" "no persistent VM" "$tmp/err"
reset_logs
env -u LANG -u LC_ALL -u LC_CTYPE -u LC_TIME FAKE_GDB=exit:0 "$root/bin/qnx-gdb" -i=dap "$program" </dev/null >"$tmp/out" 2>"$tmp/err"
check "no LANG or LC_ALL: bin/qnx-gdb finds the VM" 0 "$?"
lacks "no LANG or LC_ALL: bin/qnx-gdb: no 'no persistent VM'" "no persistent VM" "$tmp/err"
"$root/bin/qnx-mac" vm stop >/dev/null 2>&1

vm_start
check "the fake VM is up" 0 "$("$root/bin/qnx-mac" vm status >/dev/null 2>&1; echo $?)"
FAKE_SSH=down debug "$program"
check "the VM not answering: 126" 126 "$status"
contains "the VM not answering: says so" "vm stop" "$tmp/err"
FAKE_GDB=exit:0 debug "$program"
check "a session: 0" 0 "$status"

# --------------------------------------------------------------------------------------- a session
FAKE_GDB=exit:5 debug "$program" one "two words"
check "the exit status is GDB's" 5 "$status"
run_args="$tmp/docker-run"
# GDB isn't the container's first process, whose crash would end with 127 or not at all: an init is,
# and sends the container's signals to GDB's process group. GDB's own core isn't kept.
contains "GDB runs under an init" "--init" "$run_args"
contains "the init sends each signal to GDB's process group" "TINI_KILL_PROCESS_GROUP=1" "$run_args"
contains "no core file of GDB itself" "core=0" "$run_args"
contains "gdb-run.pl's status file is in a directory of the session's" "QNX_MAC_DEBUG_STATUS_FILE=$home/vm/persistent/debug." "$run_args"
check "that directory is the one mount GDB may write to" "/gdb" \
  "$(grep '^type=bind' "$run_args" | grep -v ',readonly$' | sed -n 's/.*\(\/gdb\)",.*/\1/p')"
lacks "not a terminal: no docker -t" "-t" <(grep -x -- '-t' "$run_args")
contains "the container's name" "--name" "$run_args"
# The label that tells this home's sessions from another's (the tests count only their own containers).
check "the container is labelled with its QNX_MAC_HOME, resolved" "qnx-mac.home=$(cd "$home" && pwd -P)" \
  "$(sed -n '/^--label$/{n;p;}' "$run_args")"
contains "never looks for the image online" "--pull" "$run_args"
contains "the host name is added for runtimes that lack it" "--add-host=host.docker.internal:host-gateway" "$run_args"
contains "the program is mounted at its own path, read-only" ",\"dst=$program\",readonly" "$run_args"
contains "the project's directory is mounted, read-only, for its sources" "type=bind,\"src=$tmp/project\",\"dst=$tmp/project\",readonly" "$run_args"
lacks "not the source's own directory, which a rebuild can replace" "\"dst=$tmp/project/src\"" "$run_args"
contains "the target files are mounted, read-only" "type=bind,\"src=$tmp/sysroot\",\"dst=$tmp/sysroot\",readonly" "$run_args"
lacks "the home directory isn't mounted" "\"dst=$HOME\"" "$run_args"
contains "GDB's session file is passed on" "/opt/qnx-mac/gdb-session.sh" "$run_args"
guest_port="$(sed -n 's/.*pdebug -f \([0-9]*\).*/\1/p' "$tmp/ssh-log" | head -1)"
contains "pdebug's port on QNX is given to the container" "QNX_MAC_DEBUG_GUEST_PORT=$guest_port" "$run_args"
contains "the VM's SSH port is given to the container" "QNX_MAC_DEBUG_SSH_PORT=$(sed -n 's/^ssh_port=//p' "$home/vm/persistent/state")" "$run_args"
contains "the VM's key and known_hosts are mounted, read-only" ",\"dst=/opt/qnx-mac-debug/ssh\",readonly" "$run_args"
lacks "pdebug's port isn't forwarded on the Mac" "forward " "$tmp/ssh-log"
remote_dir="$(sed -n 's/^scp .* -> root@127.0.0.1:\(.*\)$/\1/p' "$tmp/ssh-log" | head -1)"
check "the program goes to a directory of its own" yes "$([[ "$remote_dir" == /tmp/qnx-mac-* ]] && echo yes || echo no)"
contains "pdebug on the library path of the session" "LD_LIBRARY_PATH='$remote_dir'" "$tmp/ssh-log"
contains "pdebug is started" "pdebug -f" "$tmp/ssh-log"
contains "stops at main: tbreak" "tbreak main" "$tmp/session.gdb"
contains "stops at main: run" "run" "$tmp/session.gdb"
contains "GDB connects through the container's ssh" "target qnx @TARGET@" "$tmp/session.gdb"
check "GDB checks the connection right after connecting" "python" "$(sed -n '/^target qnx/{n;p;}' "$tmp/session.gdb")"
contains "a connection that failed ends the session with 126" 'gdb.execute("quit 126")' "$tmp/session.gdb"
check "at GDB's prompt: the hint for a thread that ended is loaded, after the check" "source /opt/qnx-mac/gdb-hint.py" \
  "$(sed -n '/^end$/{n;p;q;}' "$tmp/session.gdb")"
contains "at GDB's prompt: the hint is in the directory mounted at /opt/qnx-mac" "type=bind,\"src=$root/container\",\"dst=/opt/qnx-mac\",readonly" "$run_args"
check "at GDB's prompt: the hint's file is there" yes "$([[ -f "$root/container/gdb-hint.py" ]] && echo yes || echo no)"
contains "the check runs again after the session's commands" 'gdb.execute("quit 126")' "$tmp/connected.gdb"
contains "the program's remote path" "set nto-executable $remote_dir/prog" "$tmp/session.gdb"
contains "arguments" 'set args "one" "two words"' "$tmp/session.gdb"
contains "cleanup stops pdebug" "kill -KILL 777" "$tmp/hold-ended"
contains "cleanup stops the program by its directory" "'$remote_dir'/*" "$tmp/hold-ended"
contains "cleanup removes the directory" "rm -rf '$remote_dir'" "$tmp/hold-ended"
check "cleanup happens once, in the shell on QNX" "" "$(grep -v 'read -r x' "$tmp/ssh-log" | grep -F "rm -rf '$remote_dir'" || true)"
session_was_torn_down "a session"
FAKE_GDB=exit:0 debug "$program" --help -h
contains "-h and --help after the program are its arguments" 'set args "--help" "-h"' "$tmp/session.gdb"

# A crash of GDB, which gdb-run.pl records in the session's status file: 128 + the signal, and a message
# that says so, with GDB's last lines in MI. An exit status above 128 without the record is GDB's own.
FAKE_GDB=crash:6 debug "$program"
check "GDB crashed: 128 + its signal" 134 "$status"
contains "GDB crashed: says so" "qnx-mac: GDB crashed (signal 6, SIGABRT): a fault in the SDP's GDB" "$tmp/err"
lacks "GDB crashed, not MI: no lines from the protocol" "the last of what GDB wrote" "$tmp/err"
session_was_torn_down "GDB crashed"
FAKE_GDB=crash:11 debug --interpreter mi2 "$program"
check "GDB crashed, MI: 128 + its signal" 139 "$status"
contains "GDB crashed, MI: says so" "qnx-mac: GDB crashed (signal 11, SIGSEGV)" "$tmp/err"
contains "GDB crashed, MI: GDB's last lines" 'qnx-mac:   &"../../gdb/infrun.c:6265: internal-error: finish_step_over' "$tmp/err"
check "GDB crashed, MI: standard output is the protocol alone, GDB's and then qnx-mac's" \
  '&"../../gdb/infrun.c:6265: internal-error: finish_step_over: Assertion failed.\n"|~"qnx-mac: GDB crashed|~"qnx-mac: GDB message' \
  "$(sed -e 's/GDB crashed.*/GDB crashed/' -e "s/GDB's message.*/GDB message/" "$tmp/out" | paste -sd '|' -)"
session_was_torn_down "GDB crashed, MI"
check "GDB crashed, MI: the editor's console says so too" \
  '~"qnx-mac: GDB crashed (signal 11, SIGSEGV): a fault in the SDP'"'"'s GDB, not in the program or qnx-mac. The session has ended; start it again.\n"' \
  "$(grep -F '~"qnx-mac: GDB crashed' "$tmp/out")"
check "GDB crashed, MI: and gives GDB's own words" \
  '~"qnx-mac: GDB'"'"'s message: internal-error: finish_step_over: Assertion failed.\n"' "$(grep -F '~"qnx-mac: GDB'"'"'s message' "$tmp/out")"
FAKE_GDB=exit:134 debug --interpreter mi2 "$program"
check "GDB's own exit status 134: passed on" 134 "$status"
lacks "GDB's own exit status 134: not a crash" "crashed" "$tmp/err"
lacks "GDB's own exit status 134: not a crash in the editor's console" "crashed" "$tmp/out"
# A GDB that crashed and stays until it reads another line, while the editor sends nothing and keeps
# its side open: the session still ends by itself, with the crash's status, within a few seconds.
crash_stays() {  # Usage: crash_stays <FAKE_GDB>; leaves $status, $crash_seconds
  local pid start i
  reset_logs
  rm -f "$tmp/gdb-read" "$tmp/editor" && mkfifo "$tmp/editor"
  FAKE_GDB="$1" "$root/bin/qnx-mac" debug --interpreter mi2 "$program" <"$tmp/editor" >"$tmp/out" 2>"$tmp/err" &
  pid=$!
  start=$SECONDS
  exec 7>"$tmp/editor"
  for ((i = 0; i < 300; i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  kill -0 "$pid" 2>/dev/null && kill -TERM "$pid"
  wait "$pid"
  status=$?
  crash_seconds=$((SECONDS - start))
  exec 7>&-
}
crash_stays stay:11
check "GDB crashed and stayed: 139" 139 "$status"
check "GDB crashed and stayed: the session ended by itself" yes "$([[ $crash_seconds -le 15 ]] && echo yes || echo "no, after ${crash_seconds}s")"
check "GDB crashed and stayed: what GDB read was qnx-mac's own command" "${own}5-list-features" "$(cat "$tmp/gdb-read" 2>/dev/null)"
contains "GDB crashed and stayed: says so" "qnx-mac: GDB crashed (signal 11, SIGSEGV)" "$tmp/err"
session_was_torn_down "GDB crashed and stayed"
crash_stays stay-eof:6
check "GDB crashed and stayed for the end of its input: 134" 134 "$status"
check "GDB crashed and stayed for the end of its input: the session ended by itself" yes "$([[ $crash_seconds -le 15 ]] && echo yes || echo "no, after ${crash_seconds}s")"
check "GDB crashed and stayed for the end of its input: it got it" "${own}5-list-features" "$(cat "$tmp/gdb-read" 2>/dev/null)"
session_was_torn_down "GDB crashed and stayed for the end of its input"

# --env: the variables go to pdebug, whose environment the program inherits, quoted for QNX's shell, and
# LD_LIBRARY_PATH's value after the session's directory.
# shellcheck disable=SC2016  # meant literally
FAKE_GDB=exit:0 debug --env E1=1 --env 'E2=it'"'"'s $HOME `x`' --env LD_LIBRARY_PATH=/mine "$program"
check "--env: a session" 0 "$status"
remote_dir="$(sed -n 's/^scp .* -> root@127.0.0.1:\(.*\)$/\1/p' "$tmp/ssh-log" | head -1)"
contains "--env: on pdebug's command line" "E1='1' E2='it'\\''s \$HOME \`x\`' LD_LIBRARY_PATH='$remote_dir':'/mine' exec pdebug -f" "$tmp/ssh-log"
# The assignments alone, between the check of the mark's stop and pdebug.
prefix="$(sed -n 's/^ssh .*; fi; \(.*\)exec pdebug -f .*/\1/p' "$tmp/ssh-log" | head -1)"
# shellcheck disable=SC2016  # meant literally
check "--env: the values reach pdebug intact" "$(printf '%s\n' 1 'it'"'"'s $HOME `x`' "$remote_dir:/mine")" \
  "$(printf '#!/bin/sh\nprintf "%%s\\n" "$E1" "$E2" "$LD_LIBRARY_PATH"\n' > "$tmp/show-env"; chmod +x "$tmp/show-env"
    env -u LD_LIBRARY_PATH /bin/sh -c "$prefix\"\$0\"" "$tmp/show-env")"
contains "--env: the program is still on GDB's command line" "$program" "$run_args"
lacks "--env: nothing of it reaches GDB" "E1" "$tmp/session.gdb"
FAKE_GDB=exit:0 debug --env PATH=/nonexistent "$program"
check "--env PATH: a session" 0 "$status"
contains "--env PATH: pdebug is found with QNX's own PATH" "PATH='/nonexistent' exec \"\$(command -v pdebug || echo pdebug)\" -f" "$tmp/ssh-log"
reset_logs
FAKE_GDB=exit:0 "$root/bin/qnx-gdb" -i=dap --env E1=from-an-editor "$program" </dev/null >"$tmp/out" 2>"$tmp/err"
check "bin/qnx-gdb --env: a session" 0 "$?"
contains "bin/qnx-gdb --env: reaches pdebug" "E1='from-an-editor'" "$tmp/ssh-log"
session_was_torn_down "--env"

# A Rust program (rustc names its pretty-printers in .debug_gdb_scripts): the toolchain's printers, which a
# fake rustc places, are mounted read-only and loaded from GDB's source path, before the program is read,
# with std's sources mounted too, and found at /rustc/<the toolchain's commit>, where a compiler cache or
# --remap-path-prefix puts them. A C program gets none of it. The rustc is rustup's, beside rustup on
# PATH, never the first rustc on PATH, which here is a Homebrew rustc with no printers
# (FAKE_BREW_SYSROOT); without rustup, that one.
mkdir -p "$tmp/rust-sysroot/lib/rustlib/etc" "$tmp/rust-sysroot/lib/rustlib/src/rust/library" "$tmp/rustup-bin" \
  "$tmp/brew-bin" "$tmp/brew-sysroot/lib/rustlib/src/rust/library"
touch "$tmp/rust-sysroot/lib/rustlib/etc/gdb_load_rust_pretty_printers.py"
rust_commit=0123456789abcdef0123456789abcdef01234567
# shellcheck disable=SC2016  # expanded by the fake
printf '#!/bin/bash\n[[ "$*" == "--print sysroot" ]] && echo "${FAKE_RUST_SYSROOT:-%s}"\n[[ "$*" == -vV ]] && printf "rustc 1.100.1\\ncommit-hash: %%s\\n" "${FAKE_RUST_COMMIT-%s}"\nexit 0\n' \
  "$tmp/rust-sysroot" "$rust_commit" > "$tmp/rustup-bin/rustc"
# shellcheck disable=SC2016  # expanded by the fake
printf '#!/bin/bash\n[[ "$*" == "--print sysroot" ]] && echo "${FAKE_BREW_SYSROOT:-%s}"\n[[ "$*" == -vV ]] && printf "rustc 1.100.1 (Homebrew)\\ncommit-hash: fedcba9876543210fedcba9876543210fedcba98\\n"\nexit 0\n' \
  "$tmp/brew-sysroot" > "$tmp/brew-bin/rustc"
printf '#!/bin/bash\nexit 0\n' > "$tmp/rustup-bin/rustup"
chmod +x "$tmp/brew-bin/rustc" "$tmp/rustup-bin/rustc" "$tmp/rustup-bin/rustup"
path_before_rust="$PATH"
export PATH="$tmp/brew-bin:$tmp/rustup-bin:$PATH"
FAKE_GDB=exit:0 debug "$tmp/project/rusty"
check "Rust: a session" 0 "$status"
contains "Rust: the printers are mounted, read-only" "type=bind,\"src=$tmp/rust-sysroot/lib/rustlib/etc\",\"dst=/opt/qnx-mac-debug/rust-printers\",readonly" "$run_args"
contains "Rust: std's sources are mounted, read-only" "type=bind,\"src=$tmp/rust-sysroot/lib/rustlib/src/rust/library\",\"dst=$tmp/rust-sysroot/lib/rustlib/src/rust/library\",readonly" "$run_args"
# On the source path, where GDB looks for a .debug_gdb_scripts script; not the auto-load scripts
# directories, where it doesn't (on QNX it then warned "Missing auto-load script").
check "Rust: GDB finds the printers on its source path" 1 "$(grep -cx 'directory /opt/qnx-mac-debug/rust-printers' "$run_args")"
contains "Rust: and may load them" "add-auto-load-safe-path /opt/qnx-mac-debug/rust-printers" "$run_args"
check "Rust: before the program is read" "-iex" "$(grep -B1 -x 'directory /opt/qnx-mac-debug/rust-printers' "$run_args" | head -1)"
check "Rust: the program is still GDB's last argument" "$tmp/project/rusty" "$(tail -1 "$run_args")"
check "Rust: std's sources at /rustc/<commit> are found in the toolchain's" 1 \
  "$(grep -cxF "set substitute-path /rustc/$rust_commit \"$tmp/rust-sysroot/lib/rustlib/src/rust\"" "$run_args")"
check "Rust: substitute-path before the program is read" "-iex" "$(grep -B1 '^set substitute-path ' "$run_args" | head -1)"
FAKE_RUST_COMMIT=unknown FAKE_GDB=exit:0 debug "$tmp/project/rusty"
check "Rust, a toolchain without a commit hash: a session" 0 "$status"
lacks "Rust, a toolchain without a commit hash: no substitute-path" "substitute-path" "$run_args"
FAKE_RUST_SYSROOT="$tmp/nowhere" FAKE_GDB=exit:0 debug "$tmp/project/rusty"
check "Rust, no printers found: a session all the same" 0 "$status"
contains "Rust, no printers found: a warning" "pretty-printers weren't found" "$tmp/err"
lacks "Rust, no printers found: nothing mounted" "rust-printers" "$run_args"
FAKE_GDB=exit:0 debug "$program"
lacks "a C program: no Rust printers" "rust-printers" "$run_args"
lacks "a C program: no warning about them" "pretty-printers" "$tmp/err"
# Without rustup (none on PATH, in CARGO_HOME or in ~/.cargo/bin), the first rustc on PATH: Homebrew's,
# here with printers.
(CARGO_HOME="$tmp/no-cargo-home" HOME="$tmp/no-rust-home" PATH="$tmp/brew-bin:$tmp/bin:/usr/bin:/bin:/usr/sbin:/sbin" FAKE_BREW_SYSROOT="$tmp/rust-sysroot" \
  FAKE_GDB=exit:0 debug "$tmp/project/rusty"; echo "$status" > "$tmp/status")
check "Rust, no rustup: a session" 0 "$(cat "$tmp/status")"
contains "Rust, no rustup: the first rustc on PATH gives the printers" \
  "type=bind,\"src=$tmp/rust-sysroot/lib/rustlib/etc\",\"dst=/opt/qnx-mac-debug/rust-printers\",readonly" "$run_args"
check "Rust, no rustup: its commit" 1 \
  "$(grep -cxF "set substitute-path /rustc/fedcba9876543210fedcba9876543210fedcba98 \"$tmp/rust-sysroot/lib/rustlib/src/rust\"" "$run_args")"
export PATH="$path_before_rust"

# The connection that holds the shell on QNX can be dropped by a busy VM; the cleanup must still happen.
FAKE_HOLD_LOST=1 FAKE_GDB=exit:0 debug "$program"
grep -v 'read -r x' "$tmp/ssh-log" > "$tmp/ssh-log-others"
contains "a lost connection to QNX: pdebug is still stopped" "kill -KILL 777" "$tmp/ssh-log-others"
contains "a lost connection to QNX: the directory is still removed" "rm -rf '/tmp/qnx-mac-" "$tmp/ssh-log-others"
session_was_torn_down "a lost connection to QNX"
# And when the cleanup's own connection is then reset silently, it is sent again.
rm -f "$tmp/reset-on"
FAKE_SSH_RESET_ON="kill -KILL 777" FAKE_HOLD_LOST=1 FAKE_GDB=exit:0 debug "$program"
grep -v 'read -r x' "$tmp/ssh-log" > "$tmp/ssh-log-others"
check "a lost connection to QNX, the cleanup reset silently: sent again" "2 yes" \
  "$(grep -c 'kill -KILL 777' "$tmp/ssh-log-others") $([[ -e "$tmp/reset-on" ]] && echo yes || echo no)"
session_was_torn_down "a lost connection to QNX, the cleanup reset silently"
rm -f "$tmp/reset-on"

# A second pdebug port is tried if the first won't bind, and a pdebug that never starts is reported.
FAKE_PDEBUG_FAILS=1 FAKE_GDB=exit:0 debug "$program"
check "pdebug on a busy port: tried again" 0 "$status"
check "pdebug on a busy port: two tries" 2 "$(grep -c 'pdebug -f' "$tmp/ssh-log")"
FAKE_PDEBUG_FAILS=99 FAKE_GDB=exit:0 debug "$program"
check "pdebug that never starts: 126" 126 "$status"
contains "pdebug that never starts: says so" "couldn't start pdebug" "$tmp/err"

# A --file library is deployed and its directory is searched.
FAKE_GDB=exit:0 debug --file "$tmp/project/libthing.so.1" "$program"
contains "--file: mounted, read-only" ",\"dst=$tmp/project/libthing.so.1\",readonly" "$run_args"
contains "--file: GDB searches its directory" "set solib-search-path $tmp/project" "$tmp/session.gdb"

# A path with a space goes through the bind mount and to GDB unmangled.
mkdir "$tmp/with space"
cp "$program" "$tmp/with space/prog"
FAKE_GDB=exit:0 debug "$tmp/with space/prog"
contains "a space in a path: mounted" "\"dst=$tmp/with space/prog\"" "$run_args"
contains "a space in a path: given to GDB whole" "$tmp/with space/prog" "$run_args"
contains "a DAP client's fixed program path" "dst=/opt/qnx-mac-debug/program" "$run_args"

# A program's debug information names its source files, and the container mounts what it names: a
# crafted one must not get a dot-directory or ~/Library of the home directory mounted (the audit's).
cd "$tmp" && HOME="$crafted_home" FAKE_GDB=exit:0 debug "$tmp/project/crafted"
cd "$root" || exit 1
for name in .ssh .config/gh Library/Keychains; do
  lacks "crafted debug information: nothing under ~/$name is mounted" "src=$crafted_home/$name" "$run_args"
done
contains "crafted debug information: a source outside the project is mounted alone" \
  ",\"dst=$crafted_home/elsewhere/lib/shared.c\",readonly" "$run_args"
lacks "crafted debug information: not its directory" "\"src=$crafted_home/elsewhere/lib\"" "$run_args"
contains "crafted debug information: the program's own sources still are" "\"src=$tmp/project\"," "$run_args"
# HOME unset, as under launchd: the planner takes the user database's home directory, and the
# sources are mounted (the fake home is then a folder like any other, so the current directory, which
# holds it and the project, is the deepest that holds the sources).
(cd "$tmp" && unset HOME && FAKE_GDB=exit:0 debug "$tmp/project/crafted"; echo "$status" > "$tmp/status-nohome")
cd "$root" || exit 1
check "HOME unset: a session" 0 "$(cat "$tmp/status-nohome" 2>/dev/null)"
contains "HOME unset: the program's sources are mounted" "type=bind,\"src=$tmp\",\"dst=$tmp\",readonly" "$run_args"
lacks "HOME unset: not 'no source files found'" "no source files found" "$tmp/err"
lacks "HOME unset: no error" "unbound variable" "$tmp/err"

# Sources named with .. (the audit's): GDB runs, and opens them by those paths, through the
# directories mounted on the way.
cd "$tmp/inc" && FAKE_GDB=exit:0 debug "$tmp/inc/prog"
cd "$root" || exit 1
check "a header included as ../common/util.h: a session" 0 "$status"
check "a header included as ../common/util.h: the debug information names it so" yes \
  "$(grep -qxF "$tmp/inc/src/../common/util.h" <<<"$("${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/llvm-dwarfdump" --show-sources "$tmp/inc/prog")" && echo yes || echo no)"
contains "a header included as ../common/util.h: the project's directory is mounted" "type=bind,\"src=$tmp/inc\",\"dst=$tmp/inc\",readonly" "$run_args"
lacks "a header included as ../common/util.h: no mount by a path with .." "/../" "$run_args"
lacks "a header included as ../common/util.h: no warning" "warning" "$tmp/err"
cd "$tmp/oot/build" && FAKE_GDB=exit:0 debug "$tmp/oot/build/prog"
cd "$root" || exit 1
check "an out-of-tree build: a session" 0 "$status"
check "an out-of-tree build: the debug information names ../src/main.c" yes \
  "$(grep -qxF "$tmp/oot/build/../src/main.c" <<<"$("${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/llvm-dwarfdump" --show-sources "$tmp/oot/build/prog")" && echo yes || echo no)"
contains "an out-of-tree build: the build directory is mounted" "type=bind,\"src=$tmp/oot/build\",\"dst=$tmp/oot/build\",readonly" "$run_args"
contains "an out-of-tree build: ../src/main.c is mounted alone, at the path it leads to" ",\"dst=$tmp/oot/src/main.c\",readonly" "$run_args"
lacks "an out-of-tree build: no mount by a path with .." "/../" "$run_args"
# The ccache user's program in the second checkout (above): its debug information names its own
# directory, not the first one's, so that its own sources are mounted and GDB finds them there.
if command -v ccache >/dev/null 2>&1; then
  cd "$tmp/ccache/second/build" && FAKE_GDB=exit:0 debug "$tmp/ccache/second/build/prog"
  cd "$root" || exit 1
  check "ccache across checkouts: a session" 0 "$status"
  check "ccache across checkouts: the debug information names the second checkout's source" \
    "$tmp/ccache/second/build/../src/main.c" \
    "$("${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/llvm-dwarfdump" --show-sources "$tmp/ccache/second/build/prog" | grep '/main\.c$')"
  contains "ccache across checkouts: its ../src/main.c is mounted, at the path it leads to" \
    ",\"dst=$tmp/ccache/second/src/main.c\",readonly" "$run_args"
  lacks "ccache across checkouts: nothing of the first checkout's" "$tmp/ccache/first" "$run_args"
else
  echo "skipped: ccache across checkouts (ccache isn't installed)"
fi

# With no debug information, GDB still runs, with a warning.
FAKE_GDB=exit:0 debug "$tmp/project/nodebug"
contains "no sources for the program: a warning" "no source files found" "$tmp/err"

# ------------------------------------------------------------------------------ the protocol stream
for form in "--interpreter mi2" "--interpreter=mi2" "--interpreter dap"; do
  # shellcheck disable=SC2086  # split on purpose
  FAKE_GDB=output debug $form "$program"
  check "$form: stdout has only GDB's line" "=gdb-protocol-line" "$(cat "$tmp/out")"
  lacks "$form: no progress on stderr" "copying" "$tmp/err"
  contains "$form: GDB gets the interpreter option" "--interpreter=${form##*[ =]}" "$run_args"
  contains "$form: confirm off" "set confirm off" "$tmp/session.gdb"
  lacks "$form: doesn't stop at main itself" "tbreak main" "$tmp/session.gdb"
  lacks "$form: no hint at a prompt (MI recovers itself, DAP is left alone)" "gdb-hint.py" "$tmp/session.gdb"
done

# GDB exits while the editor still holds its end open: the teardown stops the input pump, silently.
reset_logs
{ sleep 3; } | FAKE_GDB=output "$root/bin/qnx-mac" debug --interpreter dap "$program" >"$tmp/out" 2>"$tmp/err"
lacks "GDB gone before the editor: no Terminated notice on stderr" "Terminated" "$tmp/err"

# --------------------------------------------------------------------------------- build IDs of cores
# debug --core checks the program against the build IDs that coreinfo lists in the core: another
# binary is refused unless --force, and QNX's libraries that differ from the Mac's copies are named.
build_id() { "${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/llvm-readelf" -n "$1" | sed -n 's/^ *Build ID: *//p'; }
# coreinfo_says <program's build id> [<libc.so.6's build id>]: what coreinfo -l prints for a core.
coreinfo_says() {
  printf '%s\n' "/tmp/qnx-mac-core:" "  0: load base: 0x0000002e428cc000" "        soname: PIE" \
    "          path: /tmp/qnx-mac-0123/prog" "      build id: (GNU) $1" \
    "  1: load base: 0x0000004989e8c000" "        soname: libc.so.6" "          path: /proc/boot/libc.so.6" \
    "      build id: (GNU) ${2:-$(build_id "$tmp/project/libthing.so.1")}" > "$tmp/coreinfo"
}
mkdir -p "$tmp/sysroot/target/qnx/aarch64le/lib"
cp "$tmp/project/libthing.so.1" "$tmp/sysroot/target/qnx/aarch64le/lib/libc.so.6"
printf 'core' > "$tmp/checked.core"
rm -f "$tmp/coreinfo-run"
coreinfo_says "$(build_id "$program")"
QNX_MAC_DEBUG_CORE_CHECK_FILE="$tmp/check" FAKE_GDB=exit:0 debug --core "$tmp/checked.core" "$program"
check "core, the binary that crashed: GDB runs" 0 "$status"
check "core, the binary that crashed: no warning" "" "$(grep warning "$tmp/err")"
check "core, the binary that crashed: recorded as a match" match "$(cat "$tmp/check")"
contains "core: coreinfo reads the core, read-only" ",\"dst=/tmp/qnx-mac-core\",readonly" "$tmp/coreinfo-run"
coreinfo_says 5b3306fe0000000000000000000000ff
QNX_MAC_DEBUG_CORE_CHECK_FILE="$tmp/check" FAKE_GDB=exit:0 debug --core "$tmp/checked.core" "$program"
check "core, another binary: refused with 126" 126 "$status"
contains "core, another binary: says which" "$program (build ID $(build_id "$program")) is not the binary that crashed (5b3306fe0000000000000000000000ff, /tmp/qnx-mac-0123/prog on QNX)" "$tmp/err"
contains "core, another binary: says how to go on" "add --force" "$tmp/err"
check "core, another binary: GDB doesn't run" "" "$(cat "$tmp/session.gdb" 2>/dev/null)"
check "core, another binary: recorded as a mismatch" mismatch "$(cat "$tmp/check")"
# A core that dumper -H wrote without the process's memory: writable segments with nothing in the
# file (here an ELF core with 2 MB of them, and one page written).
perl -e 'print pack("a4 C5 x7 v v V Q Q Q V v6", "\x7fELF", 2, 1, 1, 0, 0, 4, 183, 1, 0, 64, 0, 0, 64, 56, 2, 0, 0, 0),
  pack("V V Q6", 1, 6, 0x1000, 0x10000, 0, 0, 0x200000, 0x1000), pack("V V Q6", 1, 6, 0x1000, 0x400000, 0, 0x1000, 0x1000, 0x1000),
  "\0" x (0x2000 - 176)' > "$tmp/no-memory.core"
coreinfo_says "$(build_id "$program")"
FAKE_GDB=exit:0 debug --core "$tmp/no-memory.core" "$program"
check "core without its memory: GDB runs" 0 "$status"
contains "core without its memory: a warning" "warning: the core leaves out 2.0 MB of the process's memory: dumper writes only the stacks of a process using more than 128M (-H)" "$tmp/err"
coreinfo_says 5b3306fe0000000000000000000000ff
FAKE_GDB=exit:0 debug --force --core "$tmp/checked.core" "$program"
check "core, another binary, --force: GDB runs" 0 "$status"
contains "core, another binary, --force: a warning" "warning: $program (build ID" "$tmp/err"
FAKE_GDB=exit:0 debug --interpreter mi2 --force --core "$tmp/checked.core" "$program"
contains "core --interpreter: the warning on stderr" "is not the binary that crashed" "$tmp/err"
lacks "core --interpreter: nothing of it on stdout" "build ID" "$tmp/out"
coreinfo_says "$(build_id "$program")" 0000000000000000000000000000beef
FAKE_GDB=exit:0 debug --core "$tmp/checked.core" "$program"
check "core, a library that differs: GDB runs" 0 "$status"
contains "core, a library that differs: named" "warning: QNX's libc.so.6 in the core differ from the Mac's copies" "$tmp/err"
rm -f "$tmp/coreinfo"
QNX_MAC_DEBUG_CORE_CHECK_FILE="$tmp/check" FAKE_GDB=exit:0 debug --core "$tmp/checked.core" "$program"
check "core, coreinfo reads nothing: GDB runs" 0 "$status"
contains "core, coreinfo reads nothing: a warning" "couldn't check that $program is the binary that crashed" "$tmp/err"
check "core, coreinfo reads nothing: recorded as unknown" unknown "$(cat "$tmp/check")"
coreinfo_says "$(build_id "$program")"
debug --force "$program"
check "--force without --core: 126" 126 "$status"
contains "--force without --core: says so" "--force is for --core" "$tmp/err"
# qnx-gdb, as VS Code's core configuration runs it, takes a kept core's id, or latest, for --core,
# and opens the binary kept with it rather than the workspace's program; a core pulled from QNX,
# with no kept binary, opens with the workspace's program. The store is QNX_MAC_CORE_STORE's.
store="$tmp/core store"
export QNX_MAC_CORE_STORE="$store"
mkdir -p "$store/prog-20261112-100000-42/program" "$store/other-20261112-100001-7"
cp "$program" "$store/prog-20261112-100000-42/program/prog"
printf 'core' > "$store/prog-20261112-100000-42/core"
printf 'core' > "$store/other-20261112-100001-7/core"
printf '{"created_epoch":1,"name":"prog","program":"%s","program_copy":"%s","file_copies":[],"args":[]}\n' \
  "$program" "$store/prog-20261112-100000-42/program/prog" > "$store/prog-20261112-100000-42/info.json"
printf '{"created_epoch":2,"name":"other","program":null,"program_copy":null,"file_copies":[],"args":[]}\n' \
  > "$store/other-20261112-100001-7/info.json"
reset_logs
FAKE_GDB=exit:0 "$root/bin/qnx-gdb" --interpreter=mi --core prog-2026 "$tmp/project/crafted" </dev/null >"$tmp/out" 2>"$tmp/err"
check "qnx-gdb --core <id>: a session" 0 "$?"
contains "qnx-gdb --core <id>: the kept core" "core-file $store/prog-20261112-100000-42/core" "$tmp/session.gdb"
check "qnx-gdb --core <id>: the kept binary" "$store/prog-20261112-100000-42/program/prog" "$(tail -1 "$tmp/docker-run")"
# A file of the id's name in the current directory doesn't make it a path: a path has a slash.
reset_logs
(cd "$tmp/project" && : > prog-2026 && FAKE_GDB=exit:0 "$root/bin/qnx-gdb" --interpreter=mi --core prog-2026 "$tmp/project/crafted") \
  </dev/null >"$tmp/out" 2>"$tmp/err"
contains "qnx-gdb --core <id>, a file of that name here: still the kept core" "core-file $store/prog-20261112-100000-42/core" "$tmp/session.gdb"
rm -f "$tmp/project/prog-2026"
reset_logs
FAKE_GDB=exit:0 "$root/bin/qnx-gdb" --interpreter=mi --core latest "$program" </dev/null >"$tmp/out" 2>"$tmp/err"
check "qnx-gdb --core latest, pulled without a binary: a session" 0 "$?"
contains "qnx-gdb --core latest: the newest core" "core-file $store/other-20261112-100001-7/core" "$tmp/session.gdb"
check "qnx-gdb --core latest, pulled without a binary: the editor's program" "$program" "$(tail -1 "$tmp/docker-run")"
reset_logs
"$root/bin/qnx-gdb" --interpreter=mi --core nosuch "$program" </dev/null >"$tmp/out" 2>"$tmp/err"
check "qnx-gdb --core <unknown id>: 126" 126 "$?"
contains "qnx-gdb --core <unknown id>: says so" "no kept core file has the id nosuch" "$tmp/err"
rm -rf "$store" "$tmp/coreinfo" "$tmp/sysroot/target"
unset QNX_MAC_CORE_STORE

# --------------------------------------------------------------------------------- attach and core
FAKE_GDB=exit:0 debug --attach 12345 "$program"
contains "attach: GDB attaches" "attach 12345" "$tmp/session.gdb"
contains "attach: the hint at GDB's prompt" "source /opt/qnx-mac/gdb-hint.py" "$tmp/session.gdb"
lacks "attach: nothing is copied" "scp" "$tmp/ssh-log"
contains "attach: pdebug runs" "pdebug -f" "$tmp/ssh-log"
contains "attach: pdebug is stopped" "kill -KILL 777" "$tmp/hold-ended"
lacks "attach: the program isn't" "pidin" "$tmp/hold-ended"

printf 'core' > "$tmp/core file"
FAKE_GDB=exit:0 debug --core "$tmp/core file" "$program"
contains "core on the Mac: mounted" "\"dst=$tmp/core file\",readonly" "$run_args"
contains "core on the Mac: GDB loads it, a path with a space unquoted" "core-file $tmp/core file" "$tmp/session.gdb"
lacks "core on the Mac: no target" "target qnx" "$tmp/session.gdb"
lacks "core on the Mac: no connection check" "quit 126" "$tmp/session.gdb"
lacks "core on the Mac: no hint, nothing resumes" "gdb-hint.py" "$tmp/session.gdb"
lacks "core on the Mac: no key in the container" "id_ed25519" "$run_args"
lacks "core on the Mac: no pdebug" "pdebug" "$tmp/ssh-log"
FAKE_GDB=exit:0 debug --core /data/var/dumper/prog.core "$program"
contains "core on QNX: read from the VM" "ssh cat '/data/var/dumper/prog.core'" "$tmp/ssh-log"
contains "core on QNX: GDB loads the copy" "/session/core" "$tmp/session.gdb"
FAKE_CORE=missing FAKE_GDB=exit:0 debug --core /data/x "$program"
check "core on QNX, missing: 126" 126 "$status"
contains "core on QNX, missing: says so" "couldn't copy the core file" "$tmp/err"
debug --core relative "$program"
contains "core nowhere: says so" "core file not found" "$tmp/err"
# A path on QNX reaches its shell quoted: a space or a ; is part of the name.
FAKE_GDB=exit:0 debug --core "/data/var/dumper/my core" "$program"
contains "core on QNX, a space in its path: quoted" "ssh cat '/data/var/dumper/my core'" "$tmp/ssh-log"
FAKE_GDB=exit:0 debug --core "/data/var/dumper/t.core;touch /data/pwned" "$program"
contains "core on QNX, a ; in its path: quoted" "ssh cat '/data/var/dumper/t.core;touch /data/pwned'" "$tmp/ssh-log"
FAKE_GDB=exit:0 debug --core "/data/var/dumper/it's.core" "$program"
contains "core on QNX, a ' in its path: quoted" "ssh cat '/data/var/dumper/it'\\''s.core'" "$tmp/ssh-log"

# A control character, such as a newline, would end a GDB command and start another, which ran in
# the container (the audit's): refused, with 126, before anything starts.
nl=$'\n'
injected="${nl}shell echo INJECTED #"
mkdir -p "$tmp/inj${injected}"
cp "$tmp/project/libthing.so.1" "$tmp/inj${injected}/libthing.so.1"
cp "$program" "$tmp/inj${injected}/prog"
printf 'core' > "$tmp/core${injected}"
refused() {  # Usage: refused <name> <qnx-mac debug argument...>
  local name="$1"
  shift
  FAKE_GDB=exit:0 debug "$@"
  check "$name: 126" 126 "$status"
  contains "$name: says so" "has a control character in it" "$tmp/err"
  check "$name: nothing started" "" "$(cat "$tmp/ssh-log" "$tmp/docker-run" 2>/dev/null)"
}
refused "a newline in an argument" "$program" "x${injected}"
refused "a carriage return in an argument" "$program" "a$(printf '\r')b"
refused "a newline in a --file path" --file "$tmp/inj${injected}/libthing.so.1" "$program"
refused "a newline in a --core path on the Mac" --core "$tmp/core${injected}" "$program"
refused "a newline in a --core path on QNX" --core "/data/x${injected}" "$program"
refused "a newline in the program's path" "$tmp/inj${injected}/prog"
(cd "$tmp/inj${injected}" && FAKE_GDB=exit:0 "$root/bin/qnx-mac" debug prog </dev/null >"$tmp/out" 2>"$tmp/err")
check "a relative path from a directory with a newline: 126" 126 "$?"
contains "a relative path from a directory with a newline: says so" "has a control character in it" "$tmp/err"
FAKE_GDB=exit:0 debug "$program" "a${tab:=$'\t'}b"
check "a tab in an argument: allowed, as qnx-mac run passes it" 0 "$status"

# Arguments GDB's QNX target can't pass as they are: an empty one, which drops it and every one
# after it, and one that starts with <, > or 2>, which it takes for a redirection, quoted or not.
for bad in "" "<in" ">out" "2>err" ">>log" "2>&1" "<"; do
  FAKE_GDB=exit:0 debug "$program" first "$bad" last
  check "the argument [$bad]: 126" 126 "$status"
  contains "the argument [$bad]: says why" "qnx-mac run can" "$tmp/err"
  check "the argument [$bad]: nothing started" "" "$(cat "$tmp/ssh-log" "$tmp/docker-run" 2>/dev/null)"
done
# Everything else reaches GDB quoted, \ and " escaped; real QNX checks that they arrive as with run.
# shellcheck disable=SC2016  # a $ that must reach the program as it is
FAKE_GDB=exit:0 debug "$program" 'say "hi"' 'c\d' 'x<y' '1>x' ' <c' '2' "it's" '$HOME'
check "other arguments: accepted" 0 "$status"
contains "other arguments: quoted for GDB, with \" and \\ escaped" \
  "set args \"say \\\"hi\\\"\" \"c\\\\d\" \"x<y\" \"1>x\" \" <c\" \"2\" \"it's\" \"\$HOME\"" "$tmp/session.gdb"
"$root/bin/qnx-mac" vm stop >/dev/null 2>&1
FAKE_GDB=exit:0 debug --core "$tmp/core file" "$program"
check "a core on the Mac needs no VM" 0 "$status"
debug --core /data/x "$program"
contains "a core on QNX needs the VM: names vm start" "qnx-mac vm start" "$tmp/err"
vm_start

# --------------------------------------------------------------------------- signals and teardown
session_status() {  # Starts a session in the background that waits forever; leaves its pid in $session.
  reset_logs
  # A background process ignores SIGINT unless it is put back, as a foreground one in a terminal gets.
  # SIGHUP and SIGTERM too, in case this test was started with them ignored (nohup, some runners): bash
  # can't trap a signal ignored when it started, and the session would never end.
  FAKE_GDB=hang perl -e '$SIG{$_} = "DEFAULT" for qw(INT HUP TERM); exec @ARGV' "$root/bin/qnx-mac" debug "$@" </dev/null >"$tmp/out" 2>"$tmp/err" &
  session=$!
  # Long enough for a Mac busy with other work, such as another copy of this test.
  for _ in $(seq 1 600); do
    [[ -e "$tmp/docker-run" ]] && break
    sleep 0.05
  done
  sleep 0.2
}
# Waits for the session, at most 60 seconds, and then kills it: a session that didn't end fails the
# test rather than hang it. Leaves its exit status in $session_exit.
wait_session() {  # Usage: wait_session <name>
  local i
  for ((i = 0; i < 600; i++)); do
    kill -0 "$session" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$session" 2>/dev/null; then
    echo "FAIL: $1: the session didn't end within 60 seconds"
    failures=$((failures + 1))
    kill -KILL "$session" 2>/dev/null
  fi
  wait "$session"
  session_exit=$?
}
for sig in TERM:143 HUP:129 INT:130; do
  name="${sig%:*}" expected="${sig#*:}"
  session_status "$program"
  kill "-$name" "$session"
  wait_session "SIG$name"
  check "SIG$name: exit status" "$expected" "$session_exit"
  check "SIG$name: the container is killed" 1 "$(find "$tmp" -maxdepth 1 -name 'killed-*' | wc -l | tr -d ' ')"
  contains "SIG$name: QNX cleans up" "rm -rf '/tmp/qnx-mac-" "$tmp/hold-ended"
  session_was_torn_down "SIG$name"
done

# With --interpreter, SIGINT asks GDB to stop the program, and the session goes on.
session_status --interpreter mi2 "$program"
# Standard input is /dev/null here: its end-of-file already interrupted GDB once.
sleep 0.2
before="$(grep -c '^signal INT qnx-mac-debug' "$tmp/docker-signals")"
kill -INT "$session"
sleep 0.4
check "--interpreter: SIGINT is passed to GDB" $((before + 1)) "$(grep -c '^signal INT qnx-mac-debug' "$tmp/docker-signals")"
check "--interpreter: the session goes on" running "$(kill -0 "$session" 2>/dev/null && echo running || echo stopped)"
kill -TERM "$session"
wait_session "--interpreter SIGTERM"
check "--interpreter: SIGTERM still ends it" 143 "$session_exit"
session_was_torn_down "--interpreter SIGTERM"

# Killed outright: the watchdog stops the Mac side, and QNX is told by the pipe.
session_status "$program"
kill -9 "$session"
wait "$session" 2>/dev/null
for _ in $(seq 1 200); do
  [[ -e "$tmp/hold-ended" ]] && [[ "$(find "$tmp" -maxdepth 1 -name 'killed-*' | wc -l | tr -d ' ')" == 1 ]] && break
  sleep 0.1
done
check "kill -9: the container is killed" 1 "$(find "$tmp" -maxdepth 1 -name 'killed-*' | wc -l | tr -d ' ')"
contains "kill -9: QNX cleans up" "rm -rf '/tmp/qnx-mac-" "$tmp/hold-ended"
session_was_torn_down "kill -9"

# Killed outright with its whole process group, the watchdog included: nothing on the Mac can clean up
# then, so the next session removes the directory that is left, and the container if it is still there.
reset_logs
FAKE_GDB=hang perl -e 'setpgrp(0, 0); exec @ARGV' "$root/bin/qnx-mac" debug "$program" </dev/null >/dev/null 2>&1 &
group=$!
for _ in $(seq 1 600); do [[ -e "$tmp/docker-run" ]] && break; sleep 0.05; done
sleep 0.3
left="$(find "$home/vm/persistent" -maxdepth 1 -name 'debug.*')"
left_container="$(sed -n '/^--name$/{n;p;}' "$tmp/docker-run")"
kill -9 -- "-$group"
wait "$group" 2>/dev/null
sleep 0.5
check "group kill -9: its directory is left" yes "$([[ -n "$left" && -d "$left" ]] && echo yes || echo no)"
# Others: one whose qnx-mac is still running, and ones that have no owner yet, one new and one old.
mkdir -p "$home/vm/persistent/debug.live" "$home/vm/persistent/debug.new" "$home/vm/persistent/debug.old"
printf '%s %s\n' "$$" "$(LC_ALL=C ps -p $$ -o lstart=)" > "$home/vm/persistent/debug.live/owner"
touch -t 202001010000 "$home/vm/persistent/debug.old"
FAKE_GDB=exit:0 debug "$program"
check "the next session removes it" no "$([[ -d "$left" ]] && echo yes || echo no)"
contains "the next session kills its container" "docker kill $left_container" "$tmp/docker-calls"
check "a running session's directory stays" yes "$([[ -d "$home/vm/persistent/debug.live" ]] && echo yes || echo no)"
check "a directory just made, with no owner yet, stays" yes "$([[ -d "$home/vm/persistent/debug.new" ]] && echo yes || echo no)"
check "an old one with no owner goes" no "$([[ -d "$home/vm/persistent/debug.old" ]] && echo yes || echo no)"
rm -rf "$home/vm/persistent/debug.live" "$home/vm/persistent/debug.new"

# stdout closes as soon as GDB exits, with nothing holding it open: an editor reads to end-of-file.
reset_logs
start=$SECONDS
FAKE_GDB=stdin "$root/bin/qnx-mac" debug --interpreter mi2 "$program" </dev/null | cat >/dev/null
check "stdout closes when GDB exits" yes "$([[ $((SECONDS - start)) -lt 5 ]] && echo yes || echo no)"

# GDB detaches from a program it started as the session ends, rather than kill it: with MI, qnx-mac
# kills a program GDB started (the editor's -exec-run), before -gdb-exit or the end of GDB's input, and
# leaves an attached process, a core and DAP's sessions to GDB.
end_session_with() {  # Usage: end_session_with <editor's input> <debug option...>: GDB's input, joined by |
  local input="$1"
  shift
  rm -f "$tmp/gdb-read"
  printf '%s' "$input" | FAKE_GDB=record "$root/bin/qnx-mac" debug "$@" >/dev/null 2>&1
  tr '\n' '|' < "$tmp/gdb-read" 2>/dev/null
}
check "a program GDB started: killed before -gdb-exit" "1-exec-run|${own}6kill|5-gdb-exit|" \
  "$(end_session_with $'1-exec-run\n5-gdb-exit\n' --interpreter mi2 "$program")"
check "a program GDB started: killed at the end of the editor's input" "1-exec-run|2-break-list|${own}6kill|" \
  "$(end_session_with $'1-exec-run\n2-break-list\n' --interpreter mi2 "$program")"
check "a program GDB started: killed once" "1-exec-run|${own}6kill|5-gdb-exit|6-gdb-exit|" \
  "$(end_session_with $'1-exec-run\n5-gdb-exit\n6-gdb-exit\n' --interpreter mi2 "$program")"
check "no program started: nothing to kill" "1-break-list|5-gdb-exit|" \
  "$(end_session_with $'1-break-list\n5-gdb-exit\n' --interpreter mi2 "$program")"
check "a process attached in a launch session: left to GDB" "1-target-attach 4321|5-gdb-exit|" \
  "$(end_session_with $'1-target-attach 4321\n5-gdb-exit\n' --interpreter mi2 "$program")"
check "an attached process: left to GDB, which detaches" "5-gdb-exit|" \
  "$(end_session_with $'5-gdb-exit\n' --interpreter mi2 --attach 12345 "$program")"
check "an attached process that the editor then starts again: killed" "1-exec-run|${own}6kill|5-gdb-exit|" \
  "$(end_session_with $'1-exec-run\n5-gdb-exit\n' --interpreter mi2 --attach 12345 "$program")"
check "a core file: nothing to kill" "5-gdb-exit|" \
  "$(end_session_with $'5-gdb-exit\n' --interpreter mi2 --core "$tmp/core file" "$program")"
dap_exit='{"seq":1,"command":"terminate"}'
dap_exit="$(printf 'Content-Length: %d\r\n\r\n%s' "${#dap_exit}" "$dap_exit")"
check "DAP: left to GDB" "$dap_exit" \
  "$(printf '%s' "$dap_exit" | { FAKE_GDB=record "$root/bin/qnx-mac" debug --interpreter dap "$program" >/dev/null 2>&1; cat "$tmp/gdb-read"; })"

# Two sessions at once have their own resources.
reset_logs
FAKE_GDB=hang "$root/bin/qnx-mac" debug "$program" </dev/null >/dev/null 2>/dev/null &
one=$!
FAKE_GDB=hang "$root/bin/qnx-mac" debug "$program" </dev/null >/dev/null 2>/dev/null &
two=$!
# Both are up when both containers have started, after both holds on QNX.
for _ in $(seq 1 600); do [[ "$(grep -c '^docker run.*--name qnx-mac-debug-' "$tmp/docker-calls")" == 2 ]] && break; sleep 0.05; done
check "two sessions: different containers" 2 "$(grep -o 'docker run.*--name qnx-mac-debug-[0-9a-f-]*' "$tmp/docker-calls" | grep -o 'qnx-mac-debug-[0-9a-f-]*' | sort -u | wc -l | tr -d ' ')"
check "two sessions: different directories" 2 "$(sed -n 's/^scp .* -> root@127.0.0.1:\(.*\)$/\1/p' "$tmp/ssh-log" | sort -u | wc -l | tr -d ' ')"
kill -TERM "$one" "$two"
wait "$one" "$two" 2>/dev/null

"$root/bin/qnx-mac" vm stop >/dev/null 2>&1

# --------------------------------------------------------------------- which sources get mounted
sources="$root/libexec/qnx-mac/debug-sources.pl"
tab=$'\t'
fh="$tmp/fakehome"
# The program in $fh/work/app, run from $tmp/cwd.
plan() { printf '%s\n' "$@" | perl "$sources" "$fh" "$fh/work/app" "$tmp/cwd" "$tmp/sysroot"; }
mkdir -p "$fh/work/app/src" "$fh/work/app/lib/deep" "$fh/work/app/.hidden" "$fh/other/lib" "$fh/.ssh" \
  "$fh/Library/Keychains" "$fh/Documents" "$tmp/cwd/src" "$tmp/sysroot/usr/include"
touch "$fh/top.c" "$fh/work/app/main.c" "$fh/work/app/src/a.c" "$fh/work/app/lib/deep/b.c" "$fh/work/app/.hidden/h.c" \
  "$fh/other/lib/x.c" "$fh/other/lib/y.c" "$fh/.ssh/known_hosts" "$fh/Library/Keychains/login.keychain-db" \
  "$fh/Documents/d.c" "$tmp/cwd/src/c.c" "$tmp/sysroot/usr/include/c.h"
check "a source in the program's directory: that directory is mounted, and only once" "$fh/work/app" "$(plan "$fh/work/app/src/a.c" "$fh/work/app/src/a.c")"
check "a directory inside another adds nothing" "$fh/work/app" "$(plan "$fh/work/app/src/a.c" "$fh/work/app/main.c")"
# The deepest directory that holds a root's sources, never above the root, and for the program's
# directory's root (when it is the root, the program's directory is what is mounted).
check "a source in the current directory: the deepest directory that holds its sources" "$tmp/cwd/src" "$(plan "$tmp/cwd/src/c.c")"
check "sources in both: one for each" "$(printf '%s\n' "$tmp/cwd/src" "$fh/work/app")" "$(plan "$tmp/cwd/src/c.c" "$fh/work/app/lib/deep/b.c")"
# The program's directory's parent too, when the program's directory is inside the current one: a
# rebuild that removes the program's directory then replaces a directory inside the mount, not the
# mount itself.
mkdir -p "$fh/work/app/build"
touch "$fh/work/app/build/gen.c"
check "the program's directory inside the current directory: the current directory" "$fh/work/app" \
  "$(printf '%s\n' "$fh/work/app/build/gen.c" "$fh/work/app/src/a.c" | perl "$sources" "$fh" "$fh/work/app/build" "$fh/work/app")"
check "the current directory inside the program's: the program's" "$fh/work/app" \
  "$(printf '%s\n' "$fh/work/app/src/a.c" | perl "$sources" "$fh" "$fh/work/app" "$fh/work/app/src")"
# A volume is never mounted whole, as the home directory isn't: the Mac's own disk in /Volumes, a link
# to /, stands for one.
# A file reached through it stands for the volume's files.
volume=""
for v in /Volumes/*; do [[ -L "$v" && "$(readlink "$v")" == / ]] && volume="$v" && break; done
if [[ -n "$volume" && -f "$volume$tmp/cwd/src/c.c" ]]; then
  check "the current directory a volume: only the program's directory" "$volume$tmp/cwd/src" \
    "$(printf '%s\n' "$volume$tmp/cwd/src/c.c" | perl "$sources" "$fh" "$volume$tmp/cwd/src" "$volume")"
  check "a volume as both: its sources one at a time, copied from their real paths" "$tmp/cwd/src/c.c$tab$volume$tmp/cwd/src/c.c" \
    "$(printf '%s\n' "$volume$tmp/cwd/src/c.c" | perl "$sources" "$fh" "$volume" "$volume")"
  # The home directory through the volume (cd "/Volumes/Macintosh HD/Users/me"): by its real path, the
  # home directory, so not a root, and its private directories are its own.
  check "the home directory through a volume isn't a root" "$fh/Documents/d.c$tab$volume$fh/Documents/d.c" \
    "$(printf '%s\n' "$volume$fh/Documents/d.c" | perl "$sources" "$fh" "$volume$fh" "$volume$fh")"
  check "nothing in ~/.ssh or ~/Library through a volume" "" \
    "$(plan "$volume$fh/.ssh/known_hosts" "$volume$fh/Library/Keychains/login.keychain-db")"
else
  echo "skipped: a volume as the current directory, and the home directory through one (no link to / in /Volumes)"
fi
# The Mac's data volume, which holds the home directory, under its own name.
data="/System/Volumes/Data"
if [[ -f "$data$tmp/cwd/src/c.c" ]]; then
  check "the data volume isn't a root" "$data$tmp/cwd/src/c.c" \
    "$(printf '%s\n' "$data$tmp/cwd/src/c.c" | perl "$sources" "$fh" "$data" "$data")"
  check "the home directory through the data volume isn't a root" "$data$fh/Documents/d.c" \
    "$(printf '%s\n' "$data$fh/Documents/d.c" | perl "$sources" "$fh" "$data$fh" "$data$fh")"
  check "nothing in ~/.ssh or ~/Library through the data volume" "" \
    "$(plan "$data$fh/.ssh/known_hosts" "$data$fh/Library/Keychains/login.keychain-db")"
else
  echo "skipped: the home directory through $data (no such path to the test's files)"
fi
check "sources elsewhere are mounted one file at a time" "$(printf '%s\n' "$fh/other/lib/x.c" "$fh/other/lib/y.c")" \
  "$(plan "$fh/other/lib/x.c" "$fh/other/lib/y.c")"
check "a source in the home directory is mounted as a file" "$fh/top.c" "$(plan "$fh/top.c")"
check "nothing in a dot-directory of the home directory" "" "$(plan "$fh/.ssh/known_hosts")"
check "nothing in a dot-directory, even in the project" "" "$(plan "$fh/work/app/.hidden/h.c")"
check "nothing in ~/Library" "" "$(plan "$fh/Library/Keychains/login.keychain-db")"
mkdir -p "$fh/work/.worktrees/app/src" "$fh/work/.worktrees/other" "$fh/.local/app/src"
touch "$fh/work/.worktrees/app/src/w.c" "$fh/work/.worktrees/other/o.c" "$fh/.local/app/src/l.c"
check "a project inside a dot-directory, such as a git worktree, has its sources mounted" "$fh/work/.worktrees/app" \
  "$(printf '%s\n' "$fh/work/.worktrees/app/src/w.c" | perl "$sources" "$fh" "$fh/work/.worktrees/app" "$tmp/cwd")"
check "but nothing in a dot-directory outside it" "" \
  "$(printf '%s\n' "$fh/work/.worktrees/other/o.c" | perl "$sources" "$fh" "$fh/work/.worktrees/app" "$tmp/cwd")"
check "a project in one of the home directory's dot-directories has nothing mounted" "" \
  "$(printf '%s\n' "$fh/.local/app/src/l.c" | perl "$sources" "$fh" "$fh/.local/app" "$fh/.local/app")"
check "nothing in ~/library, the same directory on APFS" "" "$(plan "$fh/library/Keychains/login.keychain-db")"
check "nothing in ~//Library" "" "$(plan "$fh//Library/Keychains/login.keychain-db" "$fh/Documents/..//Library/Keychains/login.keychain-db")"
# By the real path, with symbolic links followed (the audit's): a source outside the project that is a
# link to a file in ~/.ssh, or that is reached through a link to ~/.ssh, and a link to the home
# directory as the current directory.
ln -s "$fh/.ssh/known_hosts" "$fh/other/k.c"
check "a source that is a link into ~/.ssh is skipped" "" "$(plan "$fh/other/k.c")"
# ~/Library has no dot, so only its real path keeps out a link into it from outside the project: a
# file link to the keychain, and a source reached through a link to ~/Library.
ln -s "$fh/Library/Keychains/login.keychain-db" "$fh/other/kc.c"
ln -s "$fh/Library" "$fh/other/libl"
check "a source that is a link into ~/Library is skipped" "" "$(plan "$fh/other/kc.c")"
check "nothing through a link to ~/Library" "" "$(plan "$fh/other/libl/Keychains/login.keychain-db")"
# Outside the home directory too, a dot-directory by its real path: a file link into one, and a source
# reached through a link to one.
mkdir -p "$tmp/dots/.secret" "$tmp/el"
touch "$tmp/dots/.secret/s.c"
ln -s "$tmp/dots/.secret/s.c" "$tmp/el/sec.c"
ln -s "$tmp/dots/.secret" "$tmp/el/secdir"
check "a source that is a link into a dot-directory is skipped" "" "$(plan "$tmp/el/sec.c")"
check "nothing through a link to a dot-directory" "" "$(plan "$tmp/el/secdir/s.c")"
ln -s "$fh" "$tmp/home-link"
check "a link to the home directory isn't a root" "$fh/Documents/d.c$tab$tmp/home-link/Documents/d.c" \
  "$(printf '%s\n' "$tmp/home-link/Documents/d.c" | perl "$sources" "$fh" "$tmp/home-link" "$tmp/home-link")"
ln -s "$fh/.ssh" "$tmp/keys"
check "nothing through a link to ~/.ssh" "" "$(plan "$tmp/keys/known_hosts")"
check "a path with .. that leads into ~/.ssh is skipped" "" "$(plan "$fh/work/app/../../.ssh/known_hosts" "$fh/work/app/./../../.ssh/known_hosts")"
check "a path with .. counts as the path it leads to" "$fh/work/app" "$(plan "$fh/work/app/src/../src/a.c")"
check "a path with .. and ., as #include \"../x.h\" gives" "$fh/work/app" "$(plan "$fh/work/app/src/./../lib/deep/b.c")"
mkdir -p "$fh/work/app/build"
check "an out-of-tree build's ../src: the file, alone, outside the build directory" "$fh/work/app/src/a.c" \
  "$(printf '%s\n' "$fh/work/app/build/../src/a.c" | perl "$sources" "$fh" "$fh/work/app/build" "$fh/work/app/build")"
check "a path with .. out of the project: a file alone" "$fh/other/lib/x.c" "$(plan "$fh/work/app/../../other/lib/x.c")"
# Through a symbolic link, .. on the Mac is the link's target's parent, not the parent in the text.
ln -s "$fh/other/lib" "$fh/work/app/ln"
touch "$fh/work/app/lib/x.c"
check "a path with .. after a symbolic link, that names another file in its text, is skipped" "" "$(plan "$fh/work/app/ln/../lib/x.c")"
check "a missing path with .. is skipped" "" "$(plan "$fh/work/app/src/../nothing/a.c" "$fh/work/app/nothing/../src/a.c")"
check "the home directory as the current directory mounts no directory" "$fh/Documents/d.c" \
  "$(printf '%s\n' "$fh/Documents/d.c" | perl "$sources" "$fh" "$fh" "$fh")"
# HOME empty (or unset: qnx-mac passes it empty): the user database's home directory, which a module
# loaded first stands in for here (getpwuid giving the fake home, or nothing at all).
mkdir -p "$tmp/pw"
cat > "$tmp/pw/FakePw.pm" <<'PERL'
package FakePw;
BEGIN { *CORE::GLOBAL::getpwuid = sub { return $ENV{FAKE_PW_HOME} eq '' ? () : ('me', 'x', $<, 20, '', '', 'Me', $ENV{FAKE_PW_HOME}, '/bin/zsh') } }
1;
PERL
check "HOME empty: the user database's home directory isn't a root" "$fh/Documents/d.c" \
  "$(printf '%s\n' "$fh/Documents/d.c" "$fh/Library/Keychains/login.keychain-db" "$fh/.ssh/known_hosts" |
    FAKE_PW_HOME="$fh" perl -I"$tmp/pw" -MFakePw "$sources" "" "$fh" "$fh")"
check "HOME relative: the same" "$fh/Documents/d.c" \
  "$(printf '%s\n' "$fh/Documents/d.c" "$fh/Library/Keychains/login.keychain-db" |
    FAKE_PW_HOME="$fh" perl -I"$tmp/pw" -MFakePw "$sources" "home" "$fh" "$fh")"
check "HOME empty and no home directory in the user database: nothing" "" \
  "$(printf '%s\n' "$fh/Documents/d.c" | FAKE_PW_HOME="" perl -I"$tmp/pw" -MFakePw "$sources" "" "$fh" "$fh" 2>"$tmp/err")"
contains "HOME empty and no home directory in the user database: says why" \
  "qnx-mac: warning: HOME is empty and the user database gives no home directory, so no source file is mounted for GDB" "$tmp/err"
# A wide current directory, as ~/Documents is, with other projects in it: only the project is mounted,
# the deepest directory that holds the sources and the program's directory's parent.
mkdir -p "$fh/Documents/proj/src" "$fh/Documents/proj/build/gen" "$fh/Documents/other-project"
touch "$fh/Documents/proj/src/a.c" "$fh/Documents/proj/build/gen/g.c" "$fh/Documents/other-project/secret.c"
check "a wide current directory: only the project" "$fh/Documents/proj" \
  "$(printf '%s\n' "$fh/Documents/proj/src/a.c" | perl "$sources" "$fh" "$fh/Documents/proj/build" "$fh/Documents")"
check "a wide current directory, sources in the build directory too: only the project" "$fh/Documents/proj" \
  "$(printf '%s\n' "$fh/Documents/proj/src/a.c" "$fh/Documents/proj/build/gen/g.c" |
    perl "$sources" "$fh" "$fh/Documents/proj/build" "$fh/Documents")"
# The program at the project's top, run from the folder above: that folder is the program's
# directory's parent, unless the program's directory holds .git (README says so).
mkdir -p "$fh/Documents/top/src"
touch "$fh/Documents/top/src/a.c"
check "the program at the project's top, run from above: the folder above" "$fh/Documents" \
  "$(printf '%s\n' "$fh/Documents/top/src/a.c" | perl "$sources" "$fh" "$fh/Documents/top" "$fh/Documents")"
mkdir "$fh/Documents/top/.git"
check "the program at the top of a git checkout, run from above: only its sources" "$fh/Documents/top/src" \
  "$(printf '%s\n' "$fh/Documents/top/src/a.c" | perl "$sources" "$fh" "$fh/Documents/top" "$fh/Documents")"
# Other marks of a project's top do the same, but not a Makefile, which CMake writes into build/: a
# program built there, with a source generated beside it, still has build/'s parent mounted.
for mark in CMakeLists.txt Cargo.toml meson.build .hg; do
  mkdir -p "$fh/Documents/top-$mark/src"
  touch "$fh/Documents/top-$mark/src/a.c" "$fh/Documents/top-$mark/$mark"
  check "the program at the top of a project with $mark, run from above: only its sources" "$fh/Documents/top-$mark/src" \
    "$(printf '%s\n' "$fh/Documents/top-$mark/src/a.c" | perl "$sources" "$fh" "$fh/Documents/top-$mark" "$fh/Documents")"
done
mkdir -p "$fh/Documents/top-make/src"
touch "$fh/Documents/top-make/src/a.c" "$fh/Documents/top-make/Makefile"
check "a Makefile isn't a mark of a project's top: the folder above" "$fh/Documents" \
  "$(printf '%s\n' "$fh/Documents/top-make/src/a.c" | perl "$sources" "$fh" "$fh/Documents/top-make" "$fh/Documents")"
mkdir -p "$fh/Documents/cm/src" "$fh/Documents/cm/build"
touch "$fh/Documents/cm/CMakeLists.txt" "$fh/Documents/cm/src/a.c" "$fh/Documents/cm/build/Makefile" \
  "$fh/Documents/cm/build/CMakeCache.txt" "$fh/Documents/cm/build/gen.c"
check "a CMake build directory, with its Makefile and a generated source: the project, not build/" "$fh/Documents/cm" \
  "$(printf '%s\n' "$fh/Documents/cm/build/gen.c" | perl "$sources" "$fh" "$fh/Documents/cm/build" "$fh/Documents/cm")"
# Sources only in the build directory, the program in a directory of it: the build directory, which
# rm -rf build replaces (README says so).
mkdir -p "$fh/Documents/proj/build/bin"
check "generated sources only: the build directory, above the program's" "$fh/Documents/proj/build" \
  "$(printf '%s\n' "$fh/Documents/proj/build/gen/g.c" | perl "$sources" "$fh" "$fh/Documents/proj/build/bin" "$fh/Documents/proj")"
# $TMPDIR itself holds every program's temporary files, and /Users/Shared every user's: never a root,
# by the variable or by their pattern. With a home directory elsewhere, as it is on a Mac: the test's
# is in $TMPDIR, an ancestor of a home directory isn't a root anyway.
tmpdir="$(dirname "$tmp")"
mkdir -p "$tmp/t/src"
touch "$tmp/t/src/t.c"
check "\$TMPDIR isn't a root" "$tmp/t/src/t.c" \
  "$(printf '%s\n' "$tmp/t/src/t.c" | TMPDIR="$tmpdir/" perl "$sources" /Users/nobody-fake "$tmpdir" "$tmpdir")"
check "\$TMPDIR isn't a root, by its pattern" "$tmp/t/src/t.c" \
  "$(printf '%s\n' "$tmp/t/src/t.c" | env -u TMPDIR perl "$sources" /Users/nobody-fake "$tmpdir" "$tmpdir")"
check "\$TMPDIR isn't a root, named without /private" "$tmp/t/src/t.c$tab${tmp#/private}/t/src/t.c" \
  "$(printf '%s\n' "${tmp#/private}/t/src/t.c" | env -u TMPDIR perl "$sources" /Users/nobody-fake "${tmpdir#/private}" "${tmpdir#/private}")"
check "but a directory in it is" "$tmp/t" \
  "$(printf '%s\n' "$tmp/t/src/t.c" | TMPDIR="$tmpdir/" perl "$sources" /Users/nobody-fake "$tmp/t" "$tmp/t")"
# A TMPDIR of the user's own, outside /var/folders, which no pattern names: by the variable.
mkdir -p "$tmp/mytmp"
touch "$tmp/mytmp/m.c"
check "a TMPDIR outside /var/folders isn't a root" "$tmp/mytmp/m.c" \
  "$(printf '%s\n' "$tmp/mytmp/m.c" | TMPDIR="$tmp/mytmp" perl "$sources" /Users/nobody-fake "$tmp/mytmp" "$tmp/mytmp")"
# A current directory that is a link to $TMPDIR, or to /Users/Shared: by its real path. The program's
# directory, inside the link, is a root of its own, mounted whole; its parent, the link, is what the
# current directory would mount.
ln -s "$tmpdir" "$tmp/tdlink"
check "a link to \$TMPDIR isn't a root" "$tmp/tdlink/$(basename "$tmp")" \
  "$(printf '%s\n' "$tmp/tdlink/$(basename "$tmp")/t/src/t.c" |
    TMPDIR="$tmpdir/" perl "$sources" /Users/nobody-fake "$tmp/tdlink/$(basename "$tmp")" "$tmp/tdlink")"
check "a link to \$TMPDIR isn't a root, by its pattern" "$tmp/tdlink/$(basename "$tmp")" \
  "$(printf '%s\n' "$tmp/tdlink/$(basename "$tmp")/t/src/t.c" |
    env -u TMPDIR perl "$sources" /Users/nobody-fake "$tmp/tdlink/$(basename "$tmp")" "$tmp/tdlink")"
if [[ -f /Users/Shared/.localized ]]; then
  check "/Users/Shared isn't a root" /Users/Shared/.localized \
    "$(printf '%s\n' /Users/Shared/.localized | perl "$sources" "$fh" /Users/Shared /Users/Shared)"
  check "/Users isn't a root, even when the home directory is elsewhere" /Users/Shared/.localized \
    "$(printf '%s\n' /Users/Shared/.localized | perl "$sources" "$fh" /Users/Shared /Users)"
  ln -s /Users/Shared "$tmp/shl"
  check "a link to /Users/Shared isn't a root" "/Users/Shared/.localized$tab$tmp/shl/.localized" \
    "$(printf '%s\n' "$tmp/shl/.localized" | perl "$sources" "$fh" "$tmp/shl" "$tmp/shl")"
else
  echo "skipped: /Users/Shared as a root (no /Users/Shared/.localized)"
fi
# The same directories through the data volume, which neither the text nor the real path gives as
# them: by identity. $TMPDIR (by the variable, and as the third directory below /var/folders), /private
# and /Users/Shared; and a whole disk, the one that holds the tests' checkout, if that is in /Volumes.
if [[ -f "$data$tmp/t/src/t.c" ]]; then
  check "\$TMPDIR through the data volume isn't a root" "$data$tmp" \
    "$(printf '%s\n' "$data$tmp/t/src/t.c" | TMPDIR="$tmpdir/" perl "$sources" /Users/nobody-fake "$data$tmp" "$data$tmpdir")"
  check "\$TMPDIR through the data volume isn't a root, below /var/folders" "$data$tmp" \
    "$(printf '%s\n' "$data$tmp/t/src/t.c" | env -u TMPDIR perl "$sources" /Users/nobody-fake "$data$tmp" "$data$tmpdir")"
  if [[ "$tmp" == /private/* && -f /private/etc/hosts ]]; then
    check "/private through the data volume isn't a root" "$(printf '%s\n' "$data/private/etc/hosts" "$data$tmp/t/src/t.c")" \
      "$(printf '%s\n' "$data/private/etc/hosts" "$data$tmp/t/src/t.c" | perl "$sources" /Users/nobody-fake "$data/private" "$data/private")"
  fi
  if [[ -f /Users/Shared/.localized ]]; then
    check "/Users/Shared through the data volume isn't a root" "$data/Users/Shared/.localized" \
      "$(printf '%s\n' "$data/Users/Shared/.localized" | perl "$sources" "$fh" "$data/Users/Shared" "$data/Users/Shared")"
  fi
  if [[ "$root" =~ ^(/Volumes/[^/]+)/([^/]+)/ && -f "$data$root/README.md" ]]; then
    disk="${BASH_REMATCH[1]}" below="${BASH_REMATCH[2]}"
    check "a whole disk through the data volume isn't a root" "$data$disk/$below" \
      "$(printf '%s\n' "$data$root/README.md" | perl "$sources" /Users/nobody-fake "$data$disk/$below" "$data$disk")"
  else
    echo "skipped: a whole disk through the data volume (the checkout isn't on a disk in /Volumes)"
  fi
else
  echo "skipped: \$TMPDIR, /private, /Users/Shared and a disk through $data (no such path to the test's files)"
fi
# A source reached through a symbolic link to a directory outside the project (vendor -> elsewhere):
# the container sees the link, not what it leads to, so the file is mounted alone at its path, and
# the link doesn't widen the mount. A link to ~/.ssh: nothing.
mkdir -p "$tmp/vl/src" "$tmp/vendorlib"
touch "$tmp/vl/src/main.c" "$tmp/vendorlib/v.c"
ln -s "$tmp/vendorlib" "$tmp/vl/vendor"
ln -s "$fh/.ssh" "$tmp/vl/link-ssh"
check "a source through a link out of the project: the file alone, from its real path, at its path" "$(printf '%s\n' "$tmp/vl/src" "$tmp/vendorlib/v.c$tab$tmp/vl/vendor/v.c")" \
  "$(printf '%s\n' "$tmp/vl/src/main.c" "$tmp/vl/vendor/v.c" | perl "$sources" "$fh" "$fh/work/app" "$tmp/vl")"
check "a source through a link out of the project, the project mounted whole: the file too" "$(printf '%s\n' "$tmp/vl" "$tmp/vendorlib/v.c$tab$tmp/vl/vendor/v.c")" \
  "$(printf '%s\n' "$tmp/vl/src/main.c" "$tmp/vl/vendor/v.c" | perl "$sources" "$fh" "$tmp/vl" "$tmp/vl")"
check "a source through a link to ~/.ssh: nothing" "$tmp/vl/src" \
  "$(printf '%s\n' "$tmp/vl/src/main.c" "$tmp/vl/link-ssh/known_hosts" | perl "$sources" "$fh" "$fh/work/app" "$tmp/vl")"
ln -s src "$tmp/vl/same"
check "a source through a link inside the project: seen in the mount, nothing more" "$tmp/vl" \
  "$(printf '%s\n' "$tmp/vl/src/main.c" "$tmp/vl/same/main.c" | perl "$sources" "$fh" "$fh/work/app" "$tmp/vl")"
# Two or more sources through one link to a directory: the deepest directory that holds them, by its
# real path, mounted at the path the link gives it (a tab between the two), so that a vendor directory
# with more sources than single files may have loses none (the audit's: 300 sources, the last 44 lost).
mkdir -p "$tmp/many/sub" "$tmp/fl/src"
touch "$tmp/fl/src/main.c"
ln -s ../many "$tmp/fl/manyl"
manyl=("$tmp/fl/src/main.c")
for i in $(seq 1 300); do
  touch "$tmp/many/sub/f$i.c"
  manyl+=("$tmp/fl/manyl/sub/f$i.c")
done
check "300 sources through a link: the directory that holds them, from its real path, at the link's" \
  "$(printf '%s\n' "$tmp/fl" "$tmp/many/sub$tab$tmp/fl/manyl/sub")" \
  "$(printf '%s\n' "${manyl[@]}" | perl "$sources" "$fh" "$tmp/fl" "$tmp/fl" 2>"$tmp/err")"
check "300 sources through a link: no warning" "" "$(cat "$tmp/err")"
touch "$tmp/vendorlib/w.c"
check "two sources through a link, the project not mounted whole: the directory" \
  "$(printf '%s\n' "$tmp/vl/src" "$tmp/vendorlib$tab$tmp/vl/vendor")" \
  "$(printf '%s\n' "$tmp/vl/src/main.c" "$tmp/vl/vendor/v.c" "$tmp/vl/vendor/w.c" | perl "$sources" "$fh" "$fh/work/app" "$tmp/vl")"
# The deepest directory is checked as a root is: a link to the home directory, or one whose sources
# are spread over $TMPDIR, has its sources mounted one at a time; a link to ~/.ssh, none.
ln -s "$fh" "$tmp/vl/h"
check "sources through a link to the home directory: files, not the home directory" \
  "$(printf '%s\n' "$fh/Documents/d.c$tab$tmp/vl/h/Documents/d.c" "$fh/top.c$tab$tmp/vl/h/top.c")" \
  "$(printf '%s\n' "$tmp/vl/h/top.c" "$tmp/vl/h/Documents/d.c" | perl "$sources" "$fh" "$fh/work/app" "$tmp/vl")"
check "sources through a link to the home directory, deeper: their directory" "$tmp/vl$(printf '\n%s' "$fh/other/lib$tab$tmp/vl/h/other/lib")" \
  "$(printf '%s\n' "$tmp/vl/src/main.c" "$tmp/vl/h/other/lib/x.c" "$tmp/vl/h/other/lib/y.c" | perl "$sources" "$fh" "$tmp/vl" "$tmp/vl")"
ln -s "$tmpdir" "$tmp/vl/td"
touch "$tmp/many/m.c"
check "sources through a link, spread over \$TMPDIR: files, not \$TMPDIR" \
  "$(printf '%s\n' "$tmp/fl/src/main.c$tab$tmp/vl/td/$(basename "$tmp")/fl/src/main.c" "$tmp/many/m.c$tab$tmp/vl/td/$(basename "$tmp")/many/m.c")" \
  "$(printf '%s\n' "$tmp/vl/td/$(basename "$tmp")/many/m.c" "$tmp/vl/td/$(basename "$tmp")/fl/src/main.c" |
    perl "$sources" "$fh" "$fh/work/app" "$tmp/vl")"
touch "$fh/.ssh/config"
check "sources through a link to ~/.ssh: none, nor the directory" "$tmp/vl/src" \
  "$(printf '%s\n' "$tmp/vl/src/main.c" "$tmp/vl/link-ssh/known_hosts" "$tmp/vl/link-ssh/config" | perl "$sources" "$fh" "$fh/work/app" "$tmp/vl")"
check "a missing source is skipped" "" "$(plan "$fh/missing.c" "/builds/workspace/x.c")"
check "the target files aren't mounted again" "" "$(plan "$tmp/sysroot/usr/include/c.h")"
check "system directories are left alone" "" "$(plan /usr/include/stdio.h /bin/ls)"
many=()
for i in $(seq 1 70); do
  mkdir -p "$fh/work/app/big/d$i"
  touch "$fh/work/app/big/d$i/x.c"
  many+=("$fh/work/app/big/d$i/x.c")
done
check "many source directories: one mount, the program's directory" "$fh/work/app" "$(plan "${many[@]}" 2>"$tmp/err")"
check "many source directories: no warning" "" "$(cat "$tmp/err")"
many=()
for i in $(seq 1 300); do
  touch "$fh/other/lib/f$i.c"
  many+=("$fh/other/lib/f$i.c")
done
check "too many single files: only the first 256" 256 "$(plan "${many[@]}" 2>"$tmp/err" | wc -l | tr -d ' ')"
contains "too many single files: a warning that says what to do" "Run qnx-mac debug from the project's directory" "$tmp/err"

# ------------------------------------------------------------------------------------ the container script
session_script="$root/container/gdb-session.sh"
gdb_home="$tmp/gdb-home"
mkdir -p "$gdb_home/qnx800"
printf 'export FROM_SDP=1\n' > "$gdb_home/qnx800/qnxsdp-env.sh"
# bash and the shell that finds the host: a fake timeout connects only to one name.
cat > "$tmp/bin/timeout" <<'FAKE'
#!/bin/bash
# timeout <seconds> bash -c '...' <host> <port>: succeeds only for $FAKE_REACHABLE.
[[ "$5" == "$FAKE_REACHABLE" ]]
FAKE
cat > "$tmp/bin/ntoaarch64-gdb" <<'FAKE'
#!/bin/bash
printf '%s\n' "$@" > "$FAKE_DIR/gdb-args"
ps -o command= -p "$PPID" > "$FAKE_DIR/gdb-parent"
# The session file GDB is given first, as gdb-session.sh rewrote it.
while [[ $# -gt 0 && "$1" != -x ]]; do shift; done
cp "$2" "$FAKE_DIR/gdb-session"
echo "FROM_SDP=${FROM_SDP:-}"
# FAKE_GDB_END: how GDB ends. abort: as GDB's crash handler does, by raising SIGABRT; exit:<n>; wait-int:
# until a SIGINT comes, which GDB handles, then a second more for any other (each one is a line in
# gdb-int), then exit 0. In Perl, whose handler runs for each signal: bash ran its trap once for two
# SIGINTs that came close together.
case "${FAKE_GDB_END:-}" in
  abort) kill -ABRT $$ ;;
  exit:*) exit "${FAKE_GDB_END#exit:}" ;;
  wait-int)
    exec perl -e '
      my $got = 0;
      $SIG{INT} = sub {
        open(my $f, ">>", "$ENV{FAKE_DIR}/gdb-int") or die;
        print $f "got-int\n";
        close $f;
        $got++;
      };
      open(my $p, ">", "$ENV{FAKE_DIR}/gdb-pid") or die;
      print $p "$$\n";
      close $p;
      select(undef, undef, undef, 0.1) until $got;
      my $end = time + 1;
      select(undef, undef, undef, 0.1) while time < $end;
      exit 0;' ;;
esac
FAKE
chmod +x "$tmp/bin/timeout" "$tmp/bin/ntoaarch64-gdb"
mkdir -p "$tmp/s"
printf 'target qnx @TARGET@\n' > "$tmp/s/s.gdb"
container_script() {  # Usage: container_script <reachable host> [VAR=value...]
  local reachable="$1"
  shift
  rm -f "$tmp/gdb-session" "$tmp/gdb-args"
  env HOME="$gdb_home" TMPDIR="$tmp" QNX_MAC_DEBUG_GUEST_PORT=9 QNX_MAC_DEBUG_SSH_PORT=8 QNX_MAC_DEBUG_SSH_USER=root \
    QNX_MAC_DEBUG_SSH_DIR=/opt/qnx-mac-debug/ssh FAKE_REACHABLE="$reachable" "$@" \
    /bin/bash "$session_script" "$tmp/s/s.gdb" --interpreter=mi2 >"$tmp/out" 2>"$tmp/err"
}
container_script host.docker.internal
check "the container script: the SDP's environment is sourced" "FROM_SDP=1" "$(cat "$tmp/out")"
contains "GDB reaches pdebug through ssh in the container, to the host found" \
  "target qnx | ssh -F /dev/null -i /opt/qnx-mac-debug/ssh/id_ed25519 " "$tmp/gdb-session"
contains "the ssh goes to the VM's SSH port on the host found, and on to pdebug's port" \
  " -p 8 -W 127.0.0.1:9 root@host.docker.internal" "$tmp/gdb-session"
contains "the ssh checks the VM's host key, recorded for 127.0.0.1" \
  "-o UserKnownHostsFile=/opt/qnx-mac-debug/ssh/known_hosts -o GlobalKnownHostsFile=/dev/null -o HostKeyAlias=[127.0.0.1]:8 -o StrictHostKeyChecking=yes" "$tmp/gdb-session"
lacks "the ssh forwards no port" " -L" "$tmp/gdb-session"
contains "GDB gets the arguments" "--interpreter=mi2" "$tmp/gdb-args"
lacks "no connected.gdb: none passed" "connected.gdb" "$tmp/gdb-args"
printf 'python\nend\n' > "$tmp/s/connected.gdb"
container_script host.docker.internal
contains "connected.gdb runs after the session" "$tmp/s/connected.gdb" "$tmp/gdb-args"
rm -f "$tmp/s/connected.gdb"
container_script host.lima.internal
contains "the second name is tried" "root@host.lima.internal" "$tmp/gdb-session"
container_script mine.example QNX_MAC_DEBUG_HOST=mine.example
contains "QNX_MAC_DEBUG_HOST is tried first" "root@mine.example" "$tmp/gdb-session"
container_script none
check "no host reachable: 126" 126 "$?"
contains "no host reachable: names the setting" "QNX_MAC_DEBUG_HOST" "$tmp/err"
check "no host reachable: nothing on stdout" "" "$(cat "$tmp/out")"
container_script none QNX_MAC_DEBUG_GUEST_PORT=
check "a core file: no connection, so no host is needed" "FROM_SDP=1" "$(cat "$tmp/out")"
check "a core file: the session file as it is" "target qnx @TARGET@" "$(cat "$tmp/gdb-session")"
# GDB runs as gdb-run.pl's child, never exec'd as the container's first process: a crash is 128 + its
# signal and is recorded in the status file; an exit is GDB's status, recorded nowhere.
container_script host.docker.internal
contains "GDB is gdb-run.pl's child" "gdb-run.pl" "$tmp/gdb-parent"
rm -f "$tmp/gdb-status"
container_script host.docker.internal FAKE_GDB_END=abort QNX_MAC_DEBUG_STATUS_FILE="$tmp/gdb-status"
check "GDB ended by SIGABRT: 134" 134 "$?"
check "GDB ended by SIGABRT: recorded" "signal 6" "$(cat "$tmp/gdb-status" 2>/dev/null)"
rm -f "$tmp/gdb-status"
container_script host.docker.internal FAKE_GDB_END=exit:134 QNX_MAC_DEBUG_STATUS_FILE="$tmp/gdb-status"
check "GDB's own exit status 134: passed on" 134 "$?"
check "GDB's own exit status 134: nothing recorded" no "$([[ -e "$tmp/gdb-status" ]] && echo yes || echo no)"
container_script host.docker.internal FAKE_GDB_END=exit:3
check "GDB's own exit status, no status file given" 3 "$?"
# A SIGINT for the session, sent to the process group as the container's init sends it, reaches GDB,
# which handles it; gdb-run.pl waits on and passes GDB's status through.
rm -f "$tmp/gdb-int" "$tmp/gdb-pid"
env HOME="$gdb_home" FAKE_GDB_END=wait-int QNX_MAC_DEBUG_GUEST_PORT= \
  perl -e 'setpgrp(0, 0); exec @ARGV' /bin/bash "$session_script" "$tmp/s/s.gdb" >/dev/null 2>&1 &
group=$!
for _ in $(seq 1 100); do [[ -s "$tmp/gdb-pid" ]] && break; sleep 0.05; done
kill -INT -- "-$group"
# GDB that never gets it would wait for ever: five seconds, then the group is killed.
for _ in $(seq 1 50); do [[ -s "$tmp/gdb-int" ]] && break; sleep 0.1; done
[[ -s "$tmp/gdb-int" ]] || kill -KILL -- "-$group" 2>/dev/null
wait "$group"
check "a SIGINT to the group: gdb-run.pl stays and passes GDB's status on" 0 "$?"
check "a SIGINT to the group: GDB gets it, once (gdb-run.pl passes nothing on under an init)" got-int "$(cat "$tmp/gdb-int" 2>/dev/null)"

# ------------------------------------------------------------------------ the hint at GDB's prompt
# gdb-hint.py runs in GDB's Python; here a fake gdb module stands in for GDB. Each step of a scenario
# is what GDB does: "threads 1:live 2:dead 3:running" (the program's threads), "select N", "cont" (resumed),
# "stop" (a stop reported, on the selected thread), "exited", "message" (GDB prints the error on its
# standard error), "nothing" (no program), "prompt" (GDB's before_prompt, then its prompt). Its output
# is the session as a terminal shows it, standard error and output in order.
hint_dir="$tmp/hint"
mkdir -p "$hint_dir/fake"
cat > "$hint_dir/fake/gdb.py" <<'FAKE'
import sys
class error(RuntimeError): pass
class MemoryError(error): pass
STDOUT, STDERR, STDLOG = 0, 1, 2
def write(text, stream=STDOUT): sys.stdout.write(text)
def flush(stream=STDOUT): sys.stdout.flush()
class _Registry:
    def __init__(self): self.handlers = []
    def connect(self, handler): self.handlers.append(handler)
    def fire(self, *args):
        for handler in self.handlers: handler(*args)
class events:
    cont, stop, exited, before_prompt = _Registry(), _Registry(), _Registry(), _Registry()
class Thread:
    def __init__(self, num, state): self.num, self.live, self.running = num, state == "live", state == "running"
    def is_valid(self): return True
    def is_exited(self): return False
    def is_running(self): return self.running
    def switch(self): _state.selected = self
class _Frame:
    def __init__(self, thread): self.thread = thread
    def pc(self):
        if not self.thread.live: raise error("PC not available")
        return 0x1000
    def read_register(self, name): return self.pc()
class _Inferior:
    pid = 5
    def threads(self): return tuple(_state.threads)
    def read_memory(self, address, length):
        if _state.word is None: raise MemoryError("Cannot access memory")
        return memoryview(_state.word.to_bytes(4, "little"))
class _state:
    threads, selected, inferior, si_code, word, stopped = [], None, _Inferior(), None, None, "It stopped at breakpoint 1."
class BreakpointEvent: pass
def execute(command, to_string=False):
    assert command == "info program" and to_string
    return "Program stopped at 0x1000.\n" + _state.stopped + "\n"
def parse_and_eval(expression):
    if _state.si_code is None: raise error("No symbol \"_siginfo\" in current context.")
    return _state.si_code
def selected_frame(): return newest_frame()
def selected_inferior(): return _state.inferior
def selected_thread(): return _state.selected
def newest_frame():
    if _state.selected is None: raise error("No stack.")
    return _Frame(_state.selected)
FAKE
cat > "$hint_dir/drive.py" <<'DRIVE'
import runpy, sys
sys.path.insert(0, sys.argv[1])
import gdb
runpy.run_path(sys.argv[2])
for step in sys.argv[3:]:
    word, _, rest = step.partition(" ")
    if word == "threads":
        gdb._state.threads = [gdb.Thread(int(n), s) for n, s in (t.split(":") for t in rest.split())]
        gdb._state.selected = gdb._state.threads[0]
    elif word == "select":
        gdb._state.selected = [t for t in gdb._state.threads if t.num == int(rest)][0]
    elif word == "cont":
        gdb.events.cont.fire(object())
    elif word == "stop":
        gdb.events.stop.fire(object())
    elif word == "trap":
        # "trap <si_code|none> <instruction, hex|none> [stepped]": a SIGTRAP stop on the selected thread,
        # as GDB gives it, with what "info program" says; "stepped" for the end of a step instead.
        code, instruction, *how = rest.split()
        gdb._state.si_code = None if code == "none" else int(code)
        gdb._state.word = None if instruction == "none" else int(instruction, 16)
        gdb._state.stopped = "It stopped after being stepped." if how else "It stopped with signal SIGTRAP, Trace/breakpoint trap."
        gdb.events.stop.fire(object())
    elif word == "exited":
        gdb._state.inferior.pid = 0
        gdb.events.exited.fire(object())
    elif word == "nothing":
        gdb._state.inferior.pid = 0
    elif word == "message":
        print("PC register is not available")
    elif word == "prompt":
        gdb.events.before_prompt.fire()
        print("(gdb)")
    elif word == "selected?":
        print("selected %d" % gdb._state.selected.num)
DRIVE
gdb_prompt() {  # Usage: gdb_prompt <step>...: the session, in $tmp/out
  python3 -I "$hint_dir/drive.py" "$hint_dir/fake" "$root/container/gdb-hint.py" "$@" >"$tmp/out" 2>&1
}
hint_count() { grep -c '^qnx-mac: ' "$tmp/out"; }
after_message() { sed -n '/^PC register is not available$/{n;p;q;}' "$tmp/out"; }
if command -v python3 >/dev/null; then
  # The fault: GDB resumed the program from thread 3, which had just ended.
  gdb_prompt "threads 1:live 2:live 3:dead" "select 2" stop cont "select 3" message prompt "selected?" prompt cont stop prompt
  check "a thread ended: one hint" 1 "$(hint_count)"
  check "a thread ended: right after GDB's message, before the prompt" \
    'qnx-mac: a thread ended as GDB resumed the program, and GDB left the program stopped. To go on, type "thread 2", then "continue" (or the step you ran).' \
    "$(after_message)"
  check "a thread ended: then GDB's prompt" "(gdb)" "$(sed -n '/^qnx-mac: /{n;p;q;}' "$tmp/out")"
  check "a thread ended: GDB is left on the thread it was on" "selected 3" "$(grep '^selected' "$tmp/out")"
  check "a thread ended: nothing else is printed" 6 "$(wc -l < "$tmp/out" | tr -d ' ')"
  # Thread 1, main, ended too, and so did the thread of the last stop: the hint names one alive.
  gdb_prompt "threads 1:dead 2:dead 4:live" "select 2" stop cont message prompt
  check "thread 1 ended too: a thread that is alive is named" 'To go on, type "thread 4"' "$(after_message | grep -o 'To go on, type "thread [0-9]*"')"
  gdb_prompt "threads 1:dead 2:dead" "select 1" stop cont message prompt
  check "no thread alive: says to end the session" 'No thread is left to resume it from: type "kill" or "quit" to end the session.' \
    "$(after_message | grep -o 'No thread .*')"
  # Never without the fault.
  gdb_prompt "threads 1:live 2:live" stop cont stop prompt cont prompt prompt
  check "a stop, or a resume that ends at the prompt with every thread alive: no hint" 0 "$(hint_count)"
  gdb_prompt "threads 1:live 2:dead" stop cont stop prompt prompt
  check "a thread that can't be read after a stop that GDB reported: no hint" 0 "$(hint_count)"
  gdb_prompt "threads 1:live 2:dead" prompt prompt
  check "a thread that can't be read, never resumed: no hint" 0 "$(hint_count)"
  gdb_prompt "threads 1:live 2:dead" stop cont exited prompt
  check "the program exited: no hint" 0 "$(hint_count)"
  gdb_prompt "threads 1:live 2:dead" stop cont nothing prompt
  check "no program left (a connection lost): no hint" 0 "$(hint_count)"
  gdb_prompt "threads 1:dead 2:running" stop cont prompt
  check "a thread GDB takes for running: no hint" 0 "$(hint_count)"
  # A breakpoint trap that QNX reported late, at a breakpoint GDB had removed: one line, at the prompt.
  gdb_prompt "threads 1:live 2:live 3:live" stop cont "select 3" "trap 1 b9400fe8" prompt prompt
  check "a late breakpoint trap: one line, before the prompt" \
    'qnx-mac: thread 3 stopped at a breakpoint that GDB had already removed: it trapped there as another thread stopped the program, and QNX reported it only now. Nothing is wrong with the program: type "continue" (or the step you ran) to go on.|(gdb)' \
    "$(sed -n '/^qnx-mac: /{p;n;p;q;}' "$tmp/out" | tr '\n' '|' | sed 's/|$//')"
  check "a late breakpoint trap: only once" 1 "$(hint_count)"
  gdb_prompt "threads 1:live" stop cont "trap 0 b9400fe8" prompt
  check "a SIGTRAP sent to the program: no line" 0 "$(hint_count)"
  gdb_prompt "threads 1:live" stop cont "trap 1 d4207d00" prompt
  check "a trap instruction of the program's own: no line" 0 "$(hint_count)"
  gdb_prompt "threads 1:live" stop cont "trap none b9400fe8" prompt
  check "no siginfo: no line" 0 "$(hint_count)"
  gdb_prompt "threads 1:live" stop cont "trap 1 none" prompt
  check "the instruction can't be read: no line" 0 "$(hint_count)"
  gdb_prompt "threads 1:live" stop cont "trap 1 b9400fe8 stepped" prompt
  check "the end of a step, at its own breakpoint: no line" 0 "$(hint_count)"
else
  echo "skipped: the hint at GDB's prompt (no python3)"
fi

# ----------------------------------------------------------------------------- the editor's input
input_pump="$root/libexec/qnx-mac/debug-input.pl"
pump_reset() { rm -f "$tmp/docker-signals"; }
pump_reset
printf '12-exec-next\n7-exec-interrupt\n-file-exec-and-symbols x\n' | perl "$input_pump" mi2 c1 > "$tmp/out"
check "MI: lines pass unchanged, -exec-interrupt becomes a harmless command with its token" \
  "$(printf '12-exec-next\n7-gdb-set confirm off\n-file-exec-and-symbols x')" "$(cat "$tmp/out")"
check "MI: -exec-interrupt signals GDB, and end-of-file once more" 2 "$(grep -c '^signal INT c1' "$tmp/docker-signals")"
pump_reset
printf '5-gdb-exit\n' | perl "$input_pump" mi2 c2 > "$tmp/out"
check "MI: -gdb-exit passes through" "5-gdb-exit" "$(cat "$tmp/out")"
check "MI: -gdb-exit interrupts a running program" 2 "$(grep -c '^signal INT c2' "$tmp/docker-signals")"
dap() { printf 'Content-Length: %d\r\n\r\n%s' "${#1}" "$1"; }
pump_reset
{ dap '{"seq":1,"command":"initialize"}'; dap '{"seq":2,"command":"disconnect"}'; } | perl "$input_pump" dap c3 > "$tmp/out"
check "DAP: messages pass unchanged" "$({ dap '{"seq":1,"command":"initialize"}'; dap '{"seq":2,"command":"disconnect"}'; })" "$(cat "$tmp/out")"
check "DAP: disconnect interrupts, and end-of-file" 2 "$(grep -c '^signal INT c3' "$tmp/docker-signals")"
pump_reset
{ dap '{"seq":1,"command":"pause"}'; } | perl "$input_pump" dap c4 > "$tmp/out"
check "DAP: pause is left to GDB" 1 "$(grep -c '^signal INT c4' "$tmp/docker-signals")"
# A message cut across reads is still seen whole.
pump_reset
message='{"seq":9,"command":"terminate"}'
{ printf 'Content-Length: %d\r\n' "${#message}"; sleep 0.2; printf '\r\n%s' "$message"; } | perl "$input_pump" dap c5 > "$tmp/out"
check "DAP: a message split across reads" 2 "$(grep -c '^signal INT c5' "$tmp/docker-signals")"
# With GDB's output read too, as qnx-mac debug always runs it, one SIGINT for each request to end the
# session and one at the end of the input: only one process signals GDB. Both did, at once, for every
# disconnect and terminate (two SIGINTs together make GDB give up the program or crash).
dap_pump() {  # Usage: dap_pump <requests>: leaves the signals before the requests' end in $dap_before, and all in $dap_signals
  pump_reset
  rm -f "$tmp/req" "$tmp/gdb-out" && mkfifo "$tmp/req" "$tmp/gdb-out"
  perl "$input_pump" dap c14 "$tmp/gdb-out" <"$tmp/req" >"$tmp/gdb-in" 3>"$tmp/out" &
  local pump=$!
  exec 5>"$tmp/req" 6>"$tmp/gdb-out"
  printf '%s' '{"seq":1,"type":"event","event":"initialized"}' >&6
  printf '%s' "$1" >&5
  sleep 0.5
  dap_before="$(cat "$tmp/docker-signals" 2>/dev/null | grep -c '^signal INT c14')"
  exec 5>&-
  sleep 0.5
  exec 6>&-
  wait "$pump"
  dap_signals="$(cat "$tmp/docker-signals" 2>/dev/null | grep -c '^signal INT c14')"
}
dap_pump "$(dap '{"seq":1,"command":"initialize"}'; dap '{"seq":2,"command":"disconnect"}')"
check "DAP with GDB's output: one signal for a disconnect, one at end-of-file" "1 2" "$dap_before $dap_signals"
check "DAP with GDB's output: GDB's output passes unchanged" '{"seq":1,"type":"event","event":"initialized"}' "$(cat "$tmp/out")"
dap_pump "$(dap '{"seq":3,"command":"terminate"}')"
check "DAP with GDB's output: one signal for a terminate" "1 2" "$dap_before $dap_signals"
dap_pump "$(dap '{"seq":3,"command":"terminate"}'; dap '{"seq":4,"command":"disconnect"}')"
check "DAP with GDB's output: one signal for each request to end" "2 3" "$dap_before $dap_signals"
dap_pump "$(dap '{"seq":1,"command":"pause"}')"
check "DAP with GDB's output: pause is left to GDB" "0 1" "$dap_before $dap_signals"

# GDB's replies: after an interrupt asked for, the stop that GDB reports as signal 0 says SIGINT, which
# VS Code's debugger takes for the pause it asked for. Other lines, and other stops, are unchanged.
stop0='*stopped,reason="signal-received",signal-name="0",signal-meaning="Signal 0",frame={func="nanosleep"},thread-id="1"'
stop_int='*stopped,reason="signal-received",signal-name="SIGINT",signal-meaning="Interrupt",frame={func="nanosleep"},thread-id="1"'
replies() {  # Usage: replies <mode> <requests> <GDB's lines>: GDB's lines come after the requests.
  pump_reset
  rm -f "$tmp/req" "$tmp/gdb-out" && mkfifo "$tmp/req" "$tmp/gdb-out"
  perl "$input_pump" "$1" c6 "$tmp/gdb-out" <"$tmp/req" >/dev/null 3>"$tmp/out" &
  local pump=$!
  exec 5>"$tmp/req" 6>"$tmp/gdb-out"
  printf '%s' "$2" >&5
  sleep 0.3
  printf '%s' "$3" >&6
  sleep 0.2
  exec 5>&- 6>&-
  wait "$pump"
}
replies mi2 $'7-exec-interrupt\n' "$(printf '%s\n' '=thread-created,id="1"' '7^done' "$stop0" "$stop0" '(gdb) ')"$'\n'
check "MI: the stop after a pause says SIGINT, the next one is GDB's own, the rest unchanged" \
  "$(printf '%s\n' '=thread-created,id="1"' '7^done' "$stop_int" "$stop0" '(gdb) ')" "$(cat "$tmp/out")"
replies mi2 '' "$stop0"$'\n'
check "MI: a stop with no pause asked for is unchanged" "$stop0" "$(cat "$tmp/out")"
replies mi2 $'7-exec-interrupt\n' "$(printf '%s\n' '*stopped,reason="breakpoint-hit",bkptno="1"' "$stop0")"$'\n'
check "MI: a pause answered by another stop is used up by it" \
  "$(printf '%s\n' '*stopped,reason="breakpoint-hit",bkptno="1"' "$stop0")" "$(cat "$tmp/out")"
replies mi2 $'7-exec-interrupt\n' "$(printf '%s\n' '*stopped,reason="signal-received",signal-name="SIGSEGV",signal-meaning="Segmentation fault"')"$'\n'
check "MI: a real signal is left alone" \
  '*stopped,reason="signal-received",signal-name="SIGSEGV",signal-meaning="Segmentation fault"' "$(cat "$tmp/out")"
# A record split across reads, and output that isn't one, waiting for nothing.
pump_reset
rm -f "$tmp/req" "$tmp/gdb-out" && mkfifo "$tmp/req" "$tmp/gdb-out"
perl "$input_pump" mi2 c7 "$tmp/gdb-out" <"$tmp/req" >/dev/null 3>"$tmp/out" &
pump=$!
exec 5>"$tmp/req" 6>"$tmp/gdb-out"
printf '7-exec-interrupt\n' >&5
sleep 0.3
printf '@"partial output' >&6
sleep 0.3
check "MI: output that can't be a stop record is passed on before its line ends" '@"partial output' "$(cat "$tmp/out")"
printf '"\n%s' "${stop0:0:30}" >&6
sleep 0.3
printf '%s\n' "${stop0:30}" >&6
exec 5>&- 6>&-
wait "$pump"
check "MI: a stop record split across reads is still rewritten" "$(printf '%s\n' '@"partial output"' "$stop_int")" "$(cat "$tmp/out")"
replies dap "$(dap '{"seq":1,"command":"pause"}')" '{"seq":2,"type":"event","body":"signal-name=\"0\""}'
check "DAP: replies pass unchanged" '{"seq":2,"type":"event","body":"signal-name=\"0\""}' "$(cat "$tmp/out")"
# A DAP launch request without arguments gets those given after the program (Zed's gdb_args); one
# with its own keeps them, and other requests pass unchanged.
launch_args() {  # Usage: launch_args <request> <program argument...>: GDB's request's args, joined by |
  local request="$1"
  shift
  dap "$request" | perl "$input_pump" dap c9 /dev/null -- "$@" 3>/dev/null | perl -MJSON::PP -0777 -ne '
    my ($length, $body) = /\AContent-Length: (\d+)\r\n\r\n(.*)\z/s or die "not one DAP message: $_";
    $length == length($body) or die "Content-Length $length for " . length($body) . " bytes";
    my $m = JSON::PP->new->utf8->decode($body);
    binmode STDOUT, ":utf8";
    print "$m->{command}:", join("|", @{$m->{arguments}{args} // []});'
}
check "DAP: a launch without args gets the program's arguments, UTF-8 and quotes intact" \
  'launch:count|two words|say "hi"|é' "$(launch_args '{"seq":2,"command":"launch","arguments":{"program":"/p"}}' count "two words" 'say "hi"' é)"
check "DAP: a launch with an empty args list gets them too" \
  'launch:a|b' "$(launch_args '{"seq":2,"command":"launch","arguments":{"program":"/p","args":[]}}' a b)"
check "DAP: a launch with args of its own keeps them" \
  'launch:mine' "$(launch_args '{"seq":2,"command":"launch","arguments":{"program":"/p","args":["mine"]}}' a b)"
check "DAP: other requests are unchanged" 'configurationDone:' \
  "$(launch_args '{"seq":3,"command":"configurationDone","arguments":{"launch":1}}' a b)"
check "DAP: no arguments to give: the launch is unchanged" \
  "$(dap '{"seq":2,"command":"launch","arguments":{"program":"/p"}}')" \
  "$(dap '{"seq":2,"command":"launch","arguments":{"program":"/p"}}' | perl "$input_pump" dap c9 /dev/null -- 3>/dev/null)"

# GDB's thread names: "pid P tid T" in a result record becomes "Thread T", which VS Code's debugger reads
# as the thread's id; elsewhere it is left alone.
threads_reply='1009^done,threads=[{id="1",target-id="pid 5 tid 1",details="JOIN",frame={level="0",addr="0x0000000078000000",func="ThreadJoin_r",args=[]},state="stopped"},{id="2",target-id="pid 5 tid 2",frame={level="0",addr="0x0000000010000000",func="compute",args=[{name="id",value="1"}]},state="stopped"}],current-thread-id="2"'
replies mi2 '' "$(printf '%s\n' "$threads_reply" '~"[New pid 5 tid 2]\n"' '=thread-created,id="2",group-id="i1"')"$'\n'
check "MI: a thread's target-id says Thread T, and other lines are unchanged" \
  "$(printf '%s\n' "${threads_reply//pid 5 tid /Thread }" '~"[New pid 5 tid 2]\n"' '=thread-created,id="2",group-id="i1"')" "$(cat "$tmp/out")"

# A thread that ended as GDB resumed the program: GDB prints "PC register is not available" and leaves
# the program stopped with no *stopped record. The pump asks GDB for the threads, under a token of its
# own, and resumes the program from one that is alive: the same step from the same thread, or else a
# continue. Usage: recovery <requests> <GDB's lines> <-thread-info's threads>; GDB's input goes to
# $tmp/gdb-in, the editor's side to $tmp/out.
dead='{id="3",target-id="pid 5 tid 3",details="STOPPED",frame={level="0",addr="<unavailable>",func="??",args=[]},state="stopped"}'
alive1='{id="1",target-id="pid 5 tid 1",details="STOPPED",frame={level="0",addr="0x00000000781ce624",func="ThreadJoin_r",args=[]},state="stopped"}'
alive2='{id="2",target-id="pid 5 tid 2",details="STOPPED",frame={level="0",addr="0x00000000100c2c50",func="compute",args=[{name="id",value="1"}]},state="stopped"}'
dead2="${alive2//0x00000000100c2c50/<unavailable>}"
lost=$'*running,thread-id="all"\n(gdb) \n&"PC register is not available\\n"\n(gdb) \n'
recovery() {
  pump_reset
  rm -f "$tmp/req" "$tmp/gdb-out" && mkfifo "$tmp/req" "$tmp/gdb-out"
  perl "$input_pump" mi2 c10 "$tmp/gdb-out" <"$tmp/req" >"$tmp/gdb-in" 3>"$tmp/out" &
  local pump=$!
  exec 5>"$tmp/req" 6>"$tmp/gdb-out"
  printf '%s' "$1" >&5
  sleep 0.3
  printf '%s' "$2" >&6
  sleep 0.3
  printf '%s\n' "${own}1^done,threads=[$3],current-thread-id=\"3\"" '(gdb) ' "${own}2^running" '*running,thread-id="all"' >&6
  sleep 0.3
  exec 5>&- 6>&-
  wait "$pump"
}
recovery $'1015-exec-continue\n' "1015^running"$'\n'"$lost" "$alive1,$alive2,$dead"
check "lost thread: a continue goes on from a thread that is alive" \
  "$(printf '%s\n' 1015-exec-continue "${own}1-thread-info" "${own}2-exec-continue --thread 1")" "$(cat "$tmp/gdb-in")"
check "lost thread: the editor gets GDB's message and a note, and none of the pump's replies" \
  "$(printf '%s\n' '1015^running' '*running,thread-id="all"' '(gdb) ' '&"PC register is not available\n"' \
    '&"qnx-mac: a thread ended as GDB resumed the program, and GDB left it stopped; resuming it\n"' '(gdb) ' '(gdb) ' '*running,thread-id="all"')" \
  "$(cat "$tmp/out")"
recovery $'1013-exec-next --thread 2\n' "1013^running"$'\n'"$lost" "$alive1,$alive2,$dead"
check "lost thread: a step goes on from its thread" "${own}2-exec-next --thread 2" "$(tail -1 "$tmp/gdb-in")"
recovery $'-exec-step\n' '*stopped,reason="breakpoint-hit",bkptno="1",thread-id="2",stopped-threads="all"'$'\n^running\n'"$lost" "$alive1,$alive2,$dead"
check "lost thread: a step without --thread goes on from the thread of the last stop" "${own}2-exec-step --thread 2" "$(tail -1 "$tmp/gdb-in")"
recovery $'7-exec-finish --thread 2\n' "7^running"$'\n'"$lost" "$alive1,$dead2"
check "lost thread: a step whose thread has ended becomes a continue" "${own}2-exec-continue --thread 1" "$(tail -1 "$tmp/gdb-in")"
recovery $'8-exec-run\n' "8^running"$'\n'"$lost" "$dead,$alive2"
check "lost thread: -exec-run isn't run again: a continue" "${own}2-exec-continue --thread 2" "$(grep -v "^${own}6kill" "$tmp/gdb-in" | tail -1)"
recovery $'9-exec-continue\n' "9^running"$'\n'"$lost" "$dead,$dead2"
check "lost thread: no thread alive: nothing more is sent" "${own}1-thread-info" "$(tail -1 "$tmp/gdb-in")"
contains "lost thread: no thread alive: the editor is told" "no thread of the program is alive" "$tmp/out"
recovery $'10-stack-list-frames --thread 3\n' $'&"PC register is not available\\n"\n10^error,msg="PC register is not available"\n' "$alive1"
check "lost thread: the message in a reply to a command, with the program stopped, is left alone" "10-stack-list-frames --thread 3" "$(cat "$tmp/gdb-in")"

# GDB reports the thread group started twice as it starts the program on QNX; VS Code's debugger took the
# second for an error. The repeat is dropped; a group started again after it exited is not a repeat.
started='=thread-group-started,id="i1",pid="77"'
replies mi2 '' "$(printf '%s\n' '7^running' "$started" "$started" '=thread-created,id="1",group-id="i1"' \
  '=thread-group-exited,id="i1",exit-code="0"' "$started" '=thread-group-started,id="i1",pid="78"' '=thread-group-started,id="i2",pid="77"')"$'\n'
check "MI: a thread group started twice is reported once; after it exits, a start is a start again" \
  "$(printf '%s\n' '7^running' "$started" '=thread-created,id="1",group-id="i1"' '=thread-group-exited,id="i1",exit-code="0"' \
    "$started" '=thread-group-started,id="i1",pid="78"' '=thread-group-started,id="i2",pid="77"')" "$(cat "$tmp/out")"

# A breakpoint trap reported late: two threads trapped at once, GDB reported one, and on the resume QNX
# reports the other's, at a breakpoint GDB has removed, as a SIGTRAP. The pump holds the stop back, asks
# for the thread's si_code and instruction, and, for a breakpoint trap (1) at an instruction that isn't
# a BRK, resumes the program as the lost-thread recovery does; any other SIGTRAP is passed on.
# Usage: late_trap <requests> <GDB's lines> <si_code reply> <memory reply>
trap3='*stopped,reason="signal-received",signal-name="SIGTRAP",signal-meaning="Trace/breakpoint trap",frame={addr="0x00000000100c2c30",func="compute"},thread-id="3",stopped-threads="all"'
ldr='^done,memory=[{begin="0x00000000100c2c30",offset="0x0000000000000000",end="0x00000000100c2c34",contents="e80f40b9"}]'
brk='^done,memory=[{begin="0x00000000100c2c30",offset="0x0000000000000000",end="0x00000000100c2c34",contents="007d20d4"}]'
late_trap() {
  pump_reset
  rm -f "$tmp/req" "$tmp/gdb-out" && mkfifo "$tmp/req" "$tmp/gdb-out"
  perl "$input_pump" mi2 c11 "$tmp/gdb-out" <"$tmp/req" >"$tmp/gdb-in" 3>"$tmp/out" &
  local pump=$!
  exec 5>"$tmp/req" 6>"$tmp/gdb-out"
  printf '%s' "$1" >&5
  sleep 0.3
  printf '%s' "$2" >&6
  sleep 0.3
  printf '%s\n' "${own}3$3" '(gdb) ' "${own}4$4" '(gdb) ' >&6
  sleep 0.3
  printf '%s\n' "${own}1^done,threads=[$alive1,$alive2],current-thread-id=\"3\"" '(gdb) ' "${own}2^running" '*running,thread-id="all"' >&6
  sleep 0.3
  exec 5>&- 6>&-
  wait "$pump"
}
late_trap $'23-exec-continue\n' $'23^running\n*running,thread-id="all"\n(gdb) \n'"$trap3"$'\n(gdb) \n' '^done,value="1"' "$ldr"
check "late trap: GDB is asked for the signal and the instruction, then the threads, and the program continues" \
  "$(printf '%s\n' 23-exec-continue "${own}3-data-evaluate-expression --thread 3 --frame 0 \"\$_siginfo.si_code\"" \
    "${own}4-data-read-memory-bytes --thread 3 --frame 0 \$pc 4" "${own}1-thread-info" "${own}2-exec-continue --thread 1")" "$(cat "$tmp/gdb-in")"
check "late trap: the editor gets a note instead of the stop, and none of the pump's replies" \
  "$(printf '%s\n' '23^running' '*running,thread-id="all"' '(gdb) ' '(gdb) ' '(gdb) ' \
    '&"qnx-mac: thread 3 reported a breakpoint that GDB had already removed (it trapped as another thread stopped the program); resuming it\n"' \
    '(gdb) ' '(gdb) ' '*running,thread-id="all"')" "$(cat "$tmp/out")"
late_trap $'-exec-next --thread 2\n' $'^running\n*running,thread-id="all"\n'"$trap3"$'\n' '^done,value="1"' "$ldr"
check "late trap: a step goes on from its thread" "${own}2-exec-next --thread 2" "$(tail -1 "$tmp/gdb-in")"
late_trap $'23-exec-continue\n' $'23^running\n*running,thread-id="all"\n'"$trap3"$'\n' '^done,value="0"' "$ldr"
check "late trap: a SIGTRAP sent to the program (si_code 0) is the editor's" "$trap3" "$(grep -F '*stopped' "$tmp/out")"
check "late trap: and nothing resumes the program" "${own}4-data-read-memory-bytes --thread 3 --frame 0 \$pc 4" "$(tail -1 "$tmp/gdb-in")"
late_trap $'23-exec-continue\n' $'23^running\n*running,thread-id="all"\n'"$trap3"$'\n' '^done,value="1"' "$brk"
check "late trap: a trap instruction of the program's own is the editor's" "$trap3" "$(grep -F '*stopped' "$tmp/out")"
late_trap $'23-exec-continue\n' $'23^running\n*running,thread-id="all"\n'"$trap3"$'\n' '^error,msg="No symbol \"_siginfo\""' "$ldr"
check "late trap: no siginfo to read: the stop is the editor's" "$trap3" "$(grep -F '*stopped' "$tmp/out")"
late_trap $'23-exec-continue\n7-exec-interrupt\n' $'23^running\n*running,thread-id="all"\n7^done\n'"$trap3"$'\n' '^done,value="1"' "$ldr"
check "late trap: a pause asked for is answered by the stop, which isn't held" "23-exec-continue|${own}8-gdb-set confirm off|7-gdb-set confirm off|$trap3" \
  "$(head -3 "$tmp/gdb-in" | tr '\n' '|')$(grep -F '*stopped' "$tmp/out")"
late_trap $'5-break-list\n' "$trap3"$'\n' '^done,value="1"' "$ldr"
check "late trap: a SIGTRAP stop with the program not being resumed passes at once" "5-break-list|$trap3" \
  "$(tr '\n' '|' < "$tmp/gdb-in")$(grep -F '*stopped' "$tmp/out")"

# qnx-mac's SIGINT reaches GDB through the pump, which counts it as a pause asked for; a program that
# GDB's replies say is stopped needs none (GDB reads qnx-mac's command anyway).
usr1_pump() {  # Usage: usr1_pump <GDB's lines before the SIGUSR1>
  pump_reset
  rm -f "$tmp/req" "$tmp/gdb-out" && mkfifo "$tmp/req" "$tmp/gdb-out"
  perl "$input_pump" mi2 c8 "$tmp/gdb-out" <"$tmp/req" >/dev/null 3>"$tmp/out" &
  local pump=$!
  exec 5>"$tmp/req" 6>"$tmp/gdb-out"
  printf '%s' "$1" >&6
  sleep 0.3
  kill -USR1 "$pump"
  sleep 0.3
  printf '%s\n' "$stop0" >&6
  exec 5>&- 6>&-
  wait "$pump"
}
usr1_pump $'*running,thread-id="all"\n'
# Once: the end-of-file that follows finds the program stopped, so it needs no signal (see "ending").
check "MI: SIGUSR1 signals GDB" 1 "$(grep -c '^signal INT c8' "$tmp/docker-signals")"
check "MI: and the stop after it says SIGINT" "*running,thread-id=\"all\"|$stop_int" "$(tr '\n' '|' <"$tmp/out" | sed 's/|$//')"
usr1_pump ''
check "MI: SIGUSR1 with the program stopped: no signal" 0 "$(cat "$tmp/docker-signals" 2>/dev/null | grep -c '^signal INT c8')"

# Ending the session: GDB is signalled only while its program runs, as its replies say, never when it
# will read the request anyway. A SIGINT that lands as GDB detaches at -gdb-exit crashes it (README).
# Usage: ending <GDB's lines> <requests> <GDB's lines after them> [<seconds before the requests end>
# [<seconds after it>]]; the requests' end comes before the end of GDB's output. A ^A in GDB's lines after the requests splits
# them into separate writes. Leaves the number of signals in $ending_signals, and of those before the
# requests' end-of-file, which is a request to end of its own and would hide a signal that came late or
# not at all, in $ending_before_eof; GDB's input in $tmp/gdb-in, the editor's side in $tmp/out, and
# GDB's last lines in $tmp/tail.
ending() {
  local rest="$3" split=$'\001'
  pump_reset
  rm -f "$tmp/req" "$tmp/gdb-out" "$tmp/tail" && mkfifo "$tmp/req" "$tmp/gdb-out"
  QNX_MAC_DEBUG_TAIL="$tmp/tail" perl "$input_pump" mi2 c12 "$tmp/gdb-out" <"$tmp/req" >"$tmp/gdb-in" 3>"$tmp/out" &
  local pump=$!
  exec 5>"$tmp/req" 6>"$tmp/gdb-out"
  printf '%s' "${ending_start:-}" >&5
  printf '%s' "$1" >&6
  sleep 0.3
  printf '%s' "$2" >&5
  sleep 0.5
  while [[ "$rest" == *"$split"* ]]; do
    printf '%s' "${rest%%"$split"*}" >&6
    rest="${rest#*"$split"}"
    sleep 0.3
  done
  printf '%s' "$rest" >&6
  sleep "${4:-0.3}"
  ending_before_eof="$(cat "$tmp/docker-signals" 2>/dev/null | grep -c '^signal INT c12')"
  exec 5>&-
  sleep "${5:-0.5}"
  exec 6>&-
  wait "$pump"
  ending_signals="$(cat "$tmp/docker-signals" 2>/dev/null | grep -c '^signal INT c12')"
}
at_break=$'*stopped,reason="breakpoint-hit",bkptno="1",thread-id="2",stopped-threads="all"\n(gdb) \n'
gone=$'5^exit\n=thread-group-exited,id="i1"\n'
ending "$at_break" $'5-gdb-exit\n' "$gone"
check "ending, the program stopped: -gdb-exit and end-of-file signal nothing" 0 "$ending_signals"
check "ending, the program stopped: -gdb-exit passes" "5-gdb-exit" "$(cat "$tmp/gdb-in")"
check "ending: GDB's last lines are kept for a crash" "$(printf '%s\n' '*stopped,reason="breakpoint-hit",bkptno="1",thread-id="2",stopped-threads="all"' '(gdb) ' 5^exit '=thread-group-exited,id="i1"')" \
  "$(cat "$tmp/tail")"
ending $'1^running\n*running,thread-id="all"\n(gdb) \n' $'5-gdb-exit\n' "$stop0"$'\n'"$gone"
check "ending, the program running: one signal, at the request" "1 1" "$ending_before_eof $ending_signals"
check "ending, the program running: the stop says SIGINT" "$stop_int" "$(grep -F '*stopped' "$tmp/out")"
ending "$at_break" $'3-exec-continue\n5-gdb-exit\n' $'3^running\n*running,thread-id="all"\n'
check "ending just after a resume: the signal waits for its ^running, and comes with it" "1 1" "$ending_before_eof $ending_signals"
# GDB's ^running and *running each split across reads: the part before the line's end reaches the
# editor at once, and the whole line still tells that the program runs.
ending "$at_break" $'3-exec-continue\n5-gdb-exit\n' $'3^run\001ning\n*runn\001ing,thread-id="all"\n'
check "ending, the resume's records split across reads: one signal, at the request" "1 1" "$ending_before_eof $ending_signals"
check "ending, the resume's records split across reads: the editor gets them whole" \
  "$(printf '%s\n' '3^running' '*running,thread-id="all"')" "$(grep -F 'running' "$tmp/out")"
ending "$at_break" '' ''
check "end-of-file, the program stopped: no signal" 0 "$ending_signals"
ending $'*running,thread-id="all"\n' '' ''
check "end-of-file, the program running: one signal" 1 "$ending_signals"
ending $'*running,thread-id="all"\n' $'5-gdb-exit\n' $'*running,thread-id="all"\n'
check "ending: one signal until the program stops again" "1 1" "$ending_before_eof $ending_signals"
# A stop resets that: a program resumed after it (by a command already queued, say) gets its own.
ending $'*running,thread-id="all"\n' $'5-gdb-exit\n' "$stop0"$'\n*running,thread-id="all"\n'
check "ending: the program resumed after the stop: a signal again" "2 2" "$ending_before_eof $ending_signals"
# An interrupt asked for just before the request to end, in the same write, while the program runs: its
# stop lets GDB read the request, and a second SIGINT could reach GDB as it ends the session.
ending $'*running,thread-id="all"\n' $'11-exec-interrupt\n12-gdb-exit\n' "$stop0"$'\n11^done\n12^exit\n'
check "ending after -exec-interrupt: one signal, the interrupt's" "1 1" "$ending_before_eof $ending_signals"
check "ending after -exec-interrupt: the stop says SIGINT" "$stop_int" "$(grep -F '*stopped' "$tmp/out")"
check "ending after -exec-interrupt: both requests reach GDB, after qnx-mac's command" "${own}8-gdb-set confirm off|11-gdb-set confirm off|12-gdb-exit|" "$(tr '\n' '|' <"$tmp/gdb-in")"
# An interrupt asked for while the program was stopped is never answered by a stop, and gets no signal,
# but GDB answers the command of qnx-mac's own after it: a request to end while the program runs later
# signals GDB at once.
ending "$at_break" $'7-exec-interrupt\n3-exec-continue\n5-gdb-exit\n' "${own}8^done"$'\n7^done\n3^running\n*running,thread-id="all"\n'
check "ending, an interrupt asked for with the program stopped: none for it, and the end signals GDB at once" "1 1" "$ending_before_eof $ending_signals"
lacks "an interrupt: the editor doesn't get the reply to qnx-mac's command" "${own}8" "$tmp/out"
contains "an interrupt: the editor gets its own reply" "7^done" "$tmp/out"
# GDB loses a SIGINT now and then (a program that starts and ends threads all the time): while the
# program runs and the interrupt hasn't been answered, GDB is signalled again every 3 seconds; never
# once it has stopped the program or read a command.
ending $'1^running\n*running,thread-id="all"\n(gdb) \n' $'5-gdb-exit\n' '' 7
check "ending, the interrupt lost: GDB signalled again every 3 seconds" "3 3" "$ending_before_eof $ending_signals"
ending $'*running,thread-id="all"\n' '' '' 0.3 7
check "end-of-file, the interrupt lost: GDB signalled again every 3 seconds" "3" "$ending_signals"
ending $'1^running\n*running,thread-id="all"\n(gdb) \n' $'5-gdb-exit\n' "$stop0"$'\n(gdb) \n' 5
check "ending, the stop came: no signal after it" "1 1" "$ending_before_eof $ending_signals"
ending $'1^running\n*running,thread-id="all"\n(gdb) \n' $'5-gdb-exit\n' $'1019^done,reason="signal-received",signal-name="0",thread-id="1"\n(gdb) \n' 5
check "ending, a stop in a command's reply: no signal after it" "1 1" "$ending_before_eof $ending_signals"
ending $'*running,thread-id="all"\n'"$stop0"$'\n5^exit\n' '' $'*running,thread-id="all"\n'
check "ending: never after GDB's ^exit" 0 "$ending_signals"
# A stop that GDB reports in the reply to a command, with no *stopped record: GDB reads commands, so a
# request to end needs no signal, which would reach GDB as it ends the session.
ending $'1^running\n*running,thread-id="all"\n(gdb) \n1019^done,reason="signal-received",signal-name="0",thread-id="1"\n(gdb) \n' $'5-gdb-exit\n' "$gone"
check "ending after a stop in a command's reply: no signal" 0 "$ending_signals"
ending $'1^running\n*running,thread-id="all"\n(gdb) \n1020^error,msg="Process 77 has no active threads!"\n(gdb) \n' '' ''
check "end-of-file after an error reply while running: no signal" 0 "$ending_signals"
# GDB writes its crash message in pieces: the lines kept for qnx-mac's message are read whole, GDB's
# lines about the crash first, then its last 6 lines.
ending $'&"/x/infrun.c:6265: internal-error: finish_step_over: Assertion failed.\\n"\n(gdb) \n&"Fatal s' '' \
  $'ignal: "\n&"Aborted"\n&"a"\n&"b"\n&"c"\n&"d"\n&"e"\n&"f"\n'
check "a crash's lines: GDB's message about it, then its last lines" \
  "$(printf '%s\n' '&"/x/infrun.c:6265: internal-error: finish_step_over: Assertion failed.\n"' '&"Fatal signal: "' '&"a"' '&"b"' '&"c"' '&"d"' '&"e"' '&"f"')" \
  "$(cat "$tmp/tail")"
# GDB may stay after it crashed until it reads another line (README, "When GDB crashes"): seen in its
# replies, it gets a harmless command of qnx-mac's own at once (and the end of its input later, which
# the session tests above check), and no SIGINT to end the session.
check "a fatal signal: GDB gets a command of qnx-mac's own" "${own}5-list-features" "$(cat "$tmp/gdb-in")"
internal=$'&"/x/infrun.c:6265: internal-error: finish_step_over: Assertion failed.\\nA problem internal to GDB has been detected,\\nfurther debugging may prove unreliable."\n&"\\n"\n'
ending $'*running,thread-id="all"\n'"$internal"$'&"Recursive internal problem.\\n"\n' $'5-gdb-exit\n' ''
check "an internal error GDB quits for: GDB gets a command of qnx-mac's own" "${own}5-list-features|5-gdb-exit|" "$(tr '\n' '|' <"$tmp/gdb-in")"
check "a crash: no SIGINT to end the session" 0 "$ending_signals"
ending "$internal" '' $'&"A fatal error internal to GDB has been detected, further\\ndebugging is not possible.  GDB will now terminate.\\n\\n"\n'
check "GDB's last words after a crash: GDB gets a command of qnx-mac's own" "${own}5-list-features" "$(cat "$tmp/gdb-in")"
# What only looks like it: GDB's echo of a command typed in an editor's console, the program's output
# (target records) and GDB's console output, an internal error alone, and the line it would quit with
# without the internal error. A normal session never matches.
ending "$internal" $'5-break-list\n' '&"Fatal signal: \n"'$'\n''@"Fatal signal: "'$'\n''~"Fatal signal: "'$'\n'\
'&"A fatal error internal to GDB has been detected\n"'$'\n''@"A fatal error internal to GDB has been detected, further\ndebugging is not possible.  GDB will now terminate.\n\n"'$'\n'
check "a crash's look-alikes: nothing for GDB" "5-break-list" "$(cat "$tmp/gdb-in")"
ending "$at_break" '' $'&"Recursive internal problem.\\n"\n'
check "a crash's look-alikes: no internal error before GDB's line" "" "$(cat "$tmp/gdb-in")"

# The kill before the end of a session, for a program GDB started: GDB reads it with the program
# stopped, as it reads -gdb-exit, so a running program still gets one SIGINT, and no SIGINT goes to GDB
# once it has answered the kill (one landing as GDB kills or detaches crashes it). ending_start is the
# editor's command that started the program, sent before the requests.
ending_start=$'1-exec-run\n'
ending "$at_break" $'5-gdb-exit\n' "${own}6^done"$'\n(gdb) \n'"$gone"
check "kill at the end, the program stopped: the kill, then -gdb-exit, and no signal" "1-exec-run|${own}6kill|5-gdb-exit|0" \
  "$(tr '\n' '|' <"$tmp/gdb-in")$ending_signals"
lacks "kill at the end: the editor doesn't get the kill's reply" "${own}6" "$tmp/out"
ending $'1^running\n*running,thread-id="all"\n(gdb) \n' $'5-gdb-exit\n' "$stop0"$'\n'"${own}6^done"$'\n'"$gone"
check "kill at the end, the program running: one signal, at the request" "1 1" "$ending_before_eof $ending_signals"
check "kill at the end, the program running: the kill goes before -gdb-exit" "1-exec-run|${own}6kill|5-gdb-exit|" "$(tr '\n' '|' <"$tmp/gdb-in")"
ending $'*running,thread-id="all"\n' '' ''
check "kill at the end of the input: the program running: one signal, and the kill" "1|1-exec-run|${own}6kill|" "$ending_signals|$(tr '\n' '|' <"$tmp/gdb-in")"
# GDB said the program runs after it answered the kill: still no SIGINT.
ending $'*running,thread-id="all"\n' $'5-gdb-exit\n' "$stop0"$'\n'"${own}6^done"$'\n*running,thread-id="all"\n'
check "kill at the end: no signal after GDB's reply to the kill" "1 1" "$ending_before_eof $ending_signals"
# Each way to start a program, and each way to attach or detach after it: the last one decides.
started_by() {  # Usage: started_by <editor's commands> <GDB's input expected after them at -gdb-exit>
  ending_start="$1"$'\n'
  ending "$at_break" $'5-gdb-exit\n' "$gone"
  check "${3:-}: ${1//$'\n'/, then }" "$(printf '%s\n' "$1" | tr '\n' '|')$2" "$(tr '\n' '|' <"$tmp/gdb-in")"
}
for start in '1-exec-run' '1-exec-run --start' 'run' 'r' 'start' 'starti' '1run 7' \
  '1-interpreter-exec console "run"' '1-interpreter-exec --thread 1 console "start"' '-interpreter-exec console "r 5"' \
  $'1-target-attach 77\n2-exec-run'; do
  started_by "$start" "${own}6kill|5-gdb-exit|" "kill at the end, started with"
done
for start in '1-target-attach 77' 'attach 77' 'at 77' '1-interpreter-exec console "attach 77"' \
  $'1-exec-run\n2-target-attach 77' $'1-exec-run\n2-target-detach' $'run\ndetach' $'1-exec-run\n2-interpreter-exec console "detach"' \
  '1-exec-running' '1-run' 'runner' '1-interpreter-exec console "print run"' '1-interpreter-exec mi "-exec-continue"'; do
  started_by "$start" "5-gdb-exit|" "no kill at the end"
done
ending_start=""
ending "$at_break" $'5-gdb-exit\n' "$gone"
check "no program started, an attached process or a core: no kill" "5-gdb-exit|" "$(tr '\n' '|' <"$tmp/gdb-in")"

# -thread-info while the program runs: GDB answers it only after the next stop, and VS Code's debugger,
# which learns the threads from that reply, listed none, so it never sent a pause. The pump answers it
# from the threads GDB reported, as running, and drops GDB's late reply; with the program stopped, GDB
# answers. Usage: threads_pump <step>...: each step is g:<GDB's lines>, r:<requests> or s:<seconds>,
# with 0.2 seconds after each g and r. GDB's input goes to $tmp/gdb-in, the editor's side to $tmp/out.
threads_pump() {
  local step
  pump_reset
  rm -f "$tmp/req" "$tmp/gdb-out" && mkfifo "$tmp/req" "$tmp/gdb-out"
  perl "$input_pump" mi2 c13 "$tmp/gdb-out" <"$tmp/req" >"$tmp/gdb-in" 3>"$tmp/out" &
  local pump=$!
  exec 5>"$tmp/req" 6>"$tmp/gdb-out"
  for step in "$@"; do
    case "$step" in
      g:*) printf '%s' "${step#g:}" >&6; sleep 0.2 ;;
      r:*) printf '%s' "${step#r:}" >&5; sleep 0.2 ;;
      s:*) sleep "${step#s:}" ;;
    esac
  done
  exec 5>&- 6>&-
  wait "$pump"
}
lines() { printf '%s\n' "$@"; }
# What GDB says as it starts a program with two threads: GDB's id, then QNX's thread id.
started2="$(lines "$started" '=thread-created,id="1",group-id="i1"' '~"[New pid 77 tid 1]\n"' '2^running' \
  '*running,thread-id="all"' '(gdb) ' '=thread-created,id="2",group-id="i1"' '~"[New pid 77 tid 5]\n"')"$'\n'
real1='{id="1",target-id="pid 77 tid 1",details="STOPPED",frame={level="0",addr="0x0000000078050700",func="TimerTimeout",args=[],arch="aarch64"},state="stopped"}'
real2='{id="2",target-id="pid 77 tid 5",details="STOPPED",frame={level="0",addr="0x00000000100c0a00",func="loop",args=[{name="arg",value="0x0"}],arch="aarch64"},state="stopped"}'
run1='{id="1",target-id="Thread 1",state="running"}'
run2='{id="2",target-id="Thread 5",state="running"}'
# GDB gets each -thread-info under a token of qnx-mac's own, which holds the editor's: ti <editor's token>.
ti() { if [[ -z "${1:-}" ]]; then printf '%s70' "$own"; else printf '%s71%s' "$own" "$1"; fi; }
threads_pump "g:$started2" r:$'3-thread-info\n4-thread-info 2\n-thread-info\n9-thread-info --thread 1 1\n' \
  "g:$stop0"$'\n(gdb) \n'"$(ti 3)^done,threads=[$real1,$real2],current-thread-id=\"1\""$'\n(gdb) \n'"$(ti 4)^done,threads=[$real2]"$'\n(gdb) \n'"$(ti)^done,threads=[$real1,$real2],current-thread-id=\"1\""$'\n(gdb) \n'"$(ti 9)^done,threads=[$real1]"$'\n(gdb) \n' \
  r:$'6-thread-info\n' "g:$(ti 6)^done,threads=[$real1,$real2],current-thread-id=\"1\""$'\n'
check "running: every thread, named as GDB's own replies name them" "3^done,threads=[$run1,$run2],current-thread-id=\"1\"" "$(grep '^3\^' "$tmp/out")"
check "running: one thread" "4^done,threads=[$run2]" "$(grep '^4\^' "$tmp/out")"
check "running: no token" "^done,threads=[$run1,$run2],current-thread-id=\"1\"" "$(grep '^\^done,threads' "$tmp/out")"
check "running: one thread, with MI's --thread" "9^done,threads=[$run1]" "$(grep '^9\^' "$tmp/out")"
check "running: GDB's late replies, after the stop, are dropped: 4 answers here, and GDB's reply to 6" 5 "$(grep -c '^[0-9]*\^done,threads' "$tmp/out" | tr -d ' ')"
check "running: answered at once, before the stop" "3^ *stopped" "$(grep -oE '^(3\^|\*stopped)' "$tmp/out" | tr '\n' ' ' | sed 's/ $//')"
check "stopped: GDB answers, with the editor's token" "6^done,threads=[${real1//pid 77 tid /Thread },${real2//pid 77 tid /Thread }],current-thread-id=\"1\"" "$(grep '^6\^' "$tmp/out")"
check "every request reaches GDB, under qnx-mac's token" "$(ti 3)-thread-info|$(ti 4)-thread-info 2|$(ti)-thread-info|$(ti 9)-thread-info --thread 1 1|$(ti 6)-thread-info|" "$(tr '\n' '|' <"$tmp/gdb-in")"
lacks "the editor never sees qnx-mac's tokens" "$own" "$tmp/out"
# A request sent with a command that resumes the program: GDB answers neither until the next stop, so
# the request is answered at the resume's ^running, and GDB's late reply dropped.
threads_pump "g:$started2" "g:$stop0"$'\n(gdb) \n' r:$'7-exec-continue\n8-thread-info\n' g:$'7^running\n*running,thread-id="all"\n(gdb) \n' \
  "g:$stop0"$'\n'"$(ti 8)^done,threads=[$real1,$real2],current-thread-id=\"1\""$'\n'
check "a request just after a resume: answered at its ^running" "7^running|8^done,threads=[$run1,$run2],current-thread-id=\"1\"|*running,thread-id=\"all\"" \
  "$(grep -E '^(7|8)\^|^\*running' "$tmp/out" | tail -3 | tr '\n' '|' | sed 's/|$//')"
check "a request just after a resume: GDB's late reply dropped" "8^done,threads=[$run1,$run2],current-thread-id=\"1\"" "$(grep '^8\^' "$tmp/out")"
# A request GDB answered before the program resumed is not answered again.
threads_pump "g:$started2" "g:$stop0"$'\n(gdb) \n' r:$'8-thread-info\n7-exec-continue\n' "g:$(ti 8)^done,threads=[$real1]"$'\n7^running\n*running,thread-id="all"\n'
check "a request GDB answered before a resume: once" "8^done,threads=[${real1//pid 77 tid /Thread }]" "$(grep '^8\^' "$tmp/out")"
# A token the editor uses twice: the first answered here while the program ran, the second by GDB.
threads_pump "g:$started2" r:$'5-thread-info\n' "g:$stop0"$'\n' r:$'5-thread-info\n' \
  "g:$(ti 5)^done,threads=[$real1,$real2]"$'\n'"$(ti 5)^done,threads=[$real2]"$'\n'
check "a token used twice: the answer here, then GDB's reply to the second" "5^done,threads=[$run1,$run2],current-thread-id=\"1\"|5^done,threads=[${real2//pid 77 tid /Thread }]" \
  "$(grep '^5\^' "$tmp/out" | tr '\n' '|' | sed 's/|$//')"
# The editor's token on another command while the program runs, then on -thread-info: that command's
# error is GDB's to give, and the thread list comes once.
threads_pump "g:$started2" r:$'5-data-evaluate-expression nosuch\n5-thread-info\n' \
  "g:$stop0"$'\n5^error,msg="No symbol \\"nosuch\\" in current context."\n'"$(ti 5)^done,threads=[$real1,$real2]"$'\n'
check "a token reused for another command: its error, and one thread list" \
  "5^done,threads=[$run1,$run2],current-thread-id=\"1\"|5^error,msg=\"No symbol \\\"nosuch\\\" in current context.\"" \
  "$(grep '^5\^' "$tmp/out" | tr '\n' '|' | sed 's/|$//')"
# No token, a thread that doesn't exist, while the program runs: the error GDB gives, once.
threads_pump "g:$started2" r:$'-thread-info --thread 99\n' "g:$stop0"$'\n'"$(ti)^error,msg=\"Invalid thread id: 99\""$'\n'
check "running: --thread naming no thread: GDB's error, once" '^error,msg="Invalid thread id: 99"' "$(grep '^\^' "$tmp/out")"
# No token, an error with the program stopped: passed on, and nothing more at the next resume or stop.
threads_pump "g:$started2" "g:$stop0"$'\n(gdb) \n' r:$'-thread-info --thread 99\n' "g:$(ti)^error,msg=\"Invalid thread id: 99\""$'\n(gdb) \n' \
  r:$'7-exec-continue\n' g:$'7^running\n*running,thread-id="all"\n(gdb) \n' "g:$stop0"$'\n(gdb) \n' r:$'-thread-info\n' \
  "g:$(ti)^done,threads=[$real1,$real2],current-thread-id=\"1\""$'\n(gdb) \n'
check "stopped, no token: GDB's error, then nothing at the resume, then GDB's reply at the next stop" \
  "2^running|^error,msg=\"Invalid thread id: 99\"|7^running|^done,threads=[${real1//pid 77 tid /Thread },${real2//pid 77 tid /Thread }],current-thread-id=\"1\"" \
  "$(grep '^[0-9]*\^' "$tmp/out" | tr '\n' '|' | sed 's/|$//')"
# Arguments GDB refuses or this side doesn't read (--frame without --thread, two threads): GDB answers.
threads_pump "g:$started2" r:$'3-thread-info --frame 0\n4-thread-info 1 2\n' "g:$stop0"$'\n' \
  "g:$(ti 3)^error,msg=\"Cannot specify --frame without --thread\""$'\n'"$(ti 4)^error,msg=\"Invalid MI command\""$'\n'
check "arguments left to GDB: its replies, after the stop" \
  "2^running|*stopped|3^error,msg=\"Cannot specify --frame without --thread\"|4^error,msg=\"Invalid MI command\"" \
  "$(grep -E '^[0-9]*\^|^\*stopped' "$tmp/out" | sed 's/^\*stopped.*/*stopped/' | tr '\n' '|' | sed 's/|$//')"
# GDB's late reply split across reads is still dropped whole.
late="$(ti 3)^done,threads=[$real1,$real2],current-thread-id=\"1\""
threads_pump "g:$started2" r:$'3-thread-info\n' "g:$stop0"$'\n'"${late:0:40}" "g:${late:40}"$'\n'
check "a late reply split across reads: dropped" "3^done,threads=[$run1,$run2],current-thread-id=\"1\"" "$(grep '^3\^' "$tmp/out")"
# A thread that ended, and one GDB hasn't named yet: the answer waits for its name, a moment.
threads_pump "g:$started2" g:$'=thread-exited,id="2",group-id="i1"\n=thread-created,id="3",group-id="i1"\n' r:$'12-thread-info\n' \
  g:$'~"[New pid 77 tid 2]\\n"\n'
check "a thread that ended is left out; one named a moment later is in" "12^done,threads=[$run1,{id=\"3\",target-id=\"Thread 2\",state=\"running\"}],current-thread-id=\"1\"" \
  "$(grep '^12\^' "$tmp/out")"
threads_pump "g:$started2" g:$'=thread-created,id="3",group-id="i1"\n' r:$'12-thread-info\n' s:1.5
check "a thread GDB never names is left out, after a second" "12^done,threads=[$run1,$run2],current-thread-id=\"1\"" "$(grep '^12\^' "$tmp/out")"
# GDB's own reply names a thread too; the program's end forgets its threads.
threads_pump "g:$started2" g:$'=thread-created,id="3",group-id="i1"\n'"$stop0"$'\n' r:$'6-thread-info\n' \
  "g:$(ti 6)^done,threads=[$real1,{id=\"3\",target-id=\"pid 77 tid 4\",state=\"stopped\"}]"$'\n' g:$'10^running\n' r:$'11-thread-info\n' \
  g:$'=thread-group-exited,id="i1",exit-code="0"\n' r:$'13-thread-info\n'
check "a thread named in GDB's own reply" "11^done,threads=[$run1,$run2,{id=\"3\",target-id=\"Thread 4\",state=\"running\"}],current-thread-id=\"1\"" "$(grep '^11\^' "$tmp/out")"
check "the program's end: no threads" "13^done,threads=[]" "$(grep '^13\^' "$tmp/out")"
# A thread GDB lists at a stop with no address has ended (GDB on QNX reports no thread exited while the
# program runs): it is left out of GDB's reply, and of the answers while the program runs after it;
# and GDB's current thread, if it was that one, is named by neither.
ended2='{id="2",target-id="pid 77 tid 5",details="STOPPED",frame={level="0",addr="<unavailable>",func="??",args=[],arch="aarch64"},state="stopped"}'
threads_pump "g:$started2" "g:${stop0/thread-id=\"1\"/thread-id=\"2\"}"$'\n(gdb) \n' r:$'6-thread-info\n' \
  "g:$(ti 6)^done,threads=[$real1,$ended2],current-thread-id=\"2\""$'\n(gdb) \n' r:$'7-exec-continue\n' \
  g:$'7^running\n*running,thread-id="all"\n(gdb) \n' r:$'8-thread-info\n'
check "an ended thread: left out at the stop, with GDB's current thread that was it" "6^done,threads=[${real1//pid 77 tid /Thread }]" "$(grep '^6\^' "$tmp/out")"
check "an ended thread: still left out while the program runs, and not the current thread" "8^done,threads=[$run1],current-thread-id=\"1\"" "$(grep '^8\^' "$tmp/out")"
# A thread id used again: QNX gives a new thread the id of one that ended, GDB takes it for the old one
# (it warns, and reports no thread created), and a stop in it named a thread that VS Code's debugger
# had been told was gone: "Failed to find thread 2 for break event", and the session ended. The editor
# is told of the thread again, as GDB tells of a new one: after GDB's warning, or else before the stop.
reused=$'&"warning: Thread pid 77 tid 5 already exists!\\n"'
hit2='*stopped,reason="breakpoint-hit",disp="keep",bkptno="1",frame={addr="0x00000000100c0aa4",func="brief",args=[]},thread-id="2",stopped-threads="all"'
created2='=thread-created,id="2",group-id="i1"'
# The thread left out at a stop: the stop, the list without it, and a continue.
hidden2=("g:$started2" "g:$stop0"$'\n(gdb) \n' r:$'6-thread-info\n' "g:$(ti 6)^done,threads=[$real1,$ended2],current-thread-id=\"1\""$'\n(gdb) \n'
  r:$'7-exec-continue\n' g:$'7^running\n*running,thread-id="all"\n(gdb) \n')
threads_pump "${hidden2[@]}" "g:$reused"$'\n' r:$'8-thread-info\n' "g:$hit2"$'\n(gdb) \n'
check "a thread id used again: the editor is told of the thread after GDB's warning, once" \
  "$reused|$created2|8^done,threads=[$run1,$run2],current-thread-id=\"1\"|$hit2" \
  "$(sed -n '/already exists/,$p' "$tmp/out" | grep -v '^(gdb)' | tr '\n' '|' | sed 's/|$//')"
threads_pump "${hidden2[@]}" "g:$hit2"$'\n(gdb) \n'
check "a thread id used again, with no warning: the editor is told of it just before the stop" "$created2|$hit2" \
  "$(sed -n '/^7\^running/,$p' "$tmp/out" | grep -E '^(=thread-created|\*stopped)' | tr '\n' '|' | sed 's/|$//')"
check "a thread id used again: GDB's own record and qnx-mac's, nothing more" 2 "$(grep -c "^$created2\$" "$tmp/out")"
# A thread that a later list of GDB's names is alive for the editor from that list: no record then.
threads_pump "${hidden2[@]}" "g:$stop0"$'\n(gdb) \n' r:$'9-thread-info\n' "g:$(ti 9)^done,threads=[$real1,$real2]"$'\n(gdb) \n' \
  r:$'10-exec-continue\n' g:$'10^running\n*running,thread-id="all"\n(gdb) \n' "g:$reused"$'\n' "g:$hit2"$'\n(gdb) \n'
check "a thread listed again by GDB: no record of qnx-mac's" 1 "$(grep -c "^$created2\$" "$tmp/out")"
# A thread the editor never saw left out, a thread id GDB takes again, and a stop in that thread: no
# record either; nor once the program has ended, for a thread left out before.
threads_pump "g:$started2" "g:$reused"$'\n' "g:$hit2"$'\n(gdb) \n'
check "a thread never left out: no record of qnx-mac's" 1 "$(grep -c "^$created2\$" "$tmp/out")"
threads_pump "${hidden2[@]}" g:$'=thread-group-exited,id="i1",exit-code="0"\n' "g:$reused"$'\n' "g:$hit2"$'\n(gdb) \n'
check "a thread left out before the program ended: no record of qnx-mac's" 1 "$(grep -c "^$created2\$" "$tmp/out")"
# GDB's late reply, which the editor never gets, tells it of no thread ended.
threads_pump "g:$started2" r:$'8-thread-info\n' "g:$stop0"$'\n'"$(ti 8)^done,threads=[$real1,$ended2]"$'\n(gdb) \n' \
  r:$'7-exec-continue\n' g:$'7^running\n*running,thread-id="all"\n(gdb) \n' "g:$hit2"$'\n(gdb) \n'
check "a thread left out of a reply the editor never got: no record of qnx-mac's" 1 "$(grep -c "^$created2\$" "$tmp/out")"
# Two processes: a QNX thread id is the process's own, so GDB's warning names the thread of one process
# only, and the thread group of a thread left out is its process's.
started_two="$(lines "$started" '=thread-group-started,id="i2",pid="88"' '=thread-created,id="1",group-id="i1"' '~"[New pid 77 tid 1]\n"' \
  '=thread-created,id="2",group-id="i2"' '~"[New pid 88 tid 1]\n"' '2^running' '*running,thread-id="all"' '(gdb) ')"$'\n'
created3='=thread-created,id="3",group-id="i2"'
ended3='{id="3",target-id="pid 88 tid 4",details="STOPPED",frame={level="0",addr="<unavailable>",func="??",args=[],arch="aarch64"},state="stopped"}'
two1='{id="1",target-id="pid 77 tid 1",details="STOPPED",frame={level="0",addr="0x0000000078050700",func="TimerTimeout",args=[],arch="aarch64"},state="stopped"}'
two2='{id="2",target-id="pid 88 tid 1",details="STOPPED",frame={level="0",addr="0x0000000078050700",func="TimerTimeout",args=[],arch="aarch64"},state="stopped"}'
hidden3=(r:$'6-thread-info\n' "g:$(ti 6)^done,threads=[$two1,$two2,$ended3],current-thread-id=\"1\""$'\n(gdb) \n'
  r:$'7-exec-continue\n' g:$'7^running\n*running,thread-id="all"\n(gdb) \n')
threads_pump "g:$started_two" "g:$created3"$'\n~"[New pid 88 tid 4]\\n"\n' "g:$stop0"$'\n(gdb) \n' "${hidden3[@]}" \
  g:$'&"warning: Thread pid 77 tid 4 already exists!\\n"\n' s:0.2
check "two processes: GDB's warning for another process's thread id: no record of qnx-mac's" 1 "$(grep -c "^$created3\$" "$tmp/out")"
threads_pump "g:$started_two" "g:$created3"$'\n~"[New pid 88 tid 4]\\n"\n' "g:$stop0"$'\n(gdb) \n' "${hidden3[@]}" \
  g:$'&"warning: Thread pid 88 tid 4 already exists!\\n"\n' s:0.2
check "two processes: GDB's warning for the thread's own process: the editor is told of it again" 2 "$(grep -c "^$created3\$" "$tmp/out")"
# A thread that GDB never reported created, seen first in a list: its group is its process's.
threads_pump "g:$started_two" "g:$stop0"$'\n(gdb) \n' "${hidden3[@]}" g:$'&"warning: Thread pid 88 tid 4 already exists!\\n"\n' s:0.2
check "two processes: a thread first seen in a list is told of again in its process's group" "$created3" \
  "$(grep '^=thread-created,id="3"' "$tmp/out")"
# A pause that GDB lost: signalled again every 3 seconds while the program runs, until it stops; an
# interrupt asked for with the program stopped is no pause, once GDB has answered qnx-mac's command
# after it; and an interrupt asked for with a resume, which GDB reads first, is one.
pump_signals() { cat "$tmp/docker-signals" 2>/dev/null | grep -c '^signal INT c13'; }
# A stop that GDB reports in the reply to a command, with no *stopped record (see below).
odd_stop='1019^done,reason="signal-received",signal-name="0",signal-meaning="Signal 0",frame={addr="0x0000000078050700",func="TimerTimeout",args=[]},thread-id="1"'
threads_pump "g:$started2" r:$'7-exec-interrupt\n' s:6.5 "g:$stop0"$'\n'"${own}8^done"$'\n7^done\n(gdb) \n' s:4
check "a lost pause: signalled again every 3 seconds, and not after the stop" 3 "$(pump_signals)"
check "a lost pause: the stop says SIGINT" "$stop_int" "$(grep -F '*stopped' "$tmp/out")"
check "a lost pause: GDB gets qnx-mac's command, then the editor's" "${own}8-gdb-set confirm off|7-gdb-set confirm off|" "$(tr '\n' '|' <"$tmp/gdb-in")"
# The editor's pause asked again while GDB's SIGINT for it is on its way (VS Code's debugger asks again
# after 3 seconds, as qnx-mac sends it again): no SIGINT of its own. On QNX, the editor's request and
# qnx-mac's re-send reached GDB 1 ms apart, and GDB gave up the program. Every SIGINT is at least 3
# seconds after the one before, while no stop has come; a pause after a stop is signalled at once.
pump_gaps() {  # the seconds between GDB's SIGINTs, in tenths (rounded down)
  grep '^signal INT c13 ' "$tmp/docker-signals" 2>/dev/null | awk 'NR > 1 { printf "%s%d", sep, int(($4 - t) * 10); sep = " " } { t = $4 }'
}
threads_pump "g:$started2" r:$'7-exec-interrupt\n' s:0.8 r:$'8-exec-interrupt\n' s:2.4 r:$'9-exec-interrupt\n' s:0.5
check "a pause asked again while its SIGINT is on its way: none of its own, the re-send 3 seconds after the first" \
  "2 3" "$(pump_signals) $(pump_gaps | awk '{ print int($1 / 10 + 0.5) }')"
check "a pause asked again: GDB gets qnx-mac's command and the editor's for each" \
  "${own}8-gdb-set confirm off|7-gdb-set confirm off|${own}8-gdb-set confirm off|8-gdb-set confirm off|${own}8-gdb-set confirm off|9-gdb-set confirm off|" \
  "$(tr '\n' '|' <"$tmp/gdb-in")"
threads_pump "g:$started2" r:$'7-exec-interrupt\n' s:0.5 "g:$stop0"$'\n'"${own}8^done"$'\n7^done\n(gdb) \n' \
  r:$'8-exec-continue\n' g:$'8^running\n*running,thread-id="all"\n(gdb) \n' r:$'9-exec-interrupt\n' s:0.5
check "a pause after a stop and a resume: signalled at once" "2 1" "$(pump_signals) $(pump_gaps | awk '{ print int($1 / 10 + 0.5) }')"
# The editor's pause asked again just after the stop that the re-send brought (the two crossed): GDB has
# stopped the program and reads the request, so it gets no SIGINT at its prompt, nor at the next resume.
threads_pump "g:$started2" r:$'7-exec-interrupt\n' s:2.9 "g:$stop0"$'\n(gdb) \n' r:$'8-exec-interrupt\n' \
  "g:${own}8^done"$'\n7^done\n'"${own}8^done"$'\n8^done\n(gdb) \n' r:$'9-exec-continue\n' g:$'9^running\n*running,thread-id="all"\n(gdb) \n' s:3.5
check "a pause asked again just after the stop: no signal at GDB's prompt, nor after the resume" 2 "$(pump_signals)"
check "a pause asked again just after the stop: it gets its reply" "8^done" "$(grep '^8\^' "$tmp/out")"
# The same pause asked for after a resume that GDB hasn't reported yet: signalled once GDB says the
# program runs.
threads_pump "g:$started2" r:$'7-exec-interrupt\n' s:0.5 "g:$stop0"$'\n'"${own}8^done"$'\n7^done\n(gdb) \n' \
  r:$'8-exec-continue\n9-exec-interrupt\n' s:0.5 g:$'8^running\n*running,thread-id="all"\n(gdb) \n' "g:$stop0"$'\n'"${own}8^done"$'\n9^done\n(gdb) \n' s:3.5
check "a pause after a resume GDB hasn't reported: signalled at its ^running, once" 2 "$(pump_signals)"
check "a pause after a resume GDB hasn't reported: the stop says SIGINT" "$stop_int|$stop_int" "$(grep -F '*stopped' "$tmp/out" | tr '\n' '|' | sed 's/|$//')"
threads_pump "g:$started2" "g:$stop0"$'\n(gdb) \n' r:$'7-exec-interrupt\n' "g:${own}8^done"$'\n7^done\n(gdb) \n' \
  r:$'8-exec-continue\n' g:$'8^running\n*running,thread-id="all"\n(gdb) \n' s:4
check "an interrupt asked for with the program stopped: no signal, nor after a later resume" 0 "$(pump_signals)"
threads_pump "g:$started2" "g:$stop0"$'\n(gdb) \n' r:$'8-exec-continue\n7-exec-interrupt\n' g:$'8^running\n*running,thread-id="all"\n(gdb) \n' s:3.5
check "an interrupt asked for with a resume, and lost: signalled again" 2 "$(pump_signals)"
threads_pump "g:$started2" r:$'7-exec-interrupt\n' "g:${odd_stop/1019/1018}"$'\n(gdb) \n' s:4
check "a pause answered by a stop in a command's reply: no signal after it" 1 "$(pump_signals)"
# A stop that GDB reports in the reply to a command, with no *stopped record (seen on QNX after "Remote
# exhausted 2 retries" as a pause stopped the program): GDB reads commands again, so it answers the
# next -thread-info itself, with the frames VS Code's debugger needs to show the stop.
threads_pump "g:$started2" r:$'1019-exec-interrupt\n' "g:$odd_stop"$'\n(gdb) \n' r:$'1020-stack-info-frame\n' \
  g:$'1020^done,frame={level="0",addr="0x0000000078050700",func="TimerTimeout"}\n(gdb) \n' r:$'1021-thread-info\n' \
  "g:$(ti 1021)^done,threads=[$real1,$real2],current-thread-id=\"1\""$'\n(gdb) \n'
check "a stop in a command's reply: GDB answers the next -thread-info, with frames" \
  "1021^done,threads=[${real1//pid 77 tid /Thread },${real2//pid 77 tid /Thread }],current-thread-id=\"1\"" "$(grep '^1021\^' "$tmp/out")"
lacks "a stop in a command's reply: no answer here says running" 'state="running"' "$tmp/out"
check "a stop in a command's reply: the editor gets it as a stop, the pause's, then the reply" \
  "*stopped,reason=\"signal-received\",signal-name=\"SIGINT\",signal-meaning=\"Interrupt\",frame={addr=\"0x0000000078050700\",func=\"TimerTimeout\",args=[]},thread-id=\"1\"|1019^done" \
  "$(grep -E '^(\*stopped|1019\^)' "$tmp/out" | tr '\n' '|' | sed 's/|$//')"
# The same stop in the reply to qnx-mac's own command after an interrupt, the first command GDB reads.
threads_pump "g:$started2" r:$'7-exec-interrupt\n' "g:${odd_stop/1019/${own}8}"$'\n(gdb) \n7^done\n(gdb) \n'
check "a stop in the reply to qnx-mac's command: the editor gets the stop, and its own reply" \
  "*stopped,reason=\"signal-received\",signal-name=\"SIGINT\",signal-meaning=\"Interrupt\",frame={addr=\"0x0000000078050700\",func=\"TimerTimeout\",args=[]},thread-id=\"1\"|7^done" \
  "$(grep -E '^(\*stopped|[0-9]+\^)' "$tmp/out" | grep -v '^2^running' | tr '\n' '|' | sed 's/|$//')"
lacks "a stop in the reply to qnx-mac's command: not qnx-mac's reply" "$own" "$tmp/out"
# The program's output in pieces: no answer goes in the middle of its line.
threads_pump "g:$started2" g:'@"partial' r:$'3-thread-info\n' g:$' output"\n'
check "no answer in the middle of a line" "@\"partial output\"|3^done,threads=[$run1,$run2],current-thread-id=\"1\"" \
  "$(grep -E '^@|^3\^' "$tmp/out" | tr '\n' '|' | sed 's/|$//')"

# A thread that ended without GDB seeing it end (QNX gave its id to a new one): GDB lists it with no
# address, which made VS Code's debugger end the session at the stop. It is left out of GDB's reply.
ended='{id="2",target-id="pid 77 tid 5",details="STOPPED",frame={level="0",addr="<unavailable>",func="??",args=[],arch="aarch64"},state="stopped"}'
quoted='{id="3",target-id="pid 77 tid 6",frame={level="0",addr="0x10",func="f",args=[{name="s",value="0x2 \"}]{\\\\\""}],arch="aarch64"},state="stopped"}'
replies mi2 '' "$(lines "1015^done,threads=[$real1,$ended,$quoted],current-thread-id=\"1\"" "16^done,threads=[$ended]")"$'\n'
check "an ended thread is left out of GDB's reply; the others are whole" \
  "$(lines "1015^done,threads=[${real1//pid 77 tid /Thread },${quoted//pid 77 tid /Thread }],current-thread-id=\"1\"" "16^done,threads=[]")" "$(cat "$tmp/out")"

# ------------------------------------------------------------------------- debug-tests.sh's flake retry
# debug-tests.sh runs a session once more only after GDB's internal error as threads step, which qnx-mac
# can't fix (README, "When GDB crashes"), never after a crash as GDB ended the session, which qnx-mac's
# own interrupt caused before: that one must fail the test. GDB writes "Fatal signal" for both.
flake() {  # Usage: flake <crash line...>: what debug-flake.py says of a result with those lines
  python3 -c 'import json, sys; json.dump({"gdb_crash": sys.argv[2:]}, open(sys.argv[1], "w"))' "$tmp/flake.json" "$@"
  python3 "$root/tests/debug-flake.py" "$tmp/flake.json"
}
fatal='&"Fatal signal: "'
terminate="stderr: terminate called after throwing an instance of 'gdb_exception_quit'"
last_words='&"A fatal error internal to GDB has been detected, further\ndebugging is not possible.  GDB will now terminate.\n\n"'
step_over='&"/builds/workspace/tools_gdb_be-800/code/gdb/infrun.c:6265: internal-error: finish_step_over: Assertion `ecs->event_thread->control.trap_expected'"'"' failed.\nA problem internal to GDB has been detected,\nfurther debugging may prove unreliable."'
resume='&"/builds/workspace/tools_gdb_be-800/code/gdb/infrun.c:2547: internal-error: resume_1: Assertion `pc_in_thread_step_range (pc, tp)'"'"' failed.\nA problem internal to GDB has been detected,\nfurther debugging may prove unreliable."'
# Five crashes at the end of a session, as GDB and qnx-mac report them: none is retried.
check "flake: a crash at the session's end, as GDB 127 on PID 1 left it" "" "$(flake "$terminate" "$fatal" "$last_words")"
check "flake: a crash at the session's end, with qnx-mac's report" "" \
  "$(flake "$terminate" "$fatal" "$last_words" "stderr: qnx-mac: GDB crashed (signal 6, SIGABRT): a fault in the SDP's GDB" "stderr: qnx-mac:   $fatal")"
check "flake: a fatal signal alone" "" "$(flake "$fatal" '&"Aborted"' "$last_words")"
check "flake: a fatal signal, GDB's last words only" "" "$(flake "$last_words")"
check "flake: an internal error, then a crash at the session's end" "" "$(flake "$step_over" "$fatal" "$terminate")"
# GDB's internal error as threads step: retried.
check "flake: finish_step_over is retried" "${step_over:0:200}" "$(flake "$step_over" "$fatal" "$last_words")"
check "flake: resume_1 is retried" "${resume:0:200}" "$(flake "$resume" "$fatal")"
check "flake: another internal error is not" "" "$(flake '&"/x/gdb/regcache.c:1: internal-error: other: Assertion failed."' "$fatal")"
check "flake: one in qnx-mac's report alone is not" "" "$(flake "stderr: qnx-mac:   $step_over")"

# ------------------------------------------------------------------------------------- the editor wrapper
wrapper="$root/bin/qnx-gdb"
mkdir -p "$tmp/wrap/bin"
wrapped() { (
  # A fake qnx-mac next to the wrapper's real file isn't possible, so its root comes from a copy.
  mkdir -p "$tmp/wrap/libexec/qnx-mac"
  cp "$root/libexec/qnx-mac/qnx-gdb" "$tmp/wrap/libexec/qnx-mac/qnx-gdb"
  ln -sf ../libexec/qnx-mac/qnx-gdb "$tmp/wrap/bin/qnx-gdb"
  cat > "$tmp/wrap/bin/qnx-mac" <<'FAKE'
#!/bin/bash
printf '[%s]\n' "$@"
FAKE
  chmod +x "$tmp/wrap/bin/qnx-mac"
  "$tmp/wrap/bin/qnx-gdb" "$@"
) }
check "the wrapper: MI, as VS Code starts it" "$(printf '[debug]\n[--interpreter]\n[mi2]\n[/p/prog]\n[a b]')" \
  "$(wrapped --interpreter=mi /p/prog "a b")"
check "the wrapper: drops VS Code's -x .gdbinit" "$(printf '[debug]\n[--interpreter]\n[mi2]\n[/p/prog]')" \
  "$(wrapped --interpreter=mi /p/prog -x /p/.gdbinit)"
check "the wrapper: DAP, as Zed starts it" "$(printf '[debug]\n[--interpreter]\n[dap]\n[--file]\n[lib.so]\n[/p/prog]')" \
  "$(wrapped -i=dap --file lib.so /p/prog)"
check "the wrapper: -x and -i after the program are the program's" \
  "$(printf '[debug]\n[--interpreter]\n[mi2]\n[/p/prog]\n[-x]\n[out.txt]\n[-v]\n[-i]\n[5]')" \
  "$(wrapped --interpreter=mi /p/prog -x out.txt -v -i 5)"
check "the wrapper: -x before the program is dropped, and VS Code's at the end" \
  "$(printf '[debug]\n[--interpreter]\n[mi2]\n[/p/prog]\n[one]')" \
  "$(wrapped -x /p/early.gdb --interpreter=mi /p/prog one -x "/p/my project/.gdbinit")"
check "the wrapper: Zed's arguments after the program" \
  "$(printf '[debug]\n[--interpreter]\n[dap]\n[/p/prog]\n[count]\n[two words]')" \
  "$(wrapped -i=dap /p/prog count "two words")"
wrapped /p/prog >"$tmp/out" 2>"$tmp/err"
check "the wrapper: no interpreter: 126" 126 "$?"
check "the real wrapper file is what bin/qnx-gdb runs" "$root/libexec/qnx-mac/qnx-gdb" "$(readlink -f "$wrapper")"

# --------------------------------------------------------------- files replaced on the Mac: copies
# No file is mounted by itself, only the session's copy of it, at the file's path: a container runtime
# can mount the file that a rebuild or vm start has just replaced, which is then missing in the
# container (OrbStack: ssh found no host key in the first session after vm stop and vm start, GDB no
# program after a rebuild). debug-tests.sh has the real cases; these check the copies.
vm_start
mounted_line() {  # Usage: mounted_line <path in the container>: its line in $tmp/mounted
  awk -v p="$1" '{ line = $0; sub(/^[^ ]+ [^ ]+ /, "", line); if (line == p) print }' "$tmp/mounted"
}
mount_source() {  # Usage: mount_source <path in the container> [<docker arguments file>]: what is mounted there
  sed -n 's/^type=bind,"src=\(.*\)","dst=\(.*\)".*$/\2|\1/p' "${2:-$tmp/docker-run}" | awk -F'|' -v p="$1" '$1 == p { print $2 }'
}
in_session() {  # Usage: in_session <path>: whether it is in a session's directory
  [[ "$1" == "$home/vm/persistent/debug."* ]] && echo yes || echo no
}
sum() { shasum < "$1" | cut -c1-12; }
key_copies() {  # Copies of the VM's key anywhere in QNX_MAC_HOME
  find "$home" -name id_ed25519 ! -path "$home/vm/persistent/id_ed25519" 2>/dev/null
}
FAKE_GDB=exit:0 debug "$program"
check "copies: a session" 0 "$status"
lacks "copies: the VM's key isn't mounted by itself" "\"src=$home/vm/persistent/id_ed25519\"" "$tmp/docker-run"
lacks "copies: nor known_hosts" "\"src=$home/vm/persistent/known_hosts\"" "$tmp/docker-run"
lacks "copies: nor the program" "\"src=$program\"" "$tmp/docker-run"
check "copies: the ssh directory is the session's" yes "$(in_session "$(mount_source /opt/qnx-mac-debug/ssh)")"
check "copies: only the user can open the ssh directory" "700 dir /opt/qnx-mac-debug/ssh" "$(mounted_line /opt/qnx-mac-debug/ssh)"
check "copies: the key, private, as ssh requires" "600 $(sum "$home/vm/persistent/id_ed25519") /opt/qnx-mac-debug/ssh/id_ed25519" \
  "$(mounted_line /opt/qnx-mac-debug/ssh/id_ed25519)"
check "copies: known_hosts" "600 $(sum "$home/vm/persistent/known_hosts") /opt/qnx-mac-debug/ssh/known_hosts" \
  "$(mounted_line /opt/qnx-mac-debug/ssh/known_hosts)"
check "copies: nothing else in the ssh directory" 3 "$(grep -c ' /opt/qnx-mac-debug/ssh' "$tmp/mounted")"
check "copies: the program, at its own path" "755 $(sum "$program") $program" "$(mounted_line "$program")"
check "copies: the program is the session's copy" yes "$(in_session "$(mount_source "$program")")"
check "copies: the DAP client's path has the same copy" "$(mount_source "$program")" "$(mount_source /opt/qnx-mac-debug/program)"
check "copies: QNX runs the copy GDB reads" "$(dirname "$(mount_source "$program")")" \
  "$(sed -n 's/^scp \(.*\) -> root@127.0.0.1:.*$/\1/p' "$tmp/ssh-log" | head -1)"
session_was_torn_down "copies"

# vm stop and vm start write a new known_hosts, with another host key: the next session has it.
"$root/bin/qnx-mac" vm stop >/dev/null 2>&1
check "copies: vm stop removes known_hosts" gone "$([[ -e "$home/vm/persistent/known_hosts" ]] && echo there || echo gone)"
export FAKE_HOST_KEY=2
vm_start
unset FAKE_HOST_KEY
contains "copies: vm start records the new host key" AAAAfake2 "$home/vm/persistent/known_hosts"
FAKE_GDB=exit:0 debug "$program"
check "copies: after vm stop and vm start, the session has the new known_hosts" \
  "600 $(sum "$home/vm/persistent/known_hosts") /opt/qnx-mac-debug/ssh/known_hosts" "$(mounted_line /opt/qnx-mac-debug/ssh/known_hosts)"

# A program whose directory is removed and built again: the session has the new program.
# (qnx-clang can't run here, with the fake target files: another program is copied in.)
mkdir -p "$tmp/rebuilt"
cp "$program" "$tmp/rebuilt/prog"
FAKE_GDB=exit:0 debug "$tmp/rebuilt/prog"
first="$(sum "$tmp/rebuilt/prog")"
check "copies: a program" "755 $first $tmp/rebuilt/prog" "$(mounted_line "$tmp/rebuilt/prog")"
rm -rf "$tmp/rebuilt"
mkdir -p "$tmp/rebuilt"
cp "$tmp/project/nodebug" "$tmp/rebuilt/prog"
FAKE_GDB=exit:0 debug "$tmp/rebuilt/prog"
check "copies: the rebuilt program is another" yes "$([[ "$(sum "$tmp/rebuilt/prog")" != "$first" ]] && echo yes || echo no)"
check "copies: the session has the rebuilt program" "755 $(sum "$tmp/rebuilt/prog") $tmp/rebuilt/prog" "$(mounted_line "$tmp/rebuilt/prog")"

# A --file library, a source file mounted alone, and a core file on the Mac: copies too.
FAKE_GDB=exit:0 debug --file "$tmp/project/libthing.so.1" "$program"
check "copies: a --file library, at its own path" "755 $(sum "$tmp/project/libthing.so.1") $tmp/project/libthing.so.1" \
  "$(mounted_line "$tmp/project/libthing.so.1")"
lacks "copies: not the --file library itself" "\"src=$tmp/project/libthing.so.1\"" "$tmp/docker-run"
cd "$tmp" && HOME="$crafted_home" FAKE_GDB=exit:0 debug "$tmp/project/crafted"
cd "$root" || exit 1
shared="$crafted_home/elsewhere/lib/shared.c"
check "copies: a source file mounted alone" "$(stat -f %Lp "$shared") $(sum "$shared") $shared" "$(mounted_line "$shared")"
check "copies: the source file's copy is the session's" yes "$(in_session "$(mount_source "$shared")")"
# Through a link to a directory outside the project: the container would see only the link, so the
# file's copy is mounted at the path GDB opens, which docker places where the link leads. Through a
# link to ~/.ssh: nothing.
cd "$tmp/linked" && HOME="$crafted_home" FAKE_GDB=exit:0 debug "$tmp/linked/prog"
cd "$root" || exit 1
check "copies: a source through a link out of the project: a session" 0 "$status"
contains "copies: a source through a link out of the project: the project is mounted" \
  "type=bind,\"src=$tmp/linked\",\"dst=$tmp/linked\",readonly" "$tmp/docker-run"
check "copies: a source through a link out of the project: its copy, at the path GDB opens" \
  "$(stat -f %Lp "$tmp/vendorlib/v.c") $(sum "$tmp/vendorlib/v.c") $tmp/linked/vendor/v.c" "$(mounted_line "$tmp/linked/vendor/v.c")"
lacks "copies: a source through a link to ~/.ssh: not mounted" "$tmp/linked/keys" "$tmp/docker-run"
lacks "copies: a source through a link to ~/.ssh: not copied" "$(sum "$crafted_home/.ssh/known_hosts")" "$tmp/mounted"
# Two sources through the link: the directory they are in, from its real path, at the link's path.
cd "$tmp/linked" && HOME="$crafted_home" FAKE_GDB=exit:0 debug "$tmp/linked/two"
cd "$root" || exit 1
check "two sources through a link out of the project: a session" 0 "$status"
contains "two sources through a link out of the project: their directory, at the link's path" \
  "type=bind,\"src=$tmp/vendorlib\",\"dst=$tmp/linked/vendor\",readonly" "$tmp/docker-run"
check "two sources through a link out of the project: no copy of them" "" "$(mount_source "$tmp/linked/vendor/w.c")"
# A source file that can't be read: a warning, and GDB goes without it, as it did when the file
# itself was mounted (the audit's). The program, a --file file and a core can't be skipped: 126.
chmod 000 "$shared"
cd "$tmp" && HOME="$crafted_home" FAKE_GDB=exit:0 debug "$tmp/project/crafted"
cd "$root" || exit 1
chmod 644 "$shared"
check "copies: an unreadable source file: GDB still runs" 0 "$status"
contains "copies: an unreadable source file: a warning names it, and why" \
  "qnx-mac: warning: couldn't copy the source file $shared for GDB, which won't show it: Permission denied" "$tmp/err"
check "copies: an unreadable source file: not mounted" "" "$(mount_source "$shared")"
contains "copies: an unreadable source file: the program's own sources still are" "\"src=$tmp/project\"," "$tmp/docker-run"
lacks "copies: an unreadable source file: not 'no source files found'" "no source files found" "$tmp/err"
session_was_torn_down "copies: an unreadable source file"
cp "$tmp/project/libthing.so.1" "$tmp/unreadable.so.1"
chmod 000 "$tmp/unreadable.so.1"
FAKE_GDB=exit:0 debug --file "$tmp/unreadable.so.1" "$program"
check "copies: an unreadable --file file: 126" 126 "$status"
contains "copies: an unreadable --file file: says so" "couldn't copy $tmp/unreadable.so.1 into the session's directory" "$tmp/err"
check "copies: an unreadable --file file: GDB didn't start" no "$([[ -e "$tmp/docker-run" ]] && echo yes || echo no)"
session_was_torn_down "copies: an unreadable --file file"
rm -f "$tmp/unreadable.so.1"
cp "$tmp/core file" "$tmp/unreadable core"
chmod 000 "$tmp/unreadable core"
FAKE_GDB=exit:0 debug --core "$tmp/unreadable core" "$program"
check "copies: an unreadable core: 126" 126 "$status"
contains "copies: an unreadable core: says so, and why" \
  "couldn't copy $tmp/unreadable core into the session's directory, $home/vm/persistent/debug." "$tmp/err"
contains "copies: an unreadable core: why" "Permission denied" "$tmp/err"
check "copies: an unreadable core: GDB didn't start" no "$([[ -e "$tmp/docker-run" ]] && echo yes || echo no)"
session_was_torn_down "copies: an unreadable core"
rm -f "$tmp/unreadable core"

# A source file swapped for a link after debug-sources.pl checked it (to ~/.ssh, by someone who can
# write to the project but not read the key): debug_mount_copy, as qnx-mac debug runs it on the plan,
# copies without following the link and keeps only a regular file. A core given as a link is still
# copied from what it leads to: only sources are copied so.
race="$tmp/race"
mkdir -p "$race/work/copies"
printf 'int e;\n' > "$race/e.c"
ln -s "$crafted_home/.ssh/known_hosts" "$race/swapped.c"
ln -s "$tmp/core file" "$race/core-link"
copy_one() {  # Usage: copy_one [--source] <file> <path>: its status, the mount and the copies; stderr in $tmp/err
  rm -rf "$race/work/copies"/*
  (
    # shellcheck source=/dev/null
    source "$root/bin/qnx-mac"
    # shellcheck disable=SC2034  # read by debug_mount_copy
    DEBUG_WORK="$race/work" DEBUG_COPIES=0 DEBUG_MOUNTS=() DEBUG_INTERPRETER=""
    if debug_mount_copy "$@"; then echo "status 0"; else echo "status 1"; fi
    printf '%s\n' ${DEBUG_MOUNTS[@]+"${DEBUG_MOUNTS[@]}"}
    for copy in "$race/work/copies"/*; do [[ -e "$copy" || -L "$copy" ]] && sum "$copy"; done
  ) 2>"$tmp/err"
}
check "a source file: copied" "$(printf '%s\n' "status 0" --mount "type=bind,\"src=$race/work/copies/1\",\"dst=$tmp/linked/e.c\",readonly" "$(sum "$race/e.c")")" \
  "$(copy_one --source "$race/e.c" "$tmp/linked/e.c")"
check "a source file swapped for a link to ~/.ssh: not copied, not mounted" "status 1" "$(copy_one --source "$race/swapped.c" "$tmp/linked/e.c")"
contains "a source file swapped for a link: a warning says so" \
  "qnx-mac: warning: the source file $race/swapped.c is no longer a regular file, so GDB won't show it" "$tmp/err"
check "a source file swapped for a directory: not copied, not mounted" "status 1" "$(copy_one --source "$race/work" "$tmp/linked/e.c")"
check "a core given as a link: copied from what it leads to" "$(sum "$tmp/core file")" "$(copy_one "$race/core-link" | tail -1)"
FAKE_GDB=exit:0 debug --core "$tmp/core file" "$program"
check "copies: a core on the Mac" "$(stat -f %Lp "$tmp/core file") $(sum "$tmp/core file") $tmp/core file" "$(mounted_line "$tmp/core file")"
check "copies: coreinfo reads the session's copy of the core" yes "$(in_session "$(mount_source /tmp/qnx-mac-core "$tmp/coreinfo-run")")"
session_was_torn_down "copies: a core on the Mac"

# A known_hosts that can't be copied (a directory here: ssh records a missing one again): a clear
# failure before GDB starts, with nothing left.
mv "$home/vm/persistent/known_hosts" "$tmp/known_hosts.saved"
mkdir "$home/vm/persistent/known_hosts"
FAKE_GDB=exit:0 debug "$program"
check "copies: known_hosts can't be copied: 126" 126 "$status"
contains "copies: known_hosts can't be copied: says so" "couldn't copy the VM's SSH key and known_hosts" "$tmp/err"
check "copies: known_hosts can't be copied: GDB didn't start" no "$([[ -e "$tmp/docker-run" ]] && echo yes || echo no)"
session_was_torn_down "copies: known_hosts can't be copied"
rmdir "$home/vm/persistent/known_hosts"
mv "$tmp/known_hosts.saved" "$home/vm/persistent/known_hosts"

# The copies go with the session's directory however the session ends: GDB's exit, a signal, kill -9 of
# qnx-mac (the watchdog), or kill -9 of its whole process group (the next session).
for end in exit TERM HUP INT KILL; do
  session_status "$program"
  check "copies, $end: the key's copy is there during the session" 1 "$(key_copies | wc -l | tr -d ' ')"
  if [[ "$end" == exit ]]; then
    touch "$tmp/killed-$(sed -n '/^--name$/{n;p;}' "$tmp/docker-run")"
  else
    kill "-$end" "$session"
  fi
  wait_session "copies, $end"
  for _ in $(seq 1 100); do
    [[ -z "$(key_copies)" ]] && break
    sleep 0.1
  done
  check "copies, $end: no copy of the key is left" "" "$(key_copies)"
  check "copies, $end: no session directory is left" "" "$(find "$home/vm/persistent" -maxdepth 1 -name 'debug.*')"
done
reset_logs
FAKE_GDB=hang perl -e 'setpgrp(0, 0); exec @ARGV' "$root/bin/qnx-mac" debug "$program" </dev/null >/dev/null 2>&1 &
group=$!
for _ in $(seq 1 600); do [[ -e "$tmp/docker-run" ]] && break; sleep 0.05; done
sleep 0.3
check "copies, the whole process group killed: the key's copy is there during the session" 1 "$(key_copies | wc -l | tr -d ' ')"
kill -9 -- "-$group"
wait "$group" 2>/dev/null
FAKE_GDB=exit:0 debug "$program"
check "copies, the whole process group killed: the next session removes the copy" "" "$(key_copies)"

# tests/debug-protocol.py, which debug-tests.sh runs on QNX, fails a session by qnx-mac's status: a
# DAP session whose GDB crashed (139) passed. A fake qnx-mac answers its DAP requests (a program that
# exits with the number of its arguments after the first) and exits with FAKE_STATUS.
if command -v python3 >/dev/null; then
  cat > "$tmp/fake-dap-qnx-mac" <<'FAKE'
#!/usr/bin/env python3
import json, os, sys
seq = 0
def send(obj):
    global seq
    seq += 1
    obj["seq"] = seq
    body = json.dumps(obj).encode()
    sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    sys.stdout.buffer.flush()
while True:
    header = b""
    while not header.endswith(b"\r\n\r\n"):
        c = sys.stdin.buffer.read(1)
        if not c:
            sys.exit(int(os.environ["FAKE_STATUS"]))
        header += c
    request = json.loads(sys.stdin.buffer.read(int(header.split(b":")[1].split(b"\r")[0])))
    send({"type": "response", "request_seq": request["seq"], "command": request["command"], "success": True})
    if request["command"] == "launch":
        send({"type": "event", "event": "initialized"})
    elif request["command"] == "configurationDone":
        send({"type": "event", "event": "exited", "body": {"exitCode": 0}})
    elif request["command"] == "disconnect":
        sys.exit(int(os.environ["FAKE_STATUS"]))
FAKE
  chmod +x "$tmp/fake-dap-qnx-mac"
  protocol_status() {  # Usage: protocol_status <qnx-mac's status>: debug-protocol.py's status, and the status it saw
    FAKE_STATUS="$1" QNX_MAC_TEST_ARGS='["count"]' python3 -I "$root/tests/debug-protocol.py" dap "$tmp/fake-dap-qnx-mac" /p/prog /p/prog.c 1 >"$tmp/out" 2>&1
    echo "$? $(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1])).get("qnx_mac_status"))' "$tmp/out")"
  }
  check "debug-protocol.py: a DAP session that ends with 0 passes" "0 0" "$(protocol_status 0)"
  check "debug-protocol.py: one that ends with 1 or 130 after qnx-mac's SIGINT passes" "0 1|0 130" "$(protocol_status 1)|$(protocol_status 130)"
  check "debug-protocol.py: one whose GDB crashed fails" "1 139|1 134" "$(protocol_status 139)|$(protocol_status 134)"
  check "debug-protocol.py: and says why" '"qnx-mac debug exited with 134 after the editor disconnected"' "$(grep -o '"qnx-mac debug exited with [^"]*"' "$tmp/out")"
else
  echo "skipped: debug-protocol.py's exit status (no python3)"
fi

if [[ $failures -gt 0 ]]; then
  echo "debug-host: $failures FAILED"
  exit 1
fi
echo "debug-host: PASS"
