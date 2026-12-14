# Rust on QNX 8.0: a message-passing program, built, tested and debugged

**Time:** about 50 minutes · **Level:** new to QNX; you know C and a little Rust

QNX is a real-time operating system built around a microkernel. Its processes talk to each other by
*message passing*: one thread sends a message, the kernel copies it straight into the receiving
thread's buffer, and the sender waits until it gets a reply. In this codelab you write a Rust program
that does exactly that, on QNX 8.0, from your Mac.

## What you'll build

`hello-qnx`, a small Rust program for QNX 8.0 on 64-bit Arm. It starts a *server* thread, and its main
thread sends the server each word from the command line through QNX's kernel. The server replies with
the word in capital letters:

```text
Hello from qnx on aarch64, process 909329
sent "hello", got "HELLO"
sent "qnx", got "QNX"
```

You build it on your Mac, run it and its unit tests on QNX in a virtual machine, make it panic, stop it
in a debugger while one thread waits for the other, and measure which lines your tests reach.

## What you'll learn

- How Rust targets QNX 8.0, and why its standard library is built from source for it.
- QNX message passing: channels, connections, `MsgSend`, `MsgReceive` and `MsgReply`, and the
  blocked states a thread goes through while it talks to another.
- How to call QNX's kernel from Rust through its foreign function interface (FFI), and what `unsafe`
  means there.
- How a Rust program, its tests and its panics behave on QNX.
- How to debug a QNX process from your Mac with GDB, and what it shows of the threads' states.
- How to see which lines your tests run on QNX.

## What you need

