#!/bin/bash
# Checks the Rust codelab (docs/codelabs/rust.md) on real QNX 8.0 in QEMU: builds its finished code,
# docs/codelabs/rust, with qnx-mac cargo and checks what the codelab shows: the client and the server
# thread talking through QNX message passing, cargo test passing on QNX, a panic's status and std's
# backtrace, the named frames that the fixed backtrace crate prints (the optional detour, in a copy),
# GDB stopped in the server thread with the client REPLY-blocked in MsgSend, the panic's stack in
# GDB, and, with QNX_MAC_COVERAGE_SOURCES (an llvm-project checkout, so that nothing is fetched),
# cargo --coverage and coverage report --uncovered. In a persistent VM of its own, in a scratch
# QNX_MAC_HOME under build/tests, so that it doesn't touch yours.
#
# Needs the installed SDP and rustup with a toolchain that has rust-src (skipped without them).
# The detour adds the backtrace crate from its git repository, which cargo fetches the first time.
# Takes two or three minutes, most of it building std.
set -uo pipefail
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests/codelab-rust"
qnx_mac="$root/bin/qnx-mac"
project="$root/docs/codelabs/rust"
source_file="$project/src/main.rs"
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
# The line of the codelab's source that holds <text>. Usage: line_of <text>
line_of() {
  grep -nF -- "$1" "$source_file" | head -1 | cut -d: -f1
}

if ! command -v rustup >/dev/null && [[ ! -x "$HOME/.cargo/bin/rustup" ]]; then
  echo "codelab-rust: skipped (rustup isn't installed)"
  exit 0
fi
rustup="$(command -v rustup || echo "$HOME/.cargo/bin/rustup")"
sysroot="$(cd "$project" && "$rustup" run "$("$rustup" show active-toolchain | cut -d' ' -f1)" rustc --print sysroot 2>/dev/null)"
if [[ ! -d "$sysroot/lib/rustlib/src/rust/library" ]]; then
  echo "codelab-rust: skipped (the toolchain rustup picks has no rust-src: rustup component add rust-src)"
  exit 0
fi

# The person's target files, found before QNX_MAC_HOME points at the scratch one. The test reads
# them through a sysroot of its own, as the other codelabs' tests do: a real folder with links
# inside, so that nothing written at the sysroot's root can reach the person's.
sysroot="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}"
if [[ ! -d "$sysroot/target/qnx/aarch64le" ]]; then
  echo "codelab-rust: no QNX target files in $sysroot: run qnx-mac setup" >&2
  exit 1
fi
# Tests never write to the person's core store: the program doesn't crash, and a store of this
# test's own is checked to stay empty.
user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null)"
rm -rf "$out"
mkdir -p "$out/qnx800/target/qnx"
for dir in aarch64le usr etc; do
  [[ ! -e "$sysroot/target/qnx/$dir" ]] || ln -s "$sysroot/target/qnx/$dir" "$out/qnx800/target/qnx/$dir"
done
[[ ! -e "$sysroot/gcc" ]] || ln -s "$sysroot/gcc" "$out/qnx800/gcc"
export QNX_MAC_HOME="$out/home" QNX_MAC_SYSROOT="$out/qnx800" QNX_MAC_CORE_STORE="$out/cores"
# Cargo's output goes under build/, not into docs/. No compiler cache: an empty RUSTC_WRAPPER overrides
# a configuration's build.rustc-wrapper, and a cache such as kache rewrites the source paths that the
# backtrace and GDB show.
export CARGO_TARGET_DIR="$out/target" RUSTC_WRAPPER=""
# The dev and test profiles as the reader has them, cargo's defaults: a wrapper that sets lean debug
# information leaves GDB without the variables and thread names checked below.
export CARGO_PROFILE_DEV_DEBUG=true CARGO_PROFILE_TEST_DEBUG=true
unset CARGO_PROFILE_DEV_SPLIT_DEBUGINFO CARGO_PROFILE_TEST_SPLIT_DEBUGINFO
program="$CARGO_TARGET_DIR/aarch64-unknown-qnx/debug/hello-qnx"

trap '"$qnx_mac" vm stop >/dev/null 2>&1' EXIT
"$qnx_mac" vm start >"$out/vm.out" 2>&1
check "vm start in a home of its own" 0 "$?"

# Usage: cargo_in <name> <qnx-mac cargo arguments...>: standard output in $out/<name>.out, standard
# error in $out/<name>.err, the status in $status. Run from the project, as the reader does.
cargo_in() {
  local name="$1"
  shift
  (cd "$project" && "$qnx_mac" cargo "$@") >"$out/$name.out" 2>"$out/$name.err"
  status=$?
}

