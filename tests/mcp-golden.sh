#!/bin/bash
# Writes mcp/tests/golden/: the JSON that the real bin/qnx-mac prints with --json for doctor, build,
# run, trace, cargo, vm, serial and new, which the MCP server's Rust types parse (docs/rust-style.md, rule 30; mcp/tests/golden.rs
# checks that they keep every field). Like tests/cli.sh and tests/run-host.sh, it runs qnx-mac with
# fake docker, QEMU, ssh and scp, so nothing boots; the build cases and the program the run cases
# use need LLVM and the target files. Values that differ between runs and Macs (times, process ids,
# ports, sizes, temporary paths, compiler messages) are replaced with fixed ones.
#
# Usage: tests/mcp-golden.sh. Writes the files, then exits 1 if they differ from what git has, so
# that a change to qnx-mac's JSON is seen and committed with the change to the server.
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT
# The person's own core store isn't this test's: its scratch QNX_MAC_HOME holds one.
unset QNX_MAC_CORE_STORE
# doctor's coverage-runtime line says what building the runtime would take, which these name.
unset QNX_MAC_COVERAGE_SOURCES QNX_MAC_COVERAGE_RUNTIME

root="$(cd "$(dirname "$0")/.." && pwd)"
qnx_mac="$root/bin/qnx-mac"
golden="$root/mcp/tests/golden"
tmp="$(mktemp -d)"
trap 'pkill -f "$tmp/" 2>/dev/null; rm -rf "$tmp"' EXIT
mkdir -p "$golden"
written=()