- A Mac with Apple Silicon, with qnx-mac installed, set up, and `qnx-mac doctor` showing every check
  `ok`. The [Quick start](../../README.md#quick-start) in the README takes you there.
- [rustup](https://rustup.rs), Rust's toolchain installer, with the stable toolchain. This codelab was
  run with Rust 1.100.1; step 1 checks that yours knows QNX 8.0.
- Some Rust: `cargo new`, functions, `Result` and `?`. You don't need to know Rust's FFI.
- An Internet connection: step 6's optional detour fetches a crate from GitHub, and step 8 fetches
  part of LLVM once.
- Optional, for step 7: VS Code with Microsoft's C/C++ extension.

The finished code is in [`rust/`](rust/), exactly as you end up with it.

## 1. Set up Rust for QNX 8.0

Rust names each platform it builds for with a *target triple*. QNX 8.0 on 64-bit Arm is
`aarch64-unknown-qnx`. (The `nto-qnx700` and `nto-qnx710` targets are for the older QNX 7.0 and
7.1.) List the QNX targets your compiler knows:

```sh
rustc --print target-list | grep qnx
```

```text
aarch64-unknown-nto-qnx700
aarch64-unknown-nto-qnx710
aarch64-unknown-nto-qnx710_iosock
aarch64-unknown-qnx
i686-pc-nto-qnx700
x86_64-pc-nto-qnx710
x86_64-pc-nto-qnx710_iosock
x86_64-pc-qnx
```

`aarch64-unknown-qnx` is a *tier 3* target: Rust knows how to compile for it, but ships no prebuilt
standard library (`std`) for it. So cargo compiles `std` itself, from the source code of your
toolchain's standard library, the `rust-src` component. Install it:

```sh
rustup component add rust-src
```

```text
info: component rust-src is up to date
```

You'll build with `qnx-mac cargo` rather than plain `cargo`. It runs cargo with what QNX needs:

- the target, `aarch64-unknown-qnx`;
- cargo's `build-std`, which compiles `std` from `rust-src`. It is an unstable cargo feature, so on a
  stable toolchain qnx-mac sets `RUSTC_BOOTSTRAP=1` to allow it, and says so each time;
- `qnx-clang` as the linker, which links against QNX's own C library from your SDP;
- a *runner*, so that `cargo run` and `cargo test` run the program on QNX instead of on your Mac.

qnx-mac uses the toolchain rustup picks, so make sure rustup's `cargo` comes first on your `PATH`:

```sh
which cargo
```

```text
~/.cargo/bin/cargo
```

> **If it doesn't work:** if `which cargo` prints `/opt/homebrew/bin/cargo`, that is Homebrew's Rust,
> which Homebrew installed to build qnx-mac. Put rustup's first: add
> `export PATH="$HOME/.cargo/bin:$PATH"` at the end of your `~/.zprofile`, and open a new terminal.

## 2. Hello, QNX

Make a new Rust project:

```sh
cargo new hello-qnx
cd hello-qnx
```

```text
    Creating binary (application) `hello-qnx` package
note: see more `Cargo.toml` keys and their definitions at https://doc.rust-lang.org/cargo/reference/manifest.html
```

Build it for QNX:

```sh
qnx-mac cargo build
```

```text
qnx-mac: building std from source with RUSTC_BOOTSTRAP=1 on Rust 1.100.1 (stable); set QNX_MAC_RUST_TOOLCHAIN=nightly-<date> to use a nightly
   Compiling compiler_builtins v0.1.160 (~/.rustup/toolchains/stable-aarch64-apple-darwin/lib/rustlib/src/rust/library/compiler-builtins/compiler-builtins)
   Compiling core v0.0.0 (~/.rustup/toolchains/stable-aarch64-apple-darwin/lib/rustlib/src/rust/library/core)
...
   Compiling std v0.0.0 (~/.rustup/toolchains/stable-aarch64-apple-darwin/lib/rustlib/src/rust/library/std)
...
   Compiling hello-qnx v0.1.0 (~/hello-qnx)
    Finished `dev` profile [unoptimized + debuginfo] target(s) in 9.60s
```

The first build compiles `core`, `alloc` and `std` for QNX, which takes about ten seconds. Later
builds reuse them. The program lands in `target/aarch64-unknown-qnx/debug/`:

```sh
file target/aarch64-unknown-qnx/debug/hello-qnx
```

```text
target/aarch64-unknown-qnx/debug/hello-qnx: ELF 64-bit LSB pie executable, ARM aarch64, version 1 (GNU/Linux), dynamically linked, interpreter /usr/lib/ldqnx-64.so.2, BuildID[md5/uuid]=3087ab5012e1c28418d0a894a3be3c81, with debug_info, not stripped
```

It is an ordinary QNX program: an Arm ELF file whose dynamic linker is QNX's, `ldqnx-64.so.2`. Your
Mac can't run it, so run it on QNX:

```sh
qnx-mac cargo run
```

```text
qnx-mac: building std from source with RUSTC_BOOTSTRAP=1 on Rust 1.100.1 (stable); set QNX_MAC_RUST_TOOLCHAIN=nightly-<date> to use a nightly
    Finished `dev` profile [unoptimized + debuginfo] target(s) in 0.20s
     Running `/opt/homebrew/Cellar/qnx-mac/0.1.0/libexec/qnx-mac/cargo-runner -- target/aarch64-unknown-qnx/debug/hello-qnx`
qnx-mac: building the QNX image
qnx-mac: booting QNX 8.0 in QEMU
qnx-mac: QNX booted in 2s, running the program
Hello, world!
qnx-mac: exit status 0 after 0.0s
```

Cargo handed the program to qnx-mac's runner, which built a QNX image, booted QNX 8.0 in the QEMU
emulator, ran the program and shut QNX down. That took about 15 seconds. To run programs faster,
start a *persistent VM*, a QNX virtual machine that stays up between runs:

```sh
qnx-mac vm start
```

```text
state: running
qemu process: 22610
ssh: root@127.0.0.1 port 63199
console log: ~/.qnx-mac/vm/persistent/console.log
serial ports: 7, 0 attached (qnx-mac vm serial list)
```

Now make the program say where it runs. Replace `src/main.rs` with:

```rust
use std::env::consts::{ARCH, OS};

fn main() {
    println!("Hello from {OS} on {ARCH}, process {}", std::process::id());
}
```

Run it again:

```sh
qnx-mac cargo run
```

```text
qnx-mac: building std from source with RUSTC_BOOTSTRAP=1 on Rust 1.100.1 (stable); set QNX_MAC_RUST_TOOLCHAIN=nightly-<date> to use a nightly
   Compiling hello-qnx v0.1.0 (~/hello-qnx)
    Finished `dev` profile [unoptimized + debuginfo] target(s) in 0.33s
     Running `/opt/homebrew/Cellar/qnx-mac/0.1.0/libexec/qnx-mac/cargo-runner -- target/aarch64-unknown-qnx/debug/hello-qnx`
Hello from qnx on aarch64, process 729105
qnx-mac: exit status 0 after 0.3s
```

This time qnx-mac copied the program into the running VM over SSH and ran it there, in a couple of
seconds. `std::env::consts::OS` is `"qnx"`: Rust's name for QNX 8.0, which your code can also test
with `#[cfg(target_os = "qnx")]`.

> **If it doesn't work:** `qnx-mac cargo` stops before cargo runs, and says what to install, when the
> toolchain has no `rust-src` or doesn't know `aarch64-unknown-qnx`. If `qnx-mac vm start` fails, run
> `qnx-mac doctor`.

## 3. Call QNX from Rust

Rust can call any C function, as long as you tell it the function's name and types. QNX's kernel
calls are C functions in QNX's C library, so a Rust program can call them too.

The first one you need is `ChannelCreate`. A *channel* is where a server receives messages. Any
thread can create one, and it belongs to the thread's process; the kernel gives it a number, the
*channel ID*. In C, `ChannelCreate` takes an `unsigned` of flags and returns an `int`: the channel ID,
or -1 with the reason in `errno`.

Replace `src/main.rs` with:

```rust
use std::env::consts::{ARCH, OS};
use std::ffi::{c_int, c_uint};

// A QNX kernel call, from QNX's C library, declared by hand.
unsafe extern "C" {
    fn ChannelCreate(flags: c_uint) -> c_int;
}

fn main() {
    println!("Hello from {OS} on {ARCH}, process {}", std::process::id());
    let chid = unsafe { ChannelCreate(0) };
    println!("ChannelCreate returned {chid}");
}
```

What's new:

- `extern "C"` declares functions that follow C's calling convention. Rust can't read C headers, so
  you write each declaration yourself. `c_int` and `c_uint` are Rust's names for C's `int` and
  `unsigned`.
- The block is `unsafe extern`: Rust can't check that your declaration matches the real function. If
  you get a type wrong, nothing warns you, and the call goes wrong at run time.
- The call is in an `unsafe { }` block for the same reason. `unsafe` doesn't turn off Rust's checks.
  It marks the places where *you* promise what the compiler can't verify.
- The linker finds `ChannelCreate` in QNX's C library, `libc.so`. On your Mac there is no such
  function, which is why the program only links for QNX.

Run it:

```sh
qnx-mac cargo run
```

```text
qnx-mac: building std from source with RUSTC_BOOTSTRAP=1 on Rust 1.100.1 (stable); set QNX_MAC_RUST_TOOLCHAIN=nightly-<date> to use a nightly
   Compiling hello-qnx v0.1.0 (~/hello-qnx)
    Finished `dev` profile [unoptimized + debuginfo] target(s) in 0.31s
     Running `/opt/homebrew/Cellar/qnx-mac/0.1.0/libexec/qnx-mac/cargo-runner -- target/aarch64-unknown-qnx/debug/hello-qnx`
Hello from qnx on aarch64, process 819217
ChannelCreate returned 1
qnx-mac: exit status 0 after 0.3s
```

Your process now owns channel 1. Nobody sends to it yet. That is the next step.

## 4. Send a message from one thread to another

QNX message passing has three calls, and three blocked states:

| Call | Who | What happens |
| --- | --- | --- |
| `MsgSend` | the client | The kernel copies the message to the server. The client is *SEND-blocked* until the server receives it, then *REPLY-blocked* until the server replies. |
| `MsgReceive` | the server | The server is *RECEIVE-blocked* until a message arrives. The kernel copies it into the server's buffer and returns a *receive ID*, which names the client to reply to. |
| `MsgReply` | the server | The kernel copies the reply into the client's buffer, and the client's `MsgSend` returns the *status* the server gives. |

There's no queue and no shared memory: the kernel copies straight from one thread's buffer into the
other's, and the sender waits the whole time. A client sends to a *connection*, which links it to a
channel. `ConnectAttach` makes one from a node (0 is this machine), a process ID (0 is this process)
and the channel ID, and returns a *connection ID*. Its fourth argument, the *index*, is
`_NTO_SIDE_CHANNEL` (`0x40000000`): it asks for a connection ID outside the range of file
descriptors, as QNX's documentation recommends. The last argument, the flags, is 0.

In this program the server is a thread of the same process. The same calls work between processes,
and between machines on a QNX network.

Replace `src/main.rs` with the whole program:

```rust
use std::env::consts::{ARCH, OS};
use std::ffi::{c_int, c_long, c_uint, c_void};
use std::io;
use std::ptr;
use std::thread;

// QNX's kernel calls, which live in QNX's C library. Rust can't read C
// headers, so each function is declared here by hand, with Rust types of
// the same size as the C ones.
unsafe extern "C" {
    fn ChannelCreate(flags: c_uint) -> c_int;
    fn ConnectAttach(nd: u32, pid: i32, chid: c_int, index: c_uint, flags: c_int) -> c_int;
    fn MsgSend(
        coid: c_int,
        smsg: *const c_void,
        sbytes: usize,
        rmsg: *mut c_void,
        rbytes: usize,
    ) -> c_long;
    fn MsgReceive(chid: c_int, msg: *mut c_void, bytes: usize, info: *mut c_void) -> i64;
    fn MsgReply(rcvid: i64, status: c_long, msg: *const c_void, bytes: usize) -> c_int;
}

/// ConnectAttach's index for a connection ID that isn't a file descriptor's number.
const SIDE_CHANNEL: c_uint = 0x4000_0000;

/// The largest message the server takes, in bytes.
const MAX_MESSAGE: usize = 32;

/// Starts a server thread with a channel of its own, and returns a connection to it.
fn start_server() -> io::Result<c_int> {
    let chid = unsafe { ChannelCreate(0) };
    if chid == -1 {
        return Err(io::Error::last_os_error());
    }
    thread::Builder::new()
        .name("server".into())
        .spawn(move || serve(chid))?;

    // Node 0 is this machine, process 0 is this process.
    let coid = unsafe { ConnectAttach(0, 0, chid, SIDE_CHANNEL, 0) };
    if coid == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok(coid)
}

/// The server: receives each message and replies with it in capital letters.
fn serve(chid: c_int) {
    let mut message = [0u8; MAX_MESSAGE];
    loop {
        message.fill(0);
        let buf = message.as_mut_ptr().cast();
        // Blocks until a client sends. The kernel copies the message into `message`.
        let rcvid = unsafe { MsgReceive(chid, buf, MAX_MESSAGE, ptr::null_mut()) };
        if rcvid == -1 {
            eprintln!("server: MsgReceive failed: {}", io::Error::last_os_error());
            return;
        }
        let len = message.iter().take_while(|&&b| b != 0).count();
        let reply = shout(&message[..len]);
        let status = reply.len() as c_long;
        // Unblocks the client. The kernel copies `reply` into the client's buffer,
        // and the client's MsgSend returns `status`.
        unsafe { MsgReply(rcvid, status, reply.as_ptr().cast(), reply.len()) };
    }
}

/// What the server replies: the message in capital letters.
fn shout(message: &[u8]) -> Vec<u8> {
    message.to_ascii_uppercase()
}

/// The client: sends `text` to the server and waits for the reply.
fn send(coid: c_int, text: &str) -> io::Result<String> {
    assert!(text.len() <= MAX_MESSAGE, "message too long: {text:?}");
    let mut reply = [0u8; MAX_MESSAGE];
    let smsg = text.as_ptr().cast();
    let rmsg = reply.as_mut_ptr().cast();
    // Blocks until the server replies.
    let status = unsafe { MsgSend(coid, smsg, text.len(), rmsg, MAX_MESSAGE) };
    if status == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok(String::from_utf8_lossy(&reply[..status as usize]).into_owned())
}

fn main() -> io::Result<()> {
    println!("Hello from {OS} on {ARCH}, process {}", std::process::id());
    let coid = start_server()?;
    let mut words: Vec<String> = std::env::args().skip(1).collect();
    if words.is_empty() {
        words = vec!["hello".into(), "qnx".into()];
    }
    for word in &words {
        let reply = send(coid, word)?;
        println!("sent {word:?}, got {reply:?}");
    }
    Ok(())
}
```

How it works:

- **The declarations.** Each Rust type has the size of the C type in QNX's headers: `c_long` is C's
  `long`, 64 bits here; a receive ID is a 64-bit integer, `i64`; `usize` is C's `size_t`. A message
  is a pointer and a length, `*const c_void` and `usize`: the kernel copies raw bytes and doesn't
  care what they mean.
- **`start_server`** creates the channel, starts the server thread, named `server`, and attaches a
  connection to the channel. The thread gets the channel ID; `main` keeps the connection ID.
- **`serve`** waits in `MsgReceive`. The kernel copies at most `MAX_MESSAGE` bytes, the size of the
  buffer; a longer message would be cut short. Since the buffer was zeroed first, the text ends at
  the first zero byte. (`MsgReceive`'s last argument can ask the kernel for the message's real size,
  among other things; this program passes a null pointer and doesn't ask.) The reply's status is its
  length.
- **`send`** refuses a message that the server couldn't take whole, then waits in `MsgSend` until the
  reply has been copied into `reply`. `MsgSend` returns the server's status: the reply's length.
- **`.as_ptr().cast()`** turns a pointer to bytes into the `c_void` pointer the declaration asks for.
  The buffers outlive the calls, so the pointers stay valid while the kernel uses them.
- **Errors.** Each kernel call returns -1 on failure and leaves the reason in `errno`, which
  `io::Error::last_os_error()` reads.

Run it, then give it words of your own after `--`:

```sh
qnx-mac cargo run
qnx-mac cargo run -- message passing in rust
```

```text
qnx-mac: building std from source with RUSTC_BOOTSTRAP=1 on Rust 1.100.1 (stable); set QNX_MAC_RUST_TOOLCHAIN=nightly-<date> to use a nightly
   Compiling hello-qnx v0.1.0 (~/hello-qnx)
    Finished `dev` profile [unoptimized + debuginfo] target(s) in 0.38s
     Running `/opt/homebrew/Cellar/qnx-mac/0.1.0/libexec/qnx-mac/cargo-runner -- target/aarch64-unknown-qnx/debug/hello-qnx`
Hello from qnx on aarch64, process 909329
sent "hello", got "HELLO"
sent "qnx", got "QNX"
qnx-mac: exit status 0 after 0.3s
qnx-mac: building std from source with RUSTC_BOOTSTRAP=1 on Rust 1.100.1 (stable); set QNX_MAC_RUST_TOOLCHAIN=nightly-<date> to use a nightly
    Finished `dev` profile [unoptimized + debuginfo] target(s) in 0.18s
     Running `/opt/homebrew/Cellar/qnx-mac/0.1.0/libexec/qnx-mac/cargo-runner -- target/aarch64-unknown-qnx/debug/hello-qnx message passing in rust`
Hello from qnx on aarch64, process 999441
sent "message", got "MESSAGE"
sent "passing", got "PASSING"
sent "in", got "IN"
sent "rust", got "RUST"
qnx-mac: exit status 0 after 0.3s
```

Each line is one round trip through the kernel: send, receive, reply.

## 5. Run unit tests on QNX

Tests that call QNX must run on QNX. Add a test module at the end of `src/main.rs`:

```rust
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shout_capitalizes() {
        assert_eq!(shout(b"qnx 8.0"), b"QNX 8.0");
    }

    #[test]
    fn the_server_replies() {
        let coid = start_server().unwrap();
        assert_eq!(send(coid, "message passing").unwrap(), "MESSAGE PASSING");
    }
}
```

The first test checks plain Rust code. The second starts a server of its own and sends it a message
through the kernel. Run them:

```sh
qnx-mac cargo test
```

```text
qnx-mac: building std from source with RUSTC_BOOTSTRAP=1 on Rust 1.100.1 (stable); set QNX_MAC_RUST_TOOLCHAIN=nightly-<date> to use a nightly
   Compiling test v0.0.0 (~/.rustup/toolchains/stable-aarch64-apple-darwin/lib/rustlib/src/rust/library/test)
   Compiling rustc-std-workspace-std v1.99.0 (~/.rustup/toolchains/stable-aarch64-apple-darwin/lib/rustlib/src/rust/library/rustc-std-workspace-std)
   Compiling getopts v0.2.24
   Compiling hello-qnx v0.1.0 (~/hello-qnx)
    Finished `test` profile [unoptimized + debuginfo] target(s) in 1.21s
     Running unittests src/main.rs (target/aarch64-unknown-qnx/debug/build/hello-qnx/409c7cb050e218f0/out/hello_qnx-409c7cb050e218f0)

running 2 tests
test tests::shout_capitalizes ... ok
test tests::the_server_replies ... ok

test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.03s

qnx-mac: exit status 0 after 0.4s
```

Cargo compiled Rust's test harness for QNX too, built a test program, and gave it to the runner,
which ran it on QNX. A failing test makes `qnx-mac cargo test` exit with 101, as plain `cargo test`
does. Rust runs tests in parallel threads, so each test that needs a server starts its own.

## 6. A panic, and its backtrace

Send the server a word longer than its 32-byte buffer:

```sh
qnx-mac cargo run -- supercalifragilisticexpialidocious
```

```text
qnx-mac: building std from source with RUSTC_BOOTSTRAP=1 on Rust 1.100.1 (stable); set QNX_MAC_RUST_TOOLCHAIN=nightly-<date> to use a nightly
   Compiling hello-qnx v0.1.0 (~/hello-qnx)
    Finished `dev` profile [unoptimized + debuginfo] target(s) in 0.35s
     Running `/opt/homebrew/Cellar/qnx-mac/0.1.0/libexec/qnx-mac/cargo-runner -- target/aarch64-unknown-qnx/debug/hello-qnx supercalifragilisticexpialidocious`
Hello from qnx on aarch64, process 1179665

thread 'main' (1) panicked at src/main.rs:76:5:
message too long: "supercalifragilisticexpialidocious"
note: run with `RUST_BACKTRACE=1` environment variable to display a backtrace
qnx-mac: exit status 101 after 0.3s
```

The `assert!` in `send` panicked. Rust unwound the main thread's stack, and the process exited with
status 101, Rust's status for a panic; `qnx-mac cargo run` exits with it too.

A program on QNX gets none of your Mac's environment variables, so pass `RUST_BACKTRACE` with
`--env`, which goes before the cargo command:

```sh
qnx-mac cargo --env RUST_BACKTRACE=1 run -- supercalifragilisticexpialidocious
```

```text
qnx-mac: building std from source with RUSTC_BOOTSTRAP=1 on Rust 1.100.1 (stable); set QNX_MAC_RUST_TOOLCHAIN=nightly-<date> to use a nightly
    Finished `dev` profile [unoptimized + debuginfo] target(s) in 0.19s
     Running `/opt/homebrew/Cellar/qnx-mac/0.1.0/libexec/qnx-mac/cargo-runner --env RUST_BACKTRACE=1 -- target/aarch64-unknown-qnx/debug/hello-qnx supercalifragilisticexpialidocious`
Hello from qnx on aarch64, process 1269777

thread 'main' (1) panicked at src/main.rs:76:5:
message too long: "supercalifragilisticexpialidocious"
stack backtrace:
note: Some details are omitted, run with `RUST_BACKTRACE=full` for a verbose backtrace.
qnx-mac: exit status 101 after 0.3s
```

`stack backtrace:` is empty. To name a frame, Rust's standard library looks up its address in the
program and the libraries the process has loaded. It finds those with `dl_iterate_phdr`, but its copy
of the `backtrace` crate asked for that only on QNX 7 (`target_os = "nto"`), not on QNX 8.0
(`target_os = "qnx"`). So on QNX 8.0 it found no loaded objects, and no frame had a name.

That is fixed upstream, in [rust-lang/backtrace-rs#789](https://github.com/rust-lang/backtrace-rs/pull/789),
merged in November 2026. It reaches your toolchain when Rust updates its copy of the crate; Rust
1.100.1 and the nightly of 2026-12-02 don't have it yet. To check yours, look for `"qnx"` in that
copy's source; no output means it doesn't have the fix yet:

```sh
grep -n 'target_os = "qnx"' "$(rustc --print sysroot)/lib/rustlib/src/rust/library/backtrace/src/symbolize/gimli.rs"
```

Once it prints a line, run the `RUST_BACKTRACE=1` command again, and the frames have names. Until
then, step 7 shows the same stack in GDB.

<details>
<summary><b>Optional detour: see the fix at work today</b></summary>

The fixed crate works today from its git repository. Add it at the commit that merged the fix:

```sh
cargo add backtrace --git https://github.com/rust-lang/backtrace-rs --rev 0ddbaba89ef7de1a950fcc927e44cf2d8d687caf
```

Then make it print the backtrace when the program panics: put these lines at the start of `main`,
before the `println!`:

```rust
    std::panic::set_hook(Box::new(|info| {
        eprintln!("{info}");
        eprintln!("{:?}", backtrace::Backtrace::new());
    }));
```

```sh
qnx-mac cargo run -- supercalifragilisticexpialidocious
```

```text
...
Hello from qnx on aarch64, process 1359889
panicked at src/main.rs:76:5:
message too long: "supercalifragilisticexpialidocious"
   0: hello_qnx::main::{closure#0}
             at ~/hello-qnx/src/main.rs:91:27
...
   6: core::panicking::panic_fmt
             at /rustc/20ddd01716a87c0fcf06ae4752d85a4abc15bcdf/library/core/src/panicking.rs:80:14
   7: hello_qnx::send
             at ~/hello-qnx/src/main.rs:76:5
   8: hello_qnx::main
             at ~/hello-qnx/src/main.rs:100:21
...
  24: main
  25: _start
...
qnx-mac: exit status 101 after 1.7s
```

Every frame has its function, file and line: `send` panicked at line 76, called from `main`. Now
undo the detour before you go on: remove the crate, and delete the four lines of the hook.

```sh
cargo remove backtrace
```

With that crate linked in, QNX's GDB (step 7) didn't name the program's threads, and the finished
code doesn't need it. (`cargo remove` also drops the `[dependencies]` line, which is empty again;
that changes nothing.)

</details>

## 7. Debug it on QNX

`qnx-mac debug` runs QNX's debug agent, `pdebug`, in the VM, and the SDP's GDB in a container on your
Mac, connected to each other. Build the program first, then start it under GDB with the word `hello`:

```sh
qnx-mac cargo build
qnx-mac debug target/aarch64-unknown-qnx/debug/hello-qnx hello
```

GDB stops at the program's entry point and gives you its prompt. Set a breakpoint on the server's
`MsgReply` line, line 65 of `src/main.rs`, and continue. The commands are the lines after `(gdb)`:

```text
qnx-mac: copying the program to QNX
qnx-mac: starting GDB in the container
Source directories searched: /opt/qnx-mac-debug/rust-printers:$cdir:$cwd
Reading symbols from ~/hello-qnx/target/aarch64-unknown-qnx/debug/hello-qnx...
Remote target is little-endian
Temporary breakpoint 1 at 0x7b7e8
Remote: /tmp/qnx-mac-74e24acf254cdd66/hello-qnx
[New pid 1863709 tid 1]

Temporary breakpoint 1, 0x000000001013b7e8 in main ()
(gdb) break main.rs:65
Breakpoint 2 at 0x1013b700: file src/main.rs, line 65.
(gdb) continue
Continuing.
Hello from qnx on aarch64, process 1863709
[New pid 1863709 tid 2]
[Switching to pid 1863709 tid 2]

Thread 2 "server" hit Breakpoint 2, hello_qnx::serve (chid=1) at src/main.rs:65
65	        unsafe { MsgReply(rcvid, status, reply.as_ptr().cast(), reply.len()) };
```

The server thread has received `hello` and is about to reply. Look at both threads:

```text
(gdb) info threads
  Id   Target Id                            Frame 
  1    pid 1863709 tid 1 (REPLY)            MsgSend ()
    at /builds/workspace/QNXOS_805/build_aarch64/lib/c/kercalls/aarch64/MsgSend.S:9
* 2    pid 1863709 tid 2 "server" (STOPPED) hello_qnx::serve (chid=1) at src/main.rs:65
```

This is message passing, seen from inside. Thread 1, the client, is **REPLY-blocked** in `MsgSend`:
the server has its message, and the client can't run until the server replies. Thread 2 is the one
GDB stopped, with the name the program gave it. Look at the reply the server is about to send, and
at how the thread got here:

```text
(gdb) print/c reply
$1 = Vec(size=5) = {72 'H', 69 'E', 76 'L', 76 'L', 79 'O'}
(gdb) bt 3
#0  hello_qnx::serve (chid=1) at src/main.rs:65
#1  0x000000001013eb90 in hello_qnx::start_server::{closure#0} () at src/main.rs:38
#2  0x000000001013a7dc in std::sys::backtrace::__rust_begin_short_backtrace<hello_qnx::start_server::{closure_env#0}, ()> (f=...)
    at /rustc/20ddd01716a87c0fcf06ae4752d85a4abc15bcdf/library/std/src/sys/backtrace.rs:166
(More stack frames follow...)
(gdb) continue
Continuing.
sent "hello", got "HELLO"
[Inferior 1 (pid 1863709) exited normally]
No inferior.
(gdb) quit
```

`continue` let the server reply; the client woke up and printed the reply. GDB understands Rust:
`print` showed a `Vec` with its contents, and the stack has Rust names.

GDB also gives you the panic's stack today, while `RUST_BACKTRACE` can't. Start the program with the
long word, and stop where every Rust panic goes through, `core::panicking::panic_fmt`:

```sh
qnx-mac debug target/aarch64-unknown-qnx/debug/hello-qnx supercalifragilisticexpialidocious
```

```text
...
Temporary breakpoint 1, 0x000000001013b7e8 in main ()
(gdb) break core::panicking::panic_fmt
Breakpoint 2 at 0x102469e4: file src/panicking.rs, line 74.
(gdb) continue
Continuing.
Hello from qnx on aarch64, process 2125853
[New pid 2125853 tid 2]

Thread 1 hit Breakpoint 2, core::panicking::panic_fmt (fmt=...) at src/panicking.rs:74
74	        Location::caller(),
(gdb) bt
#0  core::panicking::panic_fmt (fmt=...) at src/panicking.rs:74
#1  0x000000001013b4dc in hello_qnx::send (coid=1073741825, text="supercalifragilisticexpialidocious")
    at src/main.rs:76
#2  0x000000001013b344 in hello_qnx::main () at src/main.rs:96
(gdb) continue
Continuing.

thread 'main' (1) panicked at src/main.rs:76:5:
message too long: "supercalifragilisticexpialidocious"
note: run with `RUST_BACKTRACE=1` environment variable to display a backtrace
[Inferior 1 (pid 2125853) exited with code 0145]
No inferior.
(gdb) quit
```

The stack shows `send` at line 76, with its arguments, called from `main` at line 96. Its `coid`,
1073741825, is `0x40000001`: a side-channel connection ID, outside the file descriptors. GDB
prints the exit status in octal: 0145 is 101. When the session ends, qnx-mac stops the program and
`pdebug`, and the VM stays up.

### The same in VS Code

qnx-mac can write VS Code's debug configuration for you. In the project's directory:

```sh
qnx-mac editor --vscode --program target/aarch64-unknown-qnx/debug/hello-qnx
```

```text
qnx-mac: wrote ./.clangd: .c files get qnx-clang's flags, C++ files qnx-clang++'s, .h files are C (the project has no C++ files)
qnx-mac: wrote ~/.qnx-mac/qnx800/.clangd, so that the SDP's headers open with QNX's flags
qnx-mac: wrote ./.vscode/settings.json
qnx-mac: wrote ./.vscode/extensions.json
qnx-mac: wrote ./.vscode/launch.json
...
```

The line about `~/.qnx-mac/qnx800/.clangd` appears only the first time qnx-mac writes that file,
so you may not see it.

The `.clangd` files are for C and C++ code, which this project doesn't have. The file that matters
here is `.vscode/launch.json`, with a configuration named **QNX: debug a program** that runs
`qnx-mac debug` through Microsoft's C/C++ extension. With the persistent VM running:

1. Open the project in VS Code, and install the C/C++ extension if VS Code offers it.
2. Click left of line 65 of `src/main.rs`, the `MsgReply` line, to set a breakpoint.
3. In **Run and Debug**, choose **QNX: debug a program** and press Enter to accept the program.
   To give it words, add them after the program in the configuration's `miDebuggerArgs`.

The program stops at line 65 in the thread named `server`. **Call Stack** lists both threads, and the
Debug Console shows GDB's lines, such as
`Thread 2 "server" hit Breakpoint 1, hello_qnx::serve (chid=1) at src/main.rs:65`.

> **If it doesn't work:** now and then, as the program ends, GDB prints `PC register is not available`
> and qnx-mac says that a thread ended as GDB resumed the program. Type `quit`, and start the session
> again. VS Code's Debug Console may warn that `qnx-gdb` "is not signed"; the session works anyway.
> If GDB says `src/main.rs: No such file or directory`, run `qnx-mac debug` from the project's
> directory, and build without a compiler cache (`RUSTC_WRAPPER=`): a cache such as sccache or kache
> can rewrite the source paths that GDB reads.

## 8. See which lines your tests run

`qnx-mac cargo --coverage` builds your crate with Rust's source-based code coverage. Each program
counts which parts of its code ran, and writes the counts to a *profile* file when it exits, on QNX.
qnx-mac brings the profiles back to your Mac:

```sh
qnx-mac cargo --coverage test
```

```text
qnx-mac: building std from source with RUSTC_BOOTSTRAP=1 on Rust 1.100.1 (stable); set QNX_MAC_RUST_TOOLCHAIN=nightly-<date> to use a nightly
qnx-mac: fetching compiler-rt's profile runtime at llvmorg-23.1.7 from https://github.com/llvm/llvm-project, once per LLVM version (a sparse, shallow clone of about 30 MB), for coverage
qnx-mac: building compiler-rt's profile runtime for QNX from llvmorg-23.1.7, for coverage
qnx-mac: built ~/.qnx-mac/coverage/runtime/23.1.7/libclang_rt.profile.a (152346 bytes) from llvmorg-23.1.7 in 1s
   Compiling shlex v2.0.1
   Compiling find-msvc-tools v0.1.11
   Compiling cc v1.4.3
   Compiling profiler_builtins v0.0.0 (~/.rustup/toolchains/stable-aarch64-apple-darwin/lib/rustlib/src/rust/library/profiler_builtins)
   Compiling hello-qnx v0.1.0 (~/hello-qnx)
    Finished `test` profile [unoptimized + debuginfo] target(s) in 1.45s
     Running unittests src/main.rs (target/aarch64-unknown-qnx/debug/build/hello-qnx/4ee3d61e7d73e1ad/out/hello_qnx-4ee3d61e7d73e1ad)

running 2 tests
test tests::shout_capitalizes ... ok
test tests::the_server_replies ... ok

test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.04s

qnx-mac: exit status 0 after 0.4s
qnx-mac: coverage: 74.6% of 63 lines, 8 of 9 functions; qnx-mac coverage report ~/hello-qnx/qnx-coverage for the details
```

The first time, qnx-mac fetched and built the part of LLVM that writes profiles, for QNX. The profiles
are in `qnx-coverage/`. List the lines the tests never ran:

```sh
qnx-mac coverage report --uncovered
```

```text
~/hello-qnx/src/main.rs:34
~/hello-qnx/src/main.rs:43
~/hello-qnx/src/main.rs:83
~/hello-qnx/src/main.rs:88-100
```

Lines 34, 43 and 83 return the error of a kernel call that failed: `ChannelCreate`, `ConnectAttach`
and `MsgSend` all succeeded in the tests. Lines 88 to 100 are `main`, which no test calls. That is
the function the tests missed: 8 of 9 functions ran. Add `qnx-coverage/` to your `.gitignore`: the
profiles are build output.

## 9. What you built

You wrote a Rust program for QNX 8.0 and ran it on QNX, from your Mac:

- `qnx-mac cargo` built Rust's standard library for `aarch64-unknown-qnx` from source, and linked
  your program against QNX's C library.
- Your program called QNX's kernel through hand-written FFI declarations: a channel, a connection,
  and a message sent, received and replied to, with the kernel copying each one between threads.
- Its unit tests ran on QNX, one of them through the kernel.
- A panic exited with status 101. Its backtrace has names once your toolchain has the upstream fix,
  and in GDB today.
- In GDB you saw message passing from inside: the client REPLY-blocked in `MsgSend` while the server
  thread held its message.
- Coverage showed which lines your tests ran on QNX.

The finished code is in [`rust/`](rust/).

## Next steps

- [Rust](../../README.md#rust) in qnx-mac's README: everything `qnx-mac cargo` sets, `--json` for
  scripts, `--release`, crates with C code through the `cc` crate, and what doesn't work yet.
- [Debugging](../../README.md#debugging), [Debugging from an editor](../../README.md#debugging-from-an-editor),
  and [Code coverage](../../README.md#code-coverage) in the README.
- [The persistent VM](../../README.md#the-persistent-vm): how qnx-mac runs programs in it.
- QNX's documentation on message passing: the
  [Interprocess Communication](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.sys_arch/topic/ipc.html)
  chapter of the System Architecture guide, and
  [Message Passing](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.getting_started/topic/s1_msg.html)
  in Getting Started with the QNX OS.
- The reference pages of the calls you used:
  [ChannelCreate](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/c/channelcreate.html),
  [ConnectAttach](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/c/connectattach.html),
  [MsgSend](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/m/msgsend.html),
  [MsgReceive](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/m/msgreceive.html)
  and [MsgReply](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/m/msgreply.html).
- Rust's own pages: its [QNX targets](https://doc.rust-lang.org/rustc/platform-support/nto-qnx.html),
  and the Rustonomicon's chapter on [FFI](https://doc.rust-lang.org/nomicon/ffi.html).
- The [other codelabs](README.md): [message passing in C](message-passing.md), with a named server
  and pulses, and [debugging a QNX program](debugging.md).
- When you're done, stop the VM with `qnx-mac vm stop`.