# Step 4: the client sends each word to the server thread, which replies with it in capitals.
cargo_in run run
check "cargo run: exit status 0" 0 "$status"
has_line "cargo run: hello from QNX" 'Hello from qnx on aarch64, process [0-9]+' "$out/run.out"
has_line "cargo run: the first reply" 'sent "hello", got "HELLO"' "$out/run.out"
has_line "cargo run: the second reply" 'sent "qnx", got "QNX"' "$out/run.out"
cargo_in words run -- one two
check "cargo run with words: exit status 0" 0 "$status"
has_line "cargo run with words: the first" 'sent "one", got "ONE"' "$out/words.out"
has_line "cargo run with words: the second" 'sent "two", got "TWO"' "$out/words.out"

# Step 5: the unit tests, on QNX.
cargo_in test test
check "cargo test: exit status 0" 0 "$status"
has_line "cargo test: the test of shout" 'test tests::shout_capitalizes \.\.\. ok' "$out/test.out"
has_line "cargo test: the test through the kernel" 'test tests::the_server_replies \.\.\. ok' "$out/test.out"
has_line "cargo test: both pass" 'test result: ok\. 2 passed; 0 failed; .*' "$out/test.out"

# Step 6: a word too long for the server panics, with status 101. With RUST_BACKTRACE=1, std prints
# "stack backtrace:"; its frames have no names on QNX 8.0 until std has rust-lang/backtrace-rs#789,
# so either is accepted. The fixed backtrace crate, from its git repository, names them today: the
# codelab's optional detour, made here in a copy of the project.
assert_line="$(line_of 'assert!(text.len() <= MAX_MESSAGE')"
call_line="$(line_of 'let reply = send(coid, word)?;')"
cargo_in panic --env RUST_BACKTRACE=1 run -- supercalifragilisticexpialidocious
check "a panic: exit status 101" 101 "$status"
has_line "a panic: where" "thread 'main' \\([0-9]+\\) panicked at src/main\\.rs:$assert_line:5:" "$out/panic.err"
has_line "a panic: the message" 'message too long: "supercalifragilisticexpialidocious"' "$out/panic.err"
has_line "a panic: std's backtrace" 'stack backtrace:' "$out/panic.err"
if grep -qE '^ +[0-9]+: hello_qnx::send$' "$out/panic.err"; then
  echo "note: this toolchain's std names the backtrace's frames: the codelab's step 6 can say so"
fi
detour="$out/detour"
mkdir -p "$detour"
cp -R "$project/Cargo.toml" "$project/Cargo.lock" "$project/src" "$detour/"
(cd "$detour" && cargo add backtrace --git https://github.com/rust-lang/backtrace-rs \
  --rev 0ddbaba89ef7de1a950fcc927e44cf2d8d687caf) >"$out/detour-add.out" 2>&1
check "the detour: cargo add backtrace" 0 "$?"
# The hook, as the codelab shows it, at the start of main.
hook="$(perl -0ne 'print $1 if /```rust\n(    std::panic::set_hook.*?)```/s' "$root/docs/codelabs/rust.md")"
check "the detour: the codelab shows the hook" yes "$([[ -n "$hook" ]] && echo yes || echo no)"
HOOK="$hook" perl -0pi -e 's/^fn main\(\) -> io::Result<\(\)> \{\n/$&$ENV{HOOK}\n/m' "$detour/src/main.rs"
(cd "$detour" && CARGO_TARGET_DIR="$out/detour-target" "$qnx_mac" cargo run -- supercalifragilisticexpialidocious) \
  >"$out/detour.out" 2>"$out/detour.err"
check "the detour: exit status 101" 101 "$?"
send_frame="$(grep -A1 -E '^ +[0-9]+: hello_qnx::send$' "$out/detour.err" | tail -1)"
check "the detour: the backtrace names send() at the panic's line" yes \
  "$([[ "$send_frame" =~ ^\ +at\ .*src/main\.rs:$assert_line:5$ ]] && echo yes || echo no)"
main_frame="$(grep -A1 -E '^ +[0-9]+: hello_qnx::main$' "$out/detour.err" | tail -1)"
check "the detour: and main() at its call" yes \
  "$([[ "$main_frame" =~ ^\ +at\ .*src/main\.rs:$((call_line + 4)):[0-9]+$ ]] && echo yes || echo no)"

# A GDB session with the commands in $out/<name>.in, run from the project: its output in
# $out/<name>.out, its status in $status. Now and then the SDP's GDB loses the program as a thread
# ends while it resumes it ("PC register is not available"), and qnx-mac says so; that session runs
# once more, as a person would run it again. Usage: debug_session <name> <program argument>
debug_session() {
  local attempt
  for attempt in 1 2; do
    (cd "$project" && "$qnx_mac" debug "$program" "$2" <"$out/$1.in") >"$out/$1.out" 2>&1
    status=$?
    grep -q "a thread ended as GDB resumed the program" "$out/$1.out" || return 0
    echo "note: $1: GDB lost the program as a thread ended (attempt $attempt)"
    cp "$out/$1.out" "$out/$1.lost.$attempt"
  done
}