# write <name> <file>: normalises a JSON result and writes it as mcp/tests/golden/<name>.json.
write() {
  local name="$1" file="$2"
  if ! perl -MJSON::PP -e 'local $/; JSON::PP->new->utf8->decode(<STDIN>)' < "$file" 2>/dev/null; then
    echo "FAIL: $name: not one JSON result:"
    sed 's/^/    /' "$file"
    exit 1
  fi
  perl -MJSON::PP -e '
    my ($tmp) = @ARGV;
    local $/;
    my $json = JSON::PP->new->utf8->canonical->pretty;
    my $value = $json->decode(<STDIN>);
    my %fixed = (seconds => 1.5, boot_seconds => 1.5, run_seconds => 0.5, deploy_seconds => 0.25,
                 pid => 4242, ssh_port => 2222, bytes => 9999, bytes_total => 19999, bytes_json => 29999);
    # Values that depend on timing even when they are 0, and times of day.
    my %always = (build_id => "0123456789abcdef0123456789abcdef", created_epoch => 1767225600,
                  created => "2026-01-01T00:00:00+0000", late_ms_max => 1.25, stalled_seconds => 0.5, attached_at => "2026-01-01T00:00:00Z",
                  finished_at => "2026-01-01T00:00:05Z");
    my %port = map { split /=/ } split " ", $ENV{GOLDEN_PORTS} // "";
    sub walk {
        my ($v) = @_;
        if (ref $v eq "HASH") {
            for my $k (keys %$v) {
                if (exists $always{$k} && defined $v->{$k} && !ref $v->{$k}) { $v->{$k} = $always{$k} }
                # The Mac'"'"'s own serial devices, which differ from Mac to Mac.
                elsif ($k eq "devices" && ref $v->{$k} eq "ARRAY") {
                    $v->{$k} = [{ path => "/dev/cu.usbserial-0001", port => undef, stable_name => JSON::PP::true },
                                { path => "/dev/cu.debug-console", port => undef, stable_name => undef }];
                }
                elsif (exists $fixed{$k} && defined $v->{$k} && !ref $v->{$k} && $v->{$k} != 0) { $v->{$k} = $fixed{$k} }
                elsif ($k eq "diagnostics" && $v->{$k} ne "") { $v->{$k} = "(the compiler\x27s messages)" }
                # qnx-mac'"'"'s version, which in a checkout names its commit.
                elsif ($k eq "version" && defined $v->{$k} && !ref $v->{$k} && $v->{$k} =~ /\A\d+\.\d+\.\d+/) { $v->{$k} = "0.1.0" }
                else { $v->{$k} = walk($v->{$k}) }
            }
            return $v;
        }
        return [map { walk($_) } @$v] if ref $v eq "ARRAY";
        # Ports on the Mac that the test found free, as fixed ones (GOLDEN_PORTS: real=fixed ...).
        if (defined $v && !ref $v && %port) {
            if ($v =~ /^[0-9]+$/) { return exists $port{$v} ? 0 + $port{$v} : $v }
            $v =~ s/\b([0-9]+)\b/exists $port{$1} ? $port{$1} : $1/ge;
        }
        $v =~ s/\Q$tmp\E/\/tmp\/qnx-mac-golden/g if defined $v && !ref $v;
        $v =~ s/\(process \d+([,)])/(process 4242$1/g if defined $v && !ref $v;
        # A kept core'"'"'s id: the program, the time and the process id.
        $v =~ s/\b(prog|threads)-\d{8}-\d{6}-\d+/$1-20260101-000000-4242/g if defined $v && !ref $v;
        # A coverage profile'"'"'s name: the program, the time and the helper'"'"'s process id.
        $v =~ s/\b(prog)-\d{9,11}-\d+((?:-\d+)?\.profraw)\b/$1-1767225600-4242$2/g if defined $v && !ref $v;
        # A kept binary'"'"'s build ID, which its debug information (the build'"'"'s directory) decides.
        $v =~ s{/binaries/[0-9a-f]{16,64}/}{/binaries/0123456789abcdef0123456789abcdef/}g if defined $v && !ref $v;
        return $v;
    }
    print $json->encode(walk($value));
  ' "$tmp" < "$file" > "$golden/$name.json"
  written+=("$name.json")
  echo "wrote $name.json"
}

# ------------------------------------------------------------------------------------------- doctor

# Everything in place, with fakes for each tool, so that the details are the same on every Mac.
mkdir -p "$tmp/doctor/bin" "$tmp/doctor/llvm/bin" "$tmp/doctor/lld/bin" "$tmp/doctor/fake"
ln -s "$root/tests/fake-docker" "$tmp/doctor/bin/docker"
printf '#!/bin/sh\necho 26.0\n' > "$tmp/doctor/bin/sw_vers"
printf '#!/bin/sh\necho "QEMU emulator version 99.0.0"\n' > "$tmp/doctor/bin/qemu-system-aarch64"
printf '#!/bin/sh\necho "Homebrew clang version 99.0.0"\n' > "$tmp/doctor/llvm/bin/clang"
printf '#!/bin/sh\necho "Homebrew LLD 99.0.0 (compatible with GNU linkers)"\n' > "$tmp/doctor/lld/bin/ld.lld"
chmod +x "$tmp/doctor/bin/sw_vers" "$tmp/doctor/bin/qemu-system-aarch64" "$tmp/doctor/llvm/bin/clang" "$tmp/doctor/lld/bin/ld.lld"
for file in target/qnx/usr/include/sys/neutrino.h target/qnx/usr/include/c++/v1/vector \
  target/qnx/aarch64le/lib/crt1.o target/qnx/aarch64le/lib/libc.so \
  target/qnx/aarch64le/usr/lib/libc++.so gcc/crtbegin.o gcc/libgcc_eh.a; do
  mkdir -p "$tmp/doctor/sysroot/$(dirname "$file")" && : > "$tmp/doctor/sysroot/$file"
done
# The tools image labelled as setup labels it: the Dockerfile's and the build arguments' hash.
context="$({ printf 'HOST_UID=%s HOST_GID=%s\n' "$(id -u)" "$(id -g)"; cat "$root/container/Dockerfile"; } | shasum -a 256 | cut -d' ' -f1)"
# In a directory of its own: doctor checks the current directory's .clangd.
doctor() {
  (cd "$tmp/doctor" && env PATH="$tmp/doctor/bin:/usr/bin:/bin" FAKE_DIR="$tmp/doctor/fake" QNX_MAC_HOME="$tmp/doctor/home" \
    FAKE_IMAGE_LABEL="$context" QNX_MAC_LLVM="$tmp/doctor/llvm" QNX_MAC_LLD="$tmp/doctor/lld" \
    QNX_MAC_SYSROOT="$tmp/doctor/sysroot" "$qnx_mac" doctor --json > "$tmp/out" 2>/dev/null)
}
doctor
write doctor-ok "$tmp/out"
rm "$tmp/doctor/bin/docker" "$tmp/doctor/bin/qemu-system-aarch64" "$tmp/doctor/sysroot/gcc/crtbegin.o"
doctor
write doctor-fail "$tmp/out"

# -------------------------------------------------------------------------------------------- build

printf '#include <stdio.h>\nint main(void) { puts("hi"); return 0; }\n' > "$tmp/prog.c"
printf 'int main(void) { return x; }\n' > "$tmp/error.c"
(cd "$tmp" && "$qnx_mac" build --json prog.c -o prog > "$tmp/out" 2>/dev/null)
write build-program "$tmp/out"
(cd "$tmp" && "$qnx_mac" build --json -c prog.c -o prog.o > "$tmp/out" 2>/dev/null)
write build-object "$tmp/out"
(cd "$tmp" && "$qnx_mac" build --json error.c -o error > "$tmp/out" 2>/dev/null)
write build-error "$tmp/out"
[[ -x "$tmp/prog" ]] || { echo "FAIL: the program for the run cases didn't build"; exit 1; }
# For run --coverage, as in tests/run-host.sh: a QNX program with counters and a coverage mapping,
# linked with a stand-in for the profile runtime, and a real profile of the same source from a macOS
# build of it, which the fake program writes where LLVM_PROFILE_FILE says.
mkdir -p "$tmp/cov" "$tmp/cov-mac"
printf '#include <stdio.h>\nstatic int twice(int x) { return 2 * x; }\nint main(int argc, char **argv) {\n  (void)argv;\n  if (argc > 5) {\n    puts("many");\n  }\n  printf("%%d\\n", twice(argc));\n  return 0;\n}\n' > "$tmp/cov/cov.c"
printf 'void __llvm_profile_write_file(void) {}\n' > "$tmp/cov/runtime.c"
llvm_bin="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin"
(cd "$tmp/cov" && "$root/bin/qnx-clang" -g -fprofile-instr-generate -fcoverage-mapping -c cov.c -o cov.o &&
  "$root/bin/qnx-clang" -c runtime.c -o runtime.o && "$root/bin/qnx-clang" cov.o runtime.o -o prog &&
  "$llvm_bin/clang" -fprofile-instr-generate -fcoverage-mapping cov.c -o "$tmp/cov-mac/cov" &&
  LLVM_PROFILE_FILE="$tmp/cov-mac/cov.profraw" "$tmp/cov-mac/cov" a b >/dev/null) ||
  { echo "FAIL: the coverage program for the run cases didn't build"; exit 1; }
export FAKE_COVERAGE_PROFILE="$tmp/cov-mac/cov.profraw"
# The same with UBSan's runtime (NEEDED libubsan.so.1), whose reports a run reads.
mkdir "$tmp/ub"
(cd "$tmp" && "$qnx_mac" build -fsanitize=undefined prog.c -o ub/prog > /dev/null 2>&1) ||
  { echo "FAIL: the UBSan program for the run cases didn't build"; exit 1; }

# ------------------------------------------------------------------------- run and vm (fakes from
# tests/run-host.sh: FAKE_QEMU=die|hang|exit:<n>, FAKE_SSH=down, FAKE_PROG for the persistent VM)

mkdir -p "$tmp/bin"
cat > "$tmp/bin/docker" <<'EOF'
#!/bin/bash
case "$1" in info | image) exit 0 ;; esac
echo "$*" >> "$FAKE_DIR/docker-args"
# qnx-mac vm start asks whether the SDP has sshd-auth, separately from the image build.
if [[ "$*" == *sshd-auth* && "$*" != *mkqnximage* ]]; then
  exit "${FAKE_SSHD_AUTH:-0}"