# Step 7: GDB stops in the server thread before its reply, while the client waits in MsgSend, REPLY-
# blocked; the reply's bytes print, and the program then ends as usual. Then the panic's stack.
reply_line="$(line_of 'unsafe { MsgReply(rcvid')"
printf '%s\n' "break main.rs:$reply_line" continue "info threads" "print/c reply" continue >"$out/gdb.in"
debug_session gdb hello
check "debug: exit status 0" 0 "$status"
has_line "debug: the breakpoint in the server thread" \
  "Thread 2 \"server\" hit Breakpoint 2, hello_qnx::serve \\(chid=1\\) at src/main\\.rs:$reply_line" "$out/gdb.out"
has_line "debug: GDB shows the source line" "${reply_line}[[:space:]]+unsafe \\{ MsgReply\\(rcvid.*" "$out/gdb.out"
has_line "debug: the client is REPLY-blocked in MsgSend" '(\(gdb\) )? +1 +pid [0-9]+ tid 1 \(REPLY\) +MsgSend \(\)' "$out/gdb.out"
has_line "debug: the reply" "(\\(gdb\\) )?\\\$1 = Vec\\(size=5\\) = \\{72 'H', 69 'E', 76 'L', 76 'L', 79 'O'\}" "$out/gdb.out"
has_line "debug: the program goes on" 'sent "hello", got "HELLO".?' "$out/gdb.out"
has_line "debug: and ends" '\[Inferior 1 \(pid [0-9]+\) exited normally\]' "$out/gdb.out"
printf '%s\n' "break core::panicking::panic_fmt" continue bt continue >"$out/gdb-panic.in"
debug_session gdb-panic supercalifragilisticexpialidocious
check "debug the panic: exit status 0" 0 "$status"
has_line "debug the panic: bt names send() at the panic's line" \
  " +text=\"supercalifragilisticexpialidocious\"\\) at src/main\\.rs:$assert_line" "$out/gdb-panic.out"
has_line "debug the panic: and main() at its call" \
  "#2 +0x[0-9a-f]+ in hello_qnx::main \\(\\) at src/main\\.rs:$call_line" "$out/gdb-panic.out"
# _NTO_SIDE_CHANNEL goes in ConnectAttach's index, not its flags, where QNX ignores it and gives the
# connection a file descriptor's number (3): a side channel's ID is 0x40000000 (1073741824) or more.
send_coid="$(grep -oE 'hello_qnx::send \(coid=[0-9]+' "$out/gdb-panic.out" | head -1 | sed 's/.*coid=//')"
check "debug the panic: the connection is a side channel, outside the file descriptors" yes \
  "$([[ -n "$send_coid" && "$send_coid" -ge 1073741824 ]] && echo yes || echo no)"
has_line "debug the panic: the status, 101 in octal" '\[Inferior 1 \(pid [0-9]+\) exited with code 0145\]' "$out/gdb-panic.out"

# Step 8: coverage of the unit tests, with a runtime built from a local llvm-project checkout.
if [[ -z "${QNX_MAC_COVERAGE_SOURCES:-}" ]]; then
  echo "skipped: cargo --coverage (QNX_MAC_COVERAGE_SOURCES isn't set)"
else
  cargo_in coverage --coverage="$out/coverage" test
  check "cargo --coverage test: exit status 0" 0 "$status"
  has_line "cargo --coverage test: the summary" 'qnx-mac: coverage: [0-9.]+% of [0-9]+ lines, [0-9]+ of [0-9]+ functions; .*' \
    "$out/coverage.err"
  "$qnx_mac" coverage report "$out/coverage" --uncovered >"$out/uncovered.out" 2>"$out/uncovered.err"
  check "coverage report --uncovered: exit status 0" 0 "$?"
  # main() never runs under cargo test: its first line is in a range never run.
  main_line="$(line_of 'println!("Hello from')"
  check "coverage report --uncovered: main() never ran in the tests" yes "$(perl -ne '
      BEGIN { $line = shift } $found = 1 if m{/src/main\.rs:(\d+)(?:-(\d+))?$} && $line >= $1 && $line <= ($2 // $1);
      END { print $found ? "yes" : "no" }' "$main_line" "$out/uncovered.out")"
fi

"$qnx_mac" vm stop >/dev/null 2>&1
trap - EXIT
check "the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null)"

if [[ $failures -gt 0 ]]; then
  echo "codelab-rust: $failures FAILED"
  exit 1
fi
echo "codelab-rust: PASS"