fi
# qnx-mac debug --core: the SDP's coreinfo lists the program's build ID, and GDB answers MI as it did
# for a real core of a crashed program (fake-gdb-mi).
if [[ "$*" == *"coreinfo -l"* ]]; then
  printf '/tmp/qnx-mac-core:\n  0: load base: 0x0000002e428cc000\n        soname: PIE\n          path: /tmp/qnx-mac-0123/prog\n      build id: (GNU) %s\n' \
    "$("${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/llvm-readelf" -n "$FAKE_DIR/prog" | sed -n 's/^ *Build ID: *//p')"
  exit 0
fi
[[ "$*" != *gdb-session.sh* ]] || exec perl "$FAKE_DIR/fake-gdb-mi"
# qnx-mac trace's decode: traceprinter's output is tests/trace/traceprinter.txt, whose program (pid
# 8200) becomes the traced fake program, so that the summary describes it, with the program's end
# (its PROCDESTROY) when the fake tracelogger recorded it.
if [[ "$*" == *traceprinter* ]]; then
  dir="${*: -1}"
  sed "s/pid:8200/pid:$(cat "$FAKE_DIR/fake-prog-pid" 2>/dev/null || echo 8200)/g" "$FAKE_TRACE_FIXTURE" > "$dir/trace.txt"
  ended="$(cat "$FAKE_DIR/tracelogger-saw-end" 2>/dev/null)"
  rm -f "$FAKE_DIR/tracelogger-saw-end"
  [[ -z "$ended" ]] || echo "E 1800 0 PROCESS|PROCDESTROY| ppid:77 pid:$ended" >> "$dir/trace.txt"
  exit 0
fi
sleep "${FAKE_DOCKER_SLEEP:-0}"
status="${FAKE_DOCKER_STATUS:-0}"
if [[ "$status" == 0 && "$*" == *mkqnximage* ]]; then
  # An image build leaves the files that a boot needs, in the working directory it was given.
  while [[ $# -gt 0 && "$1" != -w ]]; do shift; done
  mkdir -p "$2/output"
  echo fake-image > "$2/output/ifs.bin"
  echo fake-disk > "$2/output/disk-qemu.vmdk"
fi
exit "$status"
EOF
# FAKE_QEMU: die (the default) stops at once; hang never prints; exit:<n> prints the run's markers around some
# output, as QNX would, with the program exiting n, and FAKE_QEMU_LINES more numbered lines on standard
# output. Like QEMU on macOS, SIGTERM kills it.
cat > "$tmp/bin/qemu-system-aarch64" <<'EOF'
#!/bin/bash
echo $$ > "$FAKE_DIR/qemu-pid"
printf '%s\n' "$@" > "$FAKE_DIR/qemu-args"
[[ "$FAKE_QEMU" == die ]] && exit 1
trap 'trap - TERM; kill -TERM $$' TERM
if [[ "$FAKE_QEMU" == exit:* ]]; then
  for arg in "$@"; do [[ "$arg" == file:* ]] && console="${arg#file:}"; done
  token="$(sed -n 's/^echo "\(qnx-mac-[0-9a-f]*\) start"$/\1/p' \
    "$QNX_MAC_HOME/vm/image-files/snippets/post_start.custom")"
  lines=""
  for ((i = 1; i <= ${FAKE_QEMU_LINES:-0}; i++)); do lines+="line $i\r\n"; done
  printf 'booting\r\n%s start\r\na\rb\r\n\xff\xfe\r\n%b%s err from stderr\r\n%s exit %s\r\n' \
    "$token" "$lines" "$token" "$token" "${FAKE_QEMU#exit:}" > "$console"
fi
# wait, unlike sleep, is cut short by SIGTERM. The child doesn't get descriptor 9, the VM lock, which
# would outlive this process for a moment. It ends by itself once this script is gone (killed with
# SIGKILL, say), so that none is left orphaned.
while kill -0 "$FAKE_TEST_PID" 2>/dev/null; do sleep 0.1 9>&- & wait $!; done
EOF
# Fakes of ssh and scp for the persistent VM: they run the remote commands on the Mac, with deploy
# directories under $FAKE_DIR/remote instead of QNX's /tmp. FAKE_SSH=down makes every connection fail,
# FAKE_SSH_REFUSE=<n> makes the first n connections fail as an overloaded sshd does, and a deployed
# file named prog becomes $FAKE_DIR/fake-prog, a script standing in for the QNX program.
cat > "$tmp/bin/ssh" <<'EOF'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/ssh-raw"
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
  echo "ssh: connect to host 127.0.0.1 port 22: Connection refused" >&2
  exit 255
fi
refused="$(cat "$FAKE_DIR/refused" 2>/dev/null || echo 0)"
if [[ "$refused" -lt "${FAKE_SSH_REFUSE:-0}" ]]; then
  echo $((refused + 1)) > "$FAKE_DIR/refused"
  echo "kex_exchange_identification: read: Connection reset by peer" >&2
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
# The jobs that QNX's ksh would list for a stopped program (FAKE_PROG=stop), which kill -0 still
# finds, as in tests/run-host.sh.
# shellcheck disable=SC2016  # the remote shell's own text
remote='jobs() { if [ -f "$FAKE_DIR/fake-jobs" ]; then cat "$FAKE_DIR/fake-jobs"; else builtin jobs "$@"; fi; }; kill() { if [ "$1" = -0 ] && [ -f "$FAKE_DIR/fake-jobs" ] && grep -q " $2 " "$FAKE_DIR/fake-jobs"; then return 0; fi; builtin kill "$@"; }; '"$remote"
exec perl -MPOSIX -e 'POSIX::setsid(); exec "/bin/sh", "-c", $ARGV[0]' "$remote"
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
# Several files (UBSan's runtime) go into a directory that exists; one directory makes a new one.
if [[ ${#files[@]} -gt 1 ]]; then
  cp "${files[@]}" "$dest"
  exit 0
fi
mkdir -p "$(dirname "$dest")"
cp -R "${files[0]}" "$dest"
if [[ -f "$dest/prog" ]]; then cp "$FAKE_DIR/fake-prog" "$dest/prog"; chmod 755 "$dest/prog"; fi
EOF
cat > "$tmp/fake-prog" <<'EOF'
#!/bin/bash
# FAKE_PROG: args, exit:<n>, streams, bytes, sleep, cwd, lines, crash, harness
case "${FAKE_PROG:-exit:0}" in
  args) for a in "$@"; do printf '[%s]\n' "$a"; done ;;
  exit:*) exit "${FAKE_PROG#exit:}" ;;
  streams) echo "to stdout"; echo "to stderr" >&2; exit 3 ;;
  bytes) printf 'a\377\001b\n' ;;
  sleep) echo "$$" > "$FAKE_DIR/fake-prog-pid"; echo waiting; sleep 120 ;;
  traced) echo "$$" > "$FAKE_DIR/fake-prog-pid"; echo "traced"; sleep 0.5 ;;
  cwd) pwd ;;
  # A program that writes to QNX's system log (run --log), as in tests/run-host.sh: its buffer set's file
  # and its packet for the fake reader.
  slog) touch "$FAKE_DIR/shmem/slogger2/fakeprog.$$"
    perl -e 'printf "1794774477974000000 0 %d 1 0 100 2 0 %s 6d61696e - %s\n", $ARGV[0], unpack("H*", "fakeprog.$ARGV[0]"),
      unpack("H*", "the program wrote this\0")' "$$" >> "$FAKE_DIR/slog-lines"
    echo logged ;;
  libpath) printf '%s\n%s\n' "$PWD" "$LD_LIBRARY_PATH" ;;
  lines) for ((i = 1; i <= 400; i++)); do echo "line $i"; done ;;
  # A program that SIGSTOP stopped, as QNX's ksh shows it: wait gives 0, jobs -l names the signal.
  stop) echo stopping; printf '[1] + %s Stopped (signal)     ./prog\n' "$$" > "$FAKE_DIR/fake-jobs" ;;
  # A core named as dumper names it, and the status of a program killed by SIGSEGV.
  crash) mkdir -p "$FAKE_DIR/dumper"; echo "core of $$" > "$FAKE_DIR/dumper/prog-$$.core"; exit 139 ;;
  # As a program built with coverage (run --coverage), as in tests/run-host.sh: its profile where
  # LLVM_PROFILE_FILE says.
  coverage) f="${LLVM_PROFILE_FILE:-/nonexistent/x}"; mkdir -p "${f%/*}"; n="${f##*/}"
    cp "$FAKE_COVERAGE_PROFILE" "${f%/*}/${n//%m/4711_0}"
    printf '\nrunning 1 test\ntest covered ... ok\n\ntest result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out\n' ;;
  harness) printf '\nrunning 2 tests\ntest adds ... ok\ntest fails ... FAILED\n\ntest result: FAILED. 1 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out\n'; exit 101 ;;
  # As a program under librcheck (qnx-mac run --memcheck), as in tests/run-host.sh: librcheck's line on
  # standard error, an error and a leak in MALLOC_FILE, UBSan's report, and a test harness's summary.
  memcheck) echo "MALLOC_VERBOSE=1" >&2
    echo "src/ub.c:3:14: runtime error: signed integer overflow: 2147483647 + 1 cannot be represented in type 'int'" >&2
    # The helpers read stdout and stderr from two pipes, so writes to both close together may come
    # back in either order in output: a pause keeps the golden file's order fixed.
    sleep 0.3
    printf '\nrunning 1 test\ntest checks ... ok\n\ntest result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out\n'
    { echo "APPSTREAM={ver=1.0,pid=$$,app=M}"
      echo "EV={1,1,1,0x10,LIB,$$,type=load,lib={file=\"/proc/boot/libc.so.6\",text=0x2000000000,sz=65536}}"
      echo "EV={2,1,1,0x11,ERR,$$,merrno=10,merrstr=\"pointer points to heap but not to a user writable area\",loc={fn=memset,fnid=0xc,bt={0x3000000010}},dh={uptr=0x5000,fn=malloc,sz=40,usz=32,flag={use}}}"
      echo "EV={3,1,1,0x12,LEAK,$$,dh={uptr=0x6000,fn=malloc,sz=104,usz=100,flag={use}}}"
      echo "ENDAPPSTREAM={ver=1.0,pid=$$,app=M}"; } > "$MALLOC_FILE"
    echo "info: rcheck, dumping memory leaks..." >&2 ;;
  # A crash under librcheck: an error in its unwinder (libunwind), one of the program's, the SIGSEGV
  # its handler caught, then the SIGABRT it ends the program with.
  memcheck-crash) echo "MALLOC_VERBOSE=1" >&2
    { echo "APPSTREAM={ver=1.0,pid=$$,app=M}"
      echo "EV={1,1,1,0x10,LIB,$$,type=load,lib={file=\"/proc/boot/libc.so.6\",text=0x2000000000,sz=65536}}"
      echo "EV={2,1,1,0x11,LIB,$$,type=load,lib={file=\"/system/lib/libunwind.so.8\",text=0x2100000000,sz=65536}}"
      echo "EV={3,1,1,0x12,ERR,$$,merrno=3,merrstr=\"pointer does not point to heap area\",loc={fn=strlen,fnid=0x17,bt={0x2000000100,0x2100000100}},dh={uptr=0x7000}}"
      echo "EV={4,1,1,0x13,ERR,$$,merrno=10,merrstr=\"pointer points to heap but not to a user writable area\",loc={fn=memset,fnid=0xc,bt={0x3000000010}},dh={uptr=0x5000,fn=malloc,sz=40,usz=32,flag={use}}}"
      echo "EV={5,1,1,0x14,ERR,$$,merrno=15,merrstr=\"signal received\",loc={fnid=0x0,signo=11,bt={0x2000000200,0x3000000020}},dh={uptr=0x0}}"
      echo "ENDAPPSTREAM={ver=1.0,pid=$$,app=M}"; } > "$MALLOC_FILE"
    exit 134 ;;
esac
EOF
cat > "$tmp/fake-gdb-mi" <<'EOF'
$| = 1;
print qq(=thread-group-added,id="i1"\n~"Core was generated by `/tmp/qnx-mac-0123/prog crash'.\\n"\n);
print qq(~"Program terminated with signal SIGSEGV, Segmentation fault.\\n"\n(gdb) \n);
while (my $line = <STDIN>) {
    if ($line =~ /-thread-info/) {
        print qq(^done,threads=[{id="1",target-id="Thread 1",state="stopped"}],current-thread-id="1"\n(gdb) \n);
    } elsif ($line =~ /-stack-list-frames/) {
        print qq(^done,stack=[frame={level="0",addr="0x0000004989edc288",func="SignalKill",file="/builds/lib/c/kercalls/aarch64/SignalKill.S",line="7"},frame={level="1",addr="0x0000002e428ce8a0",func="main",file="prog.c",line="3"}]\n(gdb) \n);
    } elsif ($line =~ /-gdb-exit/) {
        print "^exit\n";
        exit 0;
    } else {
        print "^done\n(gdb) \n";
    }
}
EOF
# QNX's tracelogger, for qnx-mac trace (as in tests/run-host.sh): writes a header to its -f file,
# and the rest when SIGINT stops it or -s runs out; FAKE_TRACELOGGER=busy fails as QNX does when
# another one runs. A SIGINT after the program has ended (the pid in the run's .qnx-mac-pid is
# gone) records the program's end, in tracelogger-saw-end, for the fake traceprinter.
cat > "$tmp/bin/tracelogger" <<'EOF'
#!/bin/bash
file="" seconds=""
while [[ $# -gt 0 ]]; do
  case "$1" in -f) file="$2"; shift ;; -s) seconds="$2"; shift ;; esac
  shift
done
[[ "${FAKE_TRACELOGGER:-record}" != busy ]] || { echo "tracelogger: tracelog_acquire: Resource busy" >&2; exit 255; }
printf 'KEV header' > "$file"
stopped() {
  local p
  p="$(cat .qnx-mac-pid 2>/dev/null)"
  printf ", then events" >> "$file"
  [[ -z "$p" ]] || kill -0 "$p" 2>/dev/null || echo "$p" > "$FAKE_DIR/tracelogger-saw-end"
  exit 0
}
trap stopped INT
if [[ -n "$seconds" ]]; then sleep "$seconds"; printf ', then events' >> "$file"; exit 0; fi
while :; do sleep 0.05 & wait $!; done
EOF
# qnx-mac's reader of the system log, for qnx-mac log and run --log: what the real one printed in the
# VM (tests/log/qnx-mac-slog.txt), then what the fake program logged, only the buffer sets of -b,
# and with -N <listing> only the files in $FAKE_DIR/shmem/slogger2 that aren't in the listing (-P:
# nor of the processes in a file of pids; -e: no packets of types 2 and 3); with -w, then nothing
# more until killed. -l lists $FAKE_DIR/shmem/slogger2, each name in hexadecimal. bin/qnx-mac finds it built already
# (slog_reader), and installs it in the fake VM's /data/qnx-mac. pidin -F '%a %P %n' lists no process.
cat > "$tmp/fake-reader" <<'EOF'
#!/usr/bin/perl
my ($wait, %sets, $listing, %before, %running, $entries_only) = (0);
my $shmem = "$ENV{FAKE_DIR}/shmem/slogger2";
while (@ARGV) {
    my $a = shift @ARGV;
    $wait = 1 if $a eq '-w';
    $entries_only = 1 if $a eq '-e';
    if ($a eq '-b') { $sets{$_} = 1 for split /,/, shift @ARGV }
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
        print unpack('H*', $_), "\n" for sort grep { $_ ne '.' && $_ ne '..' } readdir $d;
        exit 0;
    }
}
$| = 1;
for my $file ($ENV{FAKE_SLOG_FIXTURE}, "$ENV{FAKE_DIR}/slog-lines") {
    open(my $f, '<:raw', $file) or next;
    while (<$f>) {
        my @f = split / /;
        my $name = pack('H*', $f[8]);
        (my $set = $name) =~ s/\.$f[2](?:\.\.\d+)?\z//;
        next if (%sets && !$sets{$set}) || (defined $listing && ($before{$name} || !-e "$shmem/$name"));
        next if $running{ $f[2] } || ($entries_only && $f[7] >= 2);
        print;
    }
}
sleep 1 while $wait;
EOF
cat > "$tmp/bin/pidin" <<'EOF'
#!/bin/sh
case "$*" in
  *%P*) echo '     pid  group name' ;;
  *) exit 1 ;;
esac
EOF
export FAKE_SLOG_FIXTURE="$root/tests/log/qnx-mac-slog.txt"
chmod +x "$tmp/bin/docker" "$tmp/bin/qemu-system-aarch64" "$tmp/bin/ssh" "$tmp/bin/scp" "$tmp/fake-prog" "$tmp/bin/tracelogger" \
  "$tmp/fake-reader" "$tmp/bin/pidin"
mkdir -p "$tmp/shmem"
export FAKE_TRACE_FIXTURE="$root/tests/trace/traceprinter.txt"

mkdir -p "$tmp/remote" "$tmp/sysroot/target/qnx/aarch64le/lib"
echo target > "$tmp/sysroot/libc.so"
echo ubsan > "$tmp/sysroot/target/qnx/aarch64le/lib/libubsan.so.1"
echo stdcxx > "$tmp/sysroot/target/qnx/aarch64le/lib/libstdc++.so.6"
export PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp" FAKE_QEMU=die FAKE_TEST_PID=$$
home="$tmp/home"
mkdir -p "$home/tools"
# The key as the runs below compute it, with their QNX_MAC_HOME and QNX_MAC_SYSROOT.
cp "$tmp/fake-reader" "$home/tools/qnx-mac-slog-$(QNX_MAC_HOME="$home" QNX_MAC_SYSROOT="$tmp/sysroot" /bin/bash -c 'source "$1" && slog_reader_key' _ "$qnx_mac")"
qm() { QNX_MAC_HOME="$home" QNX_MAC_SYSROOT="$tmp/sysroot" "$qnx_mac" "$@" > "$tmp/out" 2>/dev/null; }

# interrupted <signal> <name> <file|pgrep:<pattern>> <qnx-mac arguments...>: runs qnx-mac in the
# background, sends it the signal once the file exists or a process matches, and writes its result. SIGINT
# needs perl to undo the SIG_IGN that bash gives a background command.
interrupted() {
  local signal="$1" name="$2" ready="$3"
  shift 3
  QNX_MAC_HOME="$home" QNX_MAC_SYSROOT="$tmp/sysroot" perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' \
    "$qnx_mac" "$@" > "$tmp/out" 2>/dev/null &
  local pid=$!
  for _ in $(seq 1 100); do
    if [[ "$ready" == pgrep:* ]]; then pgrep -f "${ready#pgrep:}" >/dev/null && break; else [[ -e "$ready" ]] && break; fi
    sleep 0.1
  done
  sleep 0.5
  kill -"$signal" "$pid"
  wait "$pid"
  write "$name" "$tmp/out"
}

FAKE_QEMU=exit:0 qm run --json "$tmp/prog" one "two words"
write run-one-shot-exit "$tmp/out"
FAKE_QEMU=exit:139 qm run --json "$tmp/prog"
write run-one-shot-signal "$tmp/out"
FAKE_QEMU=die qm run --json "$tmp/prog"
write run-one-shot-qemu-stopped "$tmp/out"
FAKE_QEMU=hang qm run --json --timeout 1 "$tmp/prog"
write run-one-shot-timeout "$tmp/out"
qm run --json --bogus "$tmp/prog"
write run-refused "$tmp/out"
# --max-output: short output whole, then 200 lines cut to 512 bytes.
FAKE_QEMU=exit:0 qm run --json --max-output 256 "$tmp/prog"
write run-one-shot-max-output-whole "$tmp/out"
FAKE_QEMU=exit:0 FAKE_QEMU_LINES=200 qm run --json --max-output 512 "$tmp/prog"
write run-one-shot-max-output-cut "$tmp/out"
FAKE_QEMU=hang interrupted TERM run-one-shot-interrupted "pgrep:watch-console.pl $home/" run --json "$tmp/prog"

qm vm status --json
write vm-status-stopped "$tmp/out"
qm vm stop --json
write vm-stop-not-running "$tmp/out"
qm log --json
write log-refused "$tmp/out"
FAKE_QEMU=hang FAKE_SSH=down interrupted TERM vm-start-interrupted "$home/vm/persistent/state" vm start --json
rm -rf "$home/vm/persistent"    # so that the next start builds the image again
FAKE_QEMU=hang qm vm start --json
write vm-start "$tmp/out"
FAKE_QEMU=hang qm vm start --json
write vm-start-already-running "$tmp/out"
FAKE_SSH=up qm vm status --json
write vm-status-running "$tmp/out"
FAKE_SSH=down qm vm status --json
write vm-status-unhealthy "$tmp/out"
FAKE_PROG=streams qm run --json "$tmp/prog"
write run-persistent-exit "$tmp/out"
FAKE_PROG="sleep" qm run --json --timeout 1 "$tmp/prog"
write run-persistent-timeout "$tmp/out"
FAKE_PROG=lines qm run --json --max-output 1024 "$tmp/prog"
write run-persistent-max-output "$tmp/out"
FAKE_PROG=crash qm run --json "$tmp/prog" crash
write run-persistent-core "$tmp/out"
FAKE_PROG=stop qm run --json "$tmp/prog"
write run-persistent-stopped "$tmp/out"
rm -f "$tmp/fake-jobs"
FAKE_PROG=memcheck qm run --json --memcheck --memcheck-status 3 "$tmp/ub/prog"
write run-persistent-memcheck "$tmp/out"
FAKE_PROG=memcheck-crash qm run --json --memcheck "$tmp/prog"
write run-persistent-memcheck-crash "$tmp/out"
FAKE_PROG=coverage qm run --json --coverage="$tmp/coverage" "$tmp/cov/prog"
write run-persistent-coverage "$tmp/out"
FAKE_PROG=coverage qm run --json --coverage="$tmp/coverage-plain" "$tmp/prog"
write run-persistent-coverage-refused "$tmp/out"
# qnx-mac coverage report on what the coverage run brought back, and on a directory without profiles.
qm coverage report --format json "$tmp/coverage"
write coverage-report "$tmp/out"
mkdir -p "$tmp/coverage-empty"
qm coverage report --format json "$tmp/coverage-empty"
write coverage-report-refused "$tmp/out"
# qnx-mac log and run --log: the system log's entries, as the recordings give them.
mkdir -p "$tmp/shmem/slogger2"
touch "$tmp/shmem/slogger2/console.16387"
FAKE_PROG=slog qm run --json --log "$tmp/prog"
write run-persistent-log "$tmp/out"
qm log --json --lines 3
write log-entries "$tmp/out"
qm log --json --wait 1 --lines 1 --buffer-set logprobe
write log-wait "$tmp/out"
rm -rf "$tmp/shmem/slogger2" "$tmp/slog-lines"
# The core that run kept: listed, shown (GDB is fake-gdb-mi), and removed.
qm core list --json
write core-list "$tmp/out"
qm core show --json latest
write core-show "$tmp/out"
qm core show --json nosuch
write core-refused "$tmp/out"
qm core rm --json latest
write core-rm "$tmp/out"
# qnx-mac trace: a program, the whole system, a timeout (which still gives the trace), refusals.
rm -f "$tmp/fake-prog-pid"
FAKE_PROG=traced qm trace --json -o "$tmp/trace.json" "$tmp/prog" one
write trace-program "$tmp/out"
rm -f "$tmp/fake-prog-pid"
qm trace --json --seconds 0.5 -o "$tmp/system.json"
write trace-system "$tmp/out"
rm -f "$tmp/fake-prog-pid"
FAKE_PROG="sleep" qm trace --json --timeout 2 -o "$tmp/timeout.json" "$tmp/prog"
write trace-timeout "$tmp/out"
FAKE_TRACELOGGER=busy qm trace --json -o "$tmp/busy.json" "$tmp/prog"
write trace-refused-busy "$tmp/out"
qm trace --json --bogus "$tmp/prog"
write trace-refused "$tmp/out"
rm -f "$tmp/fake-prog-pid"
FAKE_PROG="sleep" interrupted INT run-persistent-interrupted "$tmp/fake-prog-pid" run --json "$tmp/prog"
rm -f "$tmp/fake-prog-pid"
FAKE_PROG="sleep" interrupted HUP run-persistent-hangup "$tmp/fake-prog-pid" run --json "$tmp/prog"
# ------------------------------------------------------------------------------- cargo (in the VM)
# Fake rustup and rustc for a release toolchain, and a fake cargo that prints what cargo prints with
# --message-format=json-render-diagnostics and, for test, runs the runner qnx-mac cargo gave it on the
# program, which the fake VM runs as FAKE_PROG=harness: a test binary with one failure.
mkdir -p "$tmp/rust/lib/rustlib/src/rust/library" "$tmp/sysroot/target/qnx/aarch64le/lib"
: > "$tmp/sysroot/target/qnx/aarch64le/lib/crt1.o"
cat > "$tmp/bin/rustup" <<'EOF'
#!/bin/bash
case "$1" in
  show) echo "stable-aarch64-apple-darwin (default)" ;;
  run) shift 2; exec "$FAKE_DIR/bin/rustc" "${@:2}" ;;
esac
EOF
cat > "$tmp/bin/rustc" <<'EOF'
#!/bin/bash
case "$*" in
  -vV) printf 'rustc 1.99.1\nhost: aarch64-apple-darwin\nrelease: 1.99.1\nLLVM version: %s\n' "$FAKE_BREW_LLVM" ;;
  "--print target-list") echo aarch64-unknown-qnx ;;
  "--print sysroot") echo "${FAKE_RUST_SYSROOT:-$FAKE_DIR/rust}" ;;
esac
EOF
cat > "$tmp/bin/cargo" <<'EOF'
#!/bin/bash
command="" runner=""
for arg in "$@"; do
  case "$arg" in
    target.aarch64-unknown-qnx.runner=*) runner="${arg#*=}" ;;
    build | test) [[ -n "$command" ]] || command="$arg" ;;
  esac
done
test=false
[[ "$command" != test ]] || test=true
printf '{"reason":"compiler-artifact","target":{"kind":["custom-build"],"name":"build-script-build"},"profile":{"test":false},"filenames":["%s/build-script"],"executable":"%s/build-script"}\n' "$FAKE_DIR" "$FAKE_DIR"
printf '{"reason":"compiler-artifact","target":{"kind":["bin"],"name":"prog"},"profile":{"test":%s},"filenames":["%s/prog"],"executable":"%s/prog"}\n' "$test" "$FAKE_DIR" "$FAKE_DIR"
echo '{"reason":"build-finished","success":true}'
echo "   Compiling prog v0.1.0 ($FAKE_DIR)" >&2
[[ "$command" == test ]] || exit 0
echo "     Running unittests src/main.rs ($FAKE_DIR/prog)" >&2
eval "runner=($(perl -MJSON::PP -e 'print join " ", map { quotemeta } @{decode_json($ARGV[0])}' "$runner"))"
status=0
"${runner[@]}" "${FAKE_CARGO_PROG:-$FAKE_DIR/prog}" || status=101
echo "   Doc-tests prog" >&2
printf '\nrunning 1 test\ntest src/lib.rs - add (line 3) ... ok\n\ntest result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.40s\n\n'
exit "$status"
EOF
chmod +x "$tmp/bin/rustup" "$tmp/bin/rustc" "$tmp/bin/cargo"
# Homebrew's LLVM, which cargo --coverage needs the toolchain's to match.
FAKE_BREW_LLVM="$("$llvm_bin/clang" --version | head -1 | sed -n 's/.*clang version \([0-9][0-9.]*\).*/\1/p')"
export FAKE_BREW_LLVM
(cd "$tmp" && qm cargo --json build)
write cargo-build "$tmp/out"
(cd "$tmp" && FAKE_PROG=harness qm cargo --json --max-output 1024 --env RUST_BACKTRACE=1 test)
write cargo-test "$tmp/out"
(cd "$tmp" && FAKE_PROG=memcheck qm cargo --json --memcheck test)
write cargo-test-memcheck "$tmp/out"
# --coverage, with a stand-in for the profile runtime (QNX_MAC_COVERAGE_RUNTIME): the test binary is
# the coverage program, whose profile the fake VM's program writes.
: > "$tmp/libclang_rt.profile.a"
(cd "$tmp" && QNX_MAC_COVERAGE_RUNTIME="$tmp/libclang_rt.profile.a" FAKE_CARGO_PROG="$tmp/cov/prog" FAKE_PROG=coverage \
  qm cargo --json --coverage="$tmp/cargo-coverage" test)
write cargo-test-coverage "$tmp/out"
(cd "$tmp" && FAKE_RUST_SYSROOT="$tmp/no-rust" qm cargo --json build)
write cargo-refused "$tmp/out"

FAKE_SHUTDOWN_HANGS=0 qm vm stop --json
write vm-stop "$tmp/out"
PATH="/usr/bin:/bin" qm vm start --json
write vm-start-failed "$tmp/out"

# ------------------------------------------------------------------------------------------- serial
# vm serial and serial, with the fake QEMU of tests/serial-host.sh serving the ports and a fake board
# (a pseudo-terminal) on the Mac.
sd="$tmp/serial"
mkdir -p "$sd/bin" "$sd/fake" "$sd/home" "$sd/a0.d"
cat > "$sd/bin/docker" <<'EOF'
#!/bin/bash
case "$1" in
  info) exit 0 ;;
  image) [[ "$*" != *--format* ]] || echo sha256:fake; exit 0 ;;
esac
[[ "$*" == *mkqnximage* ]] || exit 0
while [[ $# -gt 0 && "$1" != -w ]]; do shift; done
mkdir -p "$2/output"
echo image > "$2/output/ifs.bin"; echo disk > "$2/output/disk-qemu"; echo descriptor > "$2/output/disk-qemu.vmdk"
EOF
cat > "$sd/bin/ssh" <<'EOF'
#!/bin/bash
case " $* " in
  *" -O "* | *" ControlMaster=yes "*) exec perl "$FAKE_SSH_MASTER" "$@" ;;
esac
case "$*" in
  *"shutdown -S reboot"*) kill "$(cat "$FAKE_DIR/qemu-pid")" 2>/dev/null; exit 255 ;;
  *"ls -d /tmp/qnx-mac-"*) echo 0 ;;
  *netstat*) cat "$FAKE_DIR/netstat" 2>/dev/null ;;
esac
exit 0
EOF
ln -s "$root/tests/fake-serial-qemu" "$sd/bin/qemu-system-aarch64"
chmod +x "$sd/bin/docker" "$sd/bin/ssh"
sq() {
  env PATH="$sd/bin:$PATH" QNX_MAC_HOME="$sd/home" FAKE_DIR="$sd/fake" FAKE_QEMU=serve FAKE_TEST_PID=$$ \
    FAKE_SSH_MASTER="$root/tests/fake-ssh-master" "$qnx_mac" "$@" > "$tmp/out" 2>/dev/null
}
FAKE_TEST_PID=$$ "$root/tests/fake-serial-device" "$sd/a0" "$sd/a0.d" &
for _ in $(seq 50); do [[ -e "$sd/a0" ]] && break; sleep 0.1; done
sq vm serial list --json
write serial-list-stopped "$tmp/out"
sq vm start --json
sq vm serial attach --json "$sd/a0" --baud 460800 --record "$sd/bridge.pcapng"
write serial-attach "$tmp/out"
sq vm serial attach --json "$sd/a0" --port 4
write serial-attach-refused "$tmp/out"
sleep 1.2
sq vm serial list --json
write serial-list "$tmp/out"
sq vm serial reset 3 --json
write serial-reset-failed "$tmp/out"
sq vm serial detach 3 --json
write serial-detach "$tmp/out"
perl -I"$root/libexec/qnx-mac" -MPcapng -e 'my $w = Pcapng->create($ARGV[0], merge_us => 0);
  $w->add_interface(name => "/dev/cu.usbserial-0001", description => "A0", speed => 460800);
  for my $i (0 .. 9) { $w->packet(0, "in", "frame $i\n", 1_700_000_000_000_000_000 + $i * 100_000_000) }
  $w->packet(0, "out", "ping", 1_700_000_000_050_000_000);
  $w->event(0, "recording stopped", 0, 1_700_000_001_000_000_000); $w->close' "$sd/a0.pcapng"
sq serial info --json "$sd/a0.pcapng"
write serial-info "$tmp/out"
sq vm serial replay --json "$sd/a0.pcapng" --port 5 --step
write serial-replay "$tmp/out"
sq vm serial step 5 --packets 2 --json
write serial-step "$tmp/out"
sleep 1.2
sq vm serial list --json
write serial-list-replay "$tmp/out"
sq vm serial detach 5 --json
write serial-detach-replay "$tmp/out"
sq vm serial replay --json "$sd/a0.pcapng" --port 6 --max
for _ in $(seq 50); do [[ -e "$sd/home/vm/persistent/serial/6.last" ]] && ! [[ -e "$sd/home/vm/persistent/serial/6.state" ]] && break; sleep 0.1; done
sq vm serial list --json
write serial-list-last-replay "$tmp/out"

# ------------------------------------------------------------------------------------------ forward
# vm forward, with the fake ssh master (tests/fake-ssh-master) listening for each forward. The ports
# on the Mac are free ones, written as fixed ones in the goldens.
golden_free_port() {
  perl -MIO::Socket::INET -e 'print IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", LocalPort => 0)->sockport'
}
fw_guest="$(golden_free_port)" fw_taken="$(golden_free_port)" fw_saved="$(golden_free_port)"
perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", LocalPort => shift, ReuseAddr => 1) or die $!;
  open(my $f, ">", shift) or die; close $f; sleep 120' "$fw_taken" "$sd/taken-ready" &
fw_holder=$!
for _ in $(seq 50); do [[ -e "$sd/taken-ready" ]] && break; sleep 0.1; done
printf 'Proto Recv-Q Send-Q Local Address          Foreign Address        (state)\ntcp4       0      0 *.80                   *.*                    LISTEN\ntcp4       0      0 10.0.2.15.%s        *.*                    LISTEN\n' \
  "$fw_guest" > "$sd/fake/netstat"
sq vm forward add --json 80
fw_low="$(perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{forward}{host_port}' < "$tmp/out")"
export GOLDEN_PORTS="$fw_low=18080 $fw_guest=18081 $fw_taken=18082 $fw_saved=18083"
write forward-add "$tmp/out"
sq vm forward add --json "$fw_guest"
write forward-add-warning "$tmp/out"
sq vm forward add --json --host-port "$fw_taken" 8080
write forward-add-refused "$tmp/out"
sq vm forward list --json
write forward-list "$tmp/out"
sq vm status --json
write vm-status-forwards "$tmp/out"
sq vm forward rm --json "$fw_guest"
write forward-rm "$tmp/out"
sq vm forward rm --json 9
write forward-rm-unknown "$tmp/out"
# A removal that fails partway: the forward of port 80, whose port ssh leaves open, stays saved, and
# the result still lists the one it removed, saved but never applied. The forwards are as before.
echo "proto=tcp address=127.0.0.1 host_port=$fw_saved guest_port=$fw_saved created=1" >> "$sd/home/vm/persistent/forwards"
touch "$sd/fake/cancel-ignore"
sq vm forward rm --json "$fw_low" "$fw_saved"
write forward-rm-partial "$tmp/out"
rm -f "$sd/fake/cancel-ignore"
kill "$fw_holder" 2>/dev/null
wait "$fw_holder" 2>/dev/null
sq vm stop --json
sq vm forward list --json
write forward-list-stopped "$tmp/out"
sq vm forward rm --all --json
unset GOLDEN_PORTS
sq serial record --json "$sd/a0" --output "$sd/record.pcapng" --baud 460800 --label A0 --duration 1
write serial-record "$tmp/out"

# ---------------------------------------------------------------------------------------------- new
# The list, a project (without cmake on PATH and without the editor files, so that the result is the
# same on every Mac), and a refusal.
"$qnx_mac" new --list --json > "$tmp/out"
write new-list "$tmp/out"
mkdir -p "$tmp/new"
env PATH=/usr/bin:/bin "$qnx_mac" new --json --no-editor sensor probe "$tmp/new/probe" > "$tmp/out"
write new-project "$tmp/out"
"$qnx_mac" new --json nope probe "$tmp/new/unknown" > "$tmp/out"
write new-refused "$tmp/out"

# Every file here is one this script writes: a golden left from an old case is a mistake.
for file in "$golden"/*.json; do
  name="$(basename "$file")"
  [[ " ${written[*]} " == *" $name "* ]] || { echo "FAIL: $name isn't written by this script any more; remove it"; exit 1; }
done
if [[ -n "$(cd "$root" && git status --porcelain -- mcp/tests/golden)" ]]; then
  echo "FAIL: the goldens differ from what git has; check the change and commit them with it:"
  (cd "$root" && git status --short -- mcp/tests/golden && git diff --stat -- mcp/tests/golden)
  exit 1
fi
echo "all ${#written[@]} goldens match"
