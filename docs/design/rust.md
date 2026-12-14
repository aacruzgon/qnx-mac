# Rust for QNX with qnx-mac

Status: design, not implemented. Working name `qnx-mac cargo`.

Build Rust programs for QNX 8.0 aarch64le with qnx-mac's toolchain (Homebrew Clang and lld against
the SDP's target files), and run and debug them with `qnx-mac run` and `qnx-mac debug` like C
programs.

Labels: **[tested]** (run on this Mac on 2026-11-11, command given), **[docs]**, **[VM]** (run on QNX in a
persistent VM on 2026-11-12, with `qnx-mac run` and `qnx-mac debug`).

## Contents

- [Summary](#summary)
- [Sources and versions](#sources-and-versions)
- [Rust's QNX targets](#rusts-qnx-targets)
- [What the spike built](#what-the-spike-built)
- [How cargo links through qnx-mac](#how-cargo-links-through-qnx-mac)
- [C code in Rust crates: the cc crate](#c-code-in-rust-crates-the-cc-crate)
- [Toolchain: nightly or a stable release](#toolchain-nightly-or-a-stable-release)
- [qnx-mac cargo](#qnx-mac-cargo)
- [Running, testing and debugging](#running-testing-and-debugging)
- [Backtraces on QNX 8.0](#backtraces-on-qnx-80)
- [What works and what doesn't](#what-works-and-what-doesnt)
- [MCP tools](#mcp-tools)
- [Tests](#tests)
- [Size](#size)
- [Open questions](#open-questions)

## Summary

- Rust's QNX 8.0 target is **`aarch64-unknown-qnx`** (tier 3), not `aarch64-unknown-nto-qnx800`,
  which no installed toolchain knows **[tested]**. It needs `std` built from source
  (`-Zbuild-std`, the `rust-src` component) and, by default, `qcc` as the linker.
- With `qnx-clang` as the linker instead, `cargo build -Zbuild-std=std,panic_unwind --target
  aarch64-unknown-qnx` builds `std` and a threaded program in 12 to 14 s, with no change to qnx-mac
  **[tested]**. The binary is a QNX aarch64le PIE that needs `libgcc_s.so.1` and `libc.so.6`.
- On QNX **[VM]**: threads, `Mutex`, `catch_unwind`, panics with exit status 101, `panic = "abort"`
  (SIGABRT), `cargo test` through the runner (doctests too) and `qnx-mac debug` all work. Backtraces
  unwind but aren't symbolised, because std's copy of backtrace-rs lacks `target_os = "qnx"` in one
  list. Adding it fixes them **[VM]**; a report to rust-lang/backtrace-rs is being
  prepared.
- Two crates written for `no_std` boards build as dependencies of a `std` program for QNX, and that
  program's checks pass on the Mac **[tested]** and on QNX **[VM]**. Their own unit tests pass on QNX too.
- `qnx-mac cargo` wraps cargo: target, `-Zbuild-std`, linker, C compiler and runner set, so that
  `qnx-mac cargo build`, `run` and `test` work, `run` and `test` executing on QNX.
- One driver change is needed, for crates with C code: the `cc` crate passes
  `--target=aarch64-unknown-unknown`, which `qnx-clang` refuses **[tested]**.

## Sources and versions

| What | Version, date |
| --- | --- |
| rustc platform support, [`platform-support.md`](https://github.com/rust-lang/rust/blob/main/src/doc/rustc/src/platform-support.md) and [`platform-support/nto-qnx.md`](https://github.com/rust-lang/rust/blob/main/src/doc/rustc/src/platform-support/nto-qnx.md) | rust-lang/rust `main` at `ee8268e23d0e2e308b52e4f63df69afb69bc61a4` (2026-11-11) |
| The target's definition, `compiler/rustc_target/src/spec/targets/aarch64_unknown_qnx.rs` and `spec/base/qnx_sdp.rs` | same commit |
| Toolchains used | `nightly-2026-11-06` (rustc 1.101.0-nightly, commit date 2026-11-05, with `rust-src`), `1.99.1` (2026-10-13, with `rust-src`) |
| `cc` crate | 1.x as resolved from crates.io on 2026-11-11 |
| backtrace-rs | `main` at `148c9de` (2026-10-28); rust-lang/rust `main` pins `d902726` (2026-06-11) as `library/backtrace` |
| GDB in the SDP | `ntoaarch64-gdb` 14.2 (qnx800-gdb-14.2-release-55), built with Python |

Nothing was installed for the spike: the owner's Mac already had `nightly-2026-11-06` and `1.99.1`
with `rust-src`. No default toolchain or project pin was changed.

## Rust's QNX targets

From `platform-support/nto-qnx.md` **[docs]**, all tier 3:

| Target | QNX | std |
| --- | --- | --- |
| `aarch64-unknown-qnx` | SDP 8.0 and later | "in progress" (`?`) |
| `x86_64-pc-qnx` | SDP 8.0 and later | "in progress" |
| `aarch64-unknown-nto-qnx710`, `x86_64-pc-nto-qnx710` | SDP 7.1, io-pkt | yes |
| `aarch64-unknown-nto-qnx710_iosock`, `x86_64-pc-nto-qnx710_iosock` | SDP 7.1, io-sock | "in progress" |
| `aarch64-unknown-nto-qnx700`, `i686-pc-nto-qnx700` | SDP 7.0 | `?`, no |

- For SDP 8.0, `target_os = "qnx"` and there is no `target_env`; the 7.x targets have
  `target_os = "nto"` and `target_env = "nto70"`, `"nto71"` or `"nto71_iosock"` **[docs]**. Code that
  tests `target_os = "nto"` doesn't match QNX 8.0.
- Tier 3: no prebuilt `std`, no CI. "You must either build Rust with the target enabled, or build
  your own copy of `core` by using `build-std` or similar" **[docs]**.
- `rustc --print target-list` lists `aarch64-unknown-qnx` and `x86_64-pc-qnx` in 1.99.1 and in
  nightly 1.101 **[tested]**.
- The definition **[docs, and `rustc -Z unstable-options --print target-spec-json --target
  aarch64-unknown-qnx`, tested]**: LLVM target `aarch64-unknown-unknown`, features `+v8a`, linker
  `qcc` with the GNU cc flavour and the pre-link argument `-Vgcc_ntoaarch64le_cxx`, PIE, full RELRO,
  `default-uwtable` (for backtraces), `has-thread-local: false`, dynamic linking.

## What the spike built

| Program | What it does | Result |
| --- | --- | --- |
| `hello` | prints, 4 named threads summing with `Arc<Mutex>`, `catch_unwind`, an uncaught panic, `Backtrace::force_capture` | built: debug 15 MB, release 586 KB (with 1.99.1), release with `panic = "abort"` 488 KB **[tested]**; on QNX all of it works, except that backtraces aren't symbolised (below) **[VM]** |
| `hwdemo` | uses two `no_std` crates (a COBS framing crate and a positioning crate, MIT/Apache) with their `std` features; encodes and decodes a frame, solves a position, runs the crate's embedded self-test; can read or write frames on a serial device | built; on the Mac: "1 frame decoded", position (1.200, 0.900) Consistent, self-test passed **[tested]**; the same on QNX **[VM]**, and it read and wrote the serial ports and commanded the real board in the [serial-bridge](serial-bridge.md) tests |
| the two crates' own tests | `cargo test --no-run --target aarch64-unknown-qnx` | four test binaries built **[tested]**; on QNX: the framing crate's 28 unit tests and the positioning crate's 40 pass; its two integration-test binaries fail where they read fixture files (below), and one is slow under emulation **[VM]** |
| `ccdemo` | a build script compiles C (calls `ChannelCreate`) with the `cc` crate | see [the cc crate](#c-code-in-rust-crates-the-cc-crate) |

The crates were copies in a scratch directory; nothing from them is in this repository.

## How cargo links through qnx-mac

`.cargo/config.toml` with `[target.aarch64-unknown-qnx] linker = "<qnx-mac>/bin/qnx-clang"` is all
it takes **[tested]**. rustc runs (from `--print link-args`, abridged):

```text
qnx-clang -mfix-cortex-a53-843419 -Vgcc_ntoaarch64le_cxx <objects and rlibs>
  -Wl,--as-needed -Wl,-Bstatic <rlibs> -Wl,-Bdynamic -lgcc_s -lc -lm -lsocket -lregex -lfsnotify
  -Wl,--eh-frame-hdr -Wl,-z,noexecstack -o <out> -Wl,--gc-sections -pie -Wl,-z,relro,-z,now -nodefaultlibs
```

Why it works with the driver as it is:

- `-mfix-cortex-a53-843419` and `-Vgcc_ntoaarch64le_cxx` (qcc's way to pick a compiler) are
  compile options to `qnx-clang`, and there is nothing to compile in a link, so they are dropped.
- `-nodefaultlibs` keeps the driver's own library list out; rustc names its libraries itself. The
  driver still adds `crt1.o`, `crti.o`, `crtbegin.o`, `crtend.o`, `crtn.o`, the dynamic linker
  `/usr/lib/ldqnx-64.so.2`, `--no-rosegment` (which QNX needs) and the SDP's library directories.
- All six libraries are in the SDP's `aarch64le/lib` **[tested]**; `--as-needed` keeps only
  `libgcc_s.so.1` and `libc.so.6` for these programs **[tested: `llvm-readelf -d`]**. A program using
  sockets will need `libsocket.so.4` on QNX; it is in the image, and so are `libregex.so.1` and
  `libfsnotify.so.1` (the image's `system.build`) **[VM]**.
- Unwinding goes through `libgcc_s.so.1`, not the driver's static `-lgcc_eh`, because of
  `-nodefaultlibs`.

## C code in Rust crates: the cc crate

Crates with C (through `cc` in a build script) are common. **[tested]**:

1. With nothing set, cc-rs runs `qcc` (the target's default linker name) and fails: "failed to find
   tool "qcc"".
2. With `CC_aarch64_unknown_qnx=qnx-clang` and `AR_aarch64_unknown_qnx=qnx-ar`, cc-rs detects Clang
   and adds `--target=aarch64-unknown-unknown` (the LLVM target) and `-Vgcc_ntoaarch64le_cxx`;
   `qnx-clang` refuses the first: "--target=aarch64-unknown-unknown is not supported: qnx-clang always
   builds for QNX 8.0 aarch64le".
3. With `CRATE_CC_NO_DEFAULTS=1` as well, it builds and links. But that also drops cc-rs's
   optimisation, debug-info and PIC flags from the profile.

**Recommended driver change**: `qnx-clang` accepts `--target=` and `-target` when the value is
`aarch64-unknown-unknown`, `aarch64-unknown-qnx`, `aarch64-unknown-nto-qnx800` or
`aarch64-unknown-nto-qnx8.0.0` (its own `-dumpmachine`), and ignores it, since it builds for that
anyway; it keeps refusing any other target. It drops `-V<anything>` likewise. `tests/driver-args.sh`
gets cases for each, and for a different target still refused. `qnx-mac cargo` then sets `CC`, `CXX`
and `AR` for the target without `CRATE_CC_NO_DEFAULTS`.

## Toolchain: nightly or a stable release

`-Zbuild-std` is unstable: cargo accepts it on a nightly, or on a release with `RUSTC_BOOTSTRAP=1`.
Both worked **[tested]**: `nightly-2026-11-06`, and `1.99.1` with `RUSTC_BOOTSTRAP=1`, each with its
`rust-src`.

| | Nightly | A release with `RUSTC_BOOTSTRAP=1` |
| --- | --- | --- |
| Supported by the Rust project | yes, for `build-std` | no: `RUSTC_BOOTSTRAP` is an escape hatch, and it also lets the program's own code use unstable features |
| Matches a project that pins a release (`rust-toolchain.toml`) | no: a second toolchain to install and keep | yes |
| Reproducible | if a dated nightly is pinned | yes |

**Recommendation**: `qnx-mac cargo` uses the toolchain rustup resolves for the project, as cargo
does. If it isn't a nightly, it sets `RUSTC_BOOTSTRAP=1` and says so once on standard error ("building
std from source with RUSTC_BOOTSTRAP=1 on Rust 1.99.1; set QNX_MAC_RUST_TOOLCHAIN=nightly-... to use a
nightly"). `QNX_MAC_RUST_TOOLCHAIN` picks another toolchain (`cargo +<toolchain>`). This is a decision
for the owner.

Which cargo runs: rustup's, found on `PATH`, else where its documentation says it installs itself,
Cargo's bin directory (`$CARGO_HOME/bin`), else `~/.cargo/bin`, where rustup stays when `CARGO_HOME`
names another folder for builds: a program started outside a login shell (an editor's, an MCP
client's) may have neither on `PATH`. Without rustup, the messages say where it was looked for
("rustup wasn't found (not on PATH or in ...)"), never that it isn't installed. `qnx-mac cargo` runs the
proxies beside rustup (`cargo`, `rustc`), in the folder of rustup's own file once its links are
followed, with `RUSTUP_TOOLCHAIN` set, and puts their directory first
on cargo's `PATH`, so that the `rustc`, `rustdoc` and `cargo-<name>` cargo runs are rustup's too (the runner gives
`qnx-mac run` the `PATH` `qnx-mac cargo` was started with back, `QNX_MAC_USER_PATH`, so that a program
`cargo install` put in `~/.cargo/bin` can't stand in for `docker`, `ssh` or `perl`); `qnx-mac
debug` asks the same `rustc` for the toolchain's pretty-printers. Taking the first `cargo` on `PATH`,
as 0.1.0 did, ran Homebrew's when `/opt/homebrew/bin` came first: Homebrew's `rust` formula is a build
dependency of qnx-mac's (for the MCP server), so a Homebrew install has it. qnx-mac then named rustup's
toolchain but built `std` from Homebrew's `rust-src`, and ignored `+<toolchain>`. Without rustup, the
first `cargo` and `rustc` on `PATH` run, named on standard error with `rustc -vV`'s first line (which
says `(Homebrew)` for Homebrew's), a toolchain chosen by `+<toolchain>` or `QNX_MAC_RUST_TOOLCHAIN` is
refused, and a Rust without `rust-src` gets "install rustup, then `rustup component add rust-src`".

Homebrew's `rustup` formula is keg-only, but links its `rustup` into `/opt/homebrew/bin` all the same,
beside Homebrew `rust`'s `cargo` and `rustc`; its proxies are scripts in the keg's `bin`. So the
folder that counts is that of the file the link leads to, never the link's. And before running cargo,
`qnx-mac cargo` checks that the `rustc` on cargo's `PATH` gives the toolchain's sysroot (`rustc --print
sysroot` against `rustup run <toolchain> rustc --print sysroot`), and refuses with both when they
differ: a `rustc` beside rustup that isn't its proxy would build with another Rust than the one named.

Either way it checks, before running cargo, that the toolchain knows `aarch64-unknown-qnx` and has
`rust-src` (`$(rustc --print sysroot)/lib/rustlib/src/rust/library` exists), and otherwise fails with
the exact command for the user: `rustup component add rust-src --toolchain <toolchain>`. It never
installs anything itself.

## qnx-mac cargo

```text
qnx-mac cargo <cargo command> [cargo arguments...]
qnx-mac cargo --print-config
```

Runs cargo with:

| Setting | Value |
| --- | --- |
| `--target` | `aarch64-unknown-qnx`, unless the arguments give one (any other is refused) |
| `-Z build-std` | `std,panic_unwind,panic_abort` (both panic runtimes, so a profile with `panic = "abort"` works too **[tested]**) |
| `RUSTC_BOOTSTRAP` | `1` when the toolchain isn't a nightly (above) |
| `CARGO_TARGET_AARCH64_UNKNOWN_QNX_LINKER` | `<qnx-mac>/bin/qnx-clang` |
| `CARGO_TARGET_AARCH64_UNKNOWN_QNX_RUNNER` | `<qnx-mac>/bin/qnx-mac run --`, so `cargo run` and `cargo test` run on QNX (`run` takes `--`, then the program and its arguments) |
| `CC_aarch64_unknown_qnx`, `CXX_...`, `AR_...` | `qnx-clang`, `qnx-clang++`, `qnx-ar` |
| `CARGO_TARGET_DIR` | unchanged: cargo already keeps each target's output under `target/aarch64-unknown-qnx/` |

- `--print-config` prints the same as a `.cargo/config.toml` fragment (with `[unstable] build-std`
  and `[target.aarch64-unknown-qnx]`), for users who'd rather run plain `cargo`, as `qnx-mac env`
  does for Make and CMake.
- The exit status is cargo's, so for `cargo run` it is the program's status on QNX and keeps `run`'s
  meanings: 124 for a timeout, 125 when QEMU stopped, 126 when qnx-mac couldn't run it.
- `--json`: instead of cargo's text, a summary once cargo ends, built from
  `--message-format=json-render-diagnostics`:

  ```json
  {"ok": true, "exit_code": 0, "seconds": 13.8, "command": "build", "toolchain": "1.99.1",
   "bootstrap": true, "artifacts": [{"path": "/proj/target/aarch64-unknown-qnx/debug/hello",
     "kind": "bin", "name": "hello", "machine": "AArch64", "interpreter": "/usr/lib/ldqnx-64.so.2",
     "needed": ["libgcc_s.so.1", "libc.so.6"], "bytes": 14972152}],
   "diagnostics": "..."}
  ```

  For `test --json`, `tests` is added: per test binary, the path, `exit_code`, and the counts the
  test harness printed (`passed`, `failed`, `ignored`).

## Running, testing and debugging

- **Run**: `qnx-mac run target/aarch64-unknown-qnx/debug/hello`, or `qnx-mac cargo run`. Debug
  binaries are about 15 MB (the debug information of `std`); `qnx-mac run` of one into the persistent
  VM reported 0.6 s **[VM]**.
- **cargo test**: the runner runs each test binary with `qnx-mac run`. Plain `cargo test --target
  aarch64-unknown-qnx -Zbuild-std=std,panic_unwind` with `CARGO_TARGET_AARCH64_UNKNOWN_QNX_RUNNER="qnx-mac
  run --"` ran the framing crate's unit tests on QNX (28 passed) and then its doctest, compiled for
  QNX and run through the same runner (1 passed) **[VM]**. With the persistent VM up that
  is a deploy per binary; without it, a QEMU boot per binary (a minute or more each), so `qnx-mac
  cargo test` says to start the VM when it isn't running.
  - Tests that read files by `CARGO_MANIFEST_DIR` (an absolute Mac path compiled into the binary) fail
    on QNX: the path doesn't exist there. One of the spike's crates does this in two of its test
    binaries, and on QNX those tests fail with `NotFound` ("No such file or directory"): one fixture
    test of nine in one binary, four in the other **[VM]**. The rest of the first passed; the rest of
    the second, heavy numerical tests in a debug build under CPU emulation, were still running at
    `run`'s 300 s limit, so slow tests want `--release` and a longer `--timeout`. Such tests need the file passed with `--file` and the path
    taken from the environment or arguments; `qnx-mac cargo test` can't fix that alone.
  - Doctests: cross-compiled and run through the runner with no extra flag on this toolchain
    (nightly-2026-11-06) **[VM]**.
- **Environment**: `qnx-mac run` passes no environment variables from the Mac, so `RUST_BACKTRACE=1`
  can't be set from outside today. `qnx-mac run --env NAME=VALUE` (repeatable, also on `debug`) is a
  small addition that Rust programs want for backtraces and `RUST_LOG`; until then a program can call
  `Backtrace::force_capture()`. In the persistent VM, `qnx-mac vm shell -- env RUST_BACKTRACE=1
  <path on QNX>` sets it, for a program already copied there **[VM]**.
- **Backtraces** unwind but aren't symbolised on QNX 8.0. A one-line fix to std's copy of backtrace-rs
  makes them symbolised **[VM]**; see [Backtraces on QNX 8.0](#backtraces-on-qnx-80).
- **Debug**: `qnx-mac debug target/.../hello` works with the SDP's GDB 14.2, which has Rust support
  built in **[VM]**: GDB said "currently rust"; a breakpoint by `file:line` inside a thread's closure
  stopped "Thread 3 "worker-1" hit Breakpoint 2, hello::main::{closure#0}::{closure#0}"; `info
  threads` showed the four workers by name with their frames; `bt` gave symbolised Rust and std
  frames; locals printed (`print sum`, `print i`); `next` stepped; a second breakpoint after the joins
  was hit; the program ran to "exited normally".
- **Pretty-printers.** Without them, a `Vec` or an `Arc` prints as its raw fields. GDB warns "Missing
  auto-load script ... .debug_gdb_scripts", because rustc asks for the toolchain's printers, which
  aren't in the container. With the toolchain's `gdb_load_rust_pretty_printers.py` sourced, the same
  session printed `args` as `Vec(size=3) = {"/tmp/qnx-mac-.../hello", "a1", "b2"}` and `total` as
  `Arc(strong=1, weak=0) = {...}` **[VM]**; the SDP's GDB has Python 3.13.7, and the script registers 18
  Rust printers in it. For that, the scripts must be visible in the GDB container: `qnx-mac debug`
  mounts only the program's sources (a copy placed in a new folder outside them wasn't visible), so
  the design adds a read-only mount of `$(rustc --print sysroot)/lib/rustlib/etc` and sources the
  script when the program's DWARF says it is Rust (`DW_LANG_Rust`), or always (it does nothing for C).

## Backtraces on QNX 8.0

**The cause.** In std's copy of backtrace-rs, `library/backtrace/src/symbolize/gimli.rs` (line 232, in
`nightly-2026-11-06`'s `rust-src` and in backtrace-rs `main`) chooses how to find the program's
loaded objects. `target_os = "nto"` (QNX 7.x) is in the `dl_iterate_phdr` list, but
`"qnx"` (8.0) isn't, so 8.0 gets the fallback that returns no objects. With nothing to look symbols
up in, every frame is `<unknown>`.

**The fix, proven [VM].** `target_os = "qnx"` added to that list, in an APFS clone of the
`nightly-2026-11-06` toolchain in a scratch directory. The installed toolchain was left unchanged.
`-Zbuild-std` takes std's source from the sysroot of the `rustc` it runs, so the clone's `cargo` and
`rustc` build std from the patched source. Each program was built twice, with an unpatched clone
and with the patched one, and run on QNX 8.0.0 in the persistent VM. The two panic rows are a
minimal program (`main` calls `fail`, which panics), run with `vm shell -- env RUST_BACKTRACE=...`.
The other rows are a test program run with `qnx-mac run`, which sets `RUST_BACKTRACE` from its
argument because `run` passes no environment.

| Case | Before | After |
| --- | --- | --- |
| Panic, `RUST_BACKTRACE=1` | `stack backtrace:` and no frames | 5 frames: `rust_begin_unwind`, `panic_fmt`, `repro::fail` at `src/main.rs:3:5`, `repro::main` at `src/main.rs:7:5`, `call_once` |
| Panic, `RUST_BACKTRACE=full` | 34 frames, all `<unknown>` | 35 frames, all named, from `backtrace_rs::backtrace::libunwind::trace` to `main` and `_start` (`crt1.S:80`) |
| `Backtrace::force_capture()` on the main thread, and on a spawned thread | 20 frames (main thread) and 15 (spawned), all `<unknown>` | named, with file:line; the thread's stack ends at `Thread::new::thread_start`, then one `<unknown>` frame in libc |
| A spawned thread panics | no frames | named, with file:line |
| Release build (no debug info), panic | no frames | names, no file:line |
| A frame in a C shared library loaded with `dlopen` (installed with `--file`) | `<unknown>` | `cb_call` at `libcb.c:5:5` |
| A frame in `libc.so.6` (a `qsort` callback) | `<unknown>` | still `<unknown>` (below) |

In a debug build, symbolising
made a run take 1.3 to 1.8 s under emulation, against 0.3 to 0.4 s without it; the release build
took 0.3 s.

**What QNX 8.0 provides [VM].** A C probe calling `dl_iterate_phdr` listed the program,
`ldqnx-64.so.2`, `/proc/boot/libc.so.6` and `/proc/boot/libgcc_s.so.1`, each with a full path and
its load address. There is no `/proc/self/maps`, which backtrace-rs reads first, so the program's
own name comes from `std::env::current_exe()` (`/proc/self/exefile`). That works.

**Why libc frames stay `<unknown>` [VM].** The libraries in the QNX image (`/proc/boot`,
`/usr/lib/ldqnx-64.so.2`) keep only 4 or 5 section headers (types NULL, STRTAB, NOTE and
PROGBITS), against 28 in the SDP's own `libc.so.6`: the image build strips them. backtrace-rs finds
symbols through the `.symtab` or `.dynsym` section header, so it finds none in those files, with or
without the fix. A board image built the same way would presumably behave the same (unverified).
A library installed as an ordinary file keeps its sections, and was symbolised.

**Every `"nto"` without `"qnx"` in std** (a script that reads each `cfg(...)`, `cfg!`,
`cfg_attr` and `cfg_select!` arm, run over `nightly-2026-11-06`'s `rust-src` and rust-lang/rust
`main` at `ee8268e`, vendored crates aside):

| Where | What | Verdict |
| --- | --- | --- |
| `backtrace/src/symbolize/gimli.rs:232` | objects found with `dl_iterate_phdr` | **a real gap**: the fix above. Not reported upstream; backtrace-rs `main` (`148c9de`, 2026-10-28) has it too |
| `std/src/sys/backtrace.rs:124` | stop at `__my_thread_exit`, for `nto70` and `nto71` only | **intentional**: rust-lang/rust#144354 limited it to 7.x, because QNX 8.0's libraries don't have `__my_thread_exit` (a link error, #142726). On 8.0 a thread's backtrace ends by itself, with no loop and no OOM **[VM]**. Side note, not 8.0: it leaves out 7.1's `nto71_iosock` too (untested) |
| `std/src/sys/env_consts.rs:216` | `std::env::consts` for `"nto"` | **handled**: a separate `target_os = "qnx"` module (`OS = "qnx"`) |
| `std/src/sys/io/error/unix.rs:37` | errno's link name `__get_errno_ptr` | **handled**: its own `cfg_attr(target_os = "qnx", ...)` line |
| `std/src/env.rs:1156` | the documented `OS` values | **handled**: lists `"qnx"` too |
| `compiler-builtins/crates/symcheck/src/main.rs:210` | a CI host tool that maps `target_os` to an enum | a gap in that tool only: it would panic with "unrecognized OS" for `aarch64-unknown-qnx`. It doesn't affect programs. Read, not run; the same in rust-lang/compiler-builtins |

Every other condition in std that names `"nto"` names `"qnx"` too. Two lists in `gimli.rs` name
neither: the platforms that `mmap` the file (the others read it into memory, which works) and
those that look in `/usr/lib/debug` (Linux, FreeBSD, Hurd). Neither is a QNX 8.0 gap of this kind.
The vendored libc has its own `"nto"`-only conditions; rust-lang/libc#5241 (in 0.2.187) added
`"qnx"` where it applies. They belong to rust-lang/libc and weren't audited here.

**Until the fix reaches a nightly**, `qnx-mac debug` gives symbolised stacks. `qnx-mac cargo`
could build std from a patched clone of the toolchain, as this test did, but that would mean
carrying a patch to std. **Not recommended**; the owner decides (open question 3).

## What works and what doesn't

| Area | Status |
| --- | --- |
| `std` builds for `aarch64-unknown-qnx` with qnx-mac's linker | works **[tested]** |
| Threads, `Mutex`, named threads | work on QNX: four named threads, joined, results summed **[VM]** |
| Panics: unwinding, `catch_unwind`, an uncaught panic's exit status | work: `catch_unwind` caught a panic, an uncaught one printed its message and exited 101, in debug and in release built with 1.99.1 **[VM]** |
| `panic = "abort"` | works: the panic message, then SIGABRT, `run`'s exit status 134 **[VM]** |
| Backtraces | unwind, but every frame is `<unknown>`: std's backtrace-rs lacks `target_os = "qnx"` in one list **[VM]**. With that line added, names and file:line appear, also for spawned threads and `dlopen`ed libraries; frames in the image's stripped `libc.so.6` stay `<unknown>` **[VM]**. An upstream report is being prepared; GDB gives symbolised stacks meanwhile |
| Thread-locals | the target says `has-thread-local: false`, so `thread_local!` uses the slower pthread-key path; works, slower **[docs]** |
| `no_std` crates as dependencies | build and pass, on the Mac **[tested]** and on QNX **[VM]** |
| `cargo test` on QNX | runs through the `qnx-mac run --` runner, unit tests and doctests **[VM]**; tests that read files by `CARGO_MANIFEST_DIR` fail |
| `qnx-mac debug` | works, including threads and Rust names **[VM]**; pretty-printers need the toolchain's scripts mounted |
| C through `cc` | needs the driver change, or `CRATE_CC_NO_DEFAULTS=1` today **[tested]** |
| `x86_64-pc-qnx` | out of scope: qnx-mac builds aarch64le only |

## MCP tools

| Tool | Calls | Input | readOnly / destructive / idempotent |
| --- | --- | --- | --- |
| `qnx_cargo_build` | `qnx-mac cargo build --json` in `cwd`, as a [job](../mcp.md#jobs-waiting-within-45-seconds) | `cwd?` (a root or a directory in one), `release?`, `package?`, `bin?`, `example?`, `features?` (strings), `all_features?`, `no_default_features?`, `wait_seconds` | false / false / true |
| `qnx_cargo_test` | `qnx-mac cargo test --json`, as a job | as above, plus `test?` (a test target name), `filter?` (passed after `--`), `timeout_seconds` per binary | false / false / false |

Arguments are fields, not a free argument list, for the same reason `qnx_build` has an allowlist
([mcp.md, Build arguments](../mcp.md#build-arguments)): cargo options like `--config` or
`-Z unstable-options` can run arbitrary programs. Build scripts and proc macros run on the Mac, as they
do for any cargo build: the tool descriptions say so. The resulting binaries go to `qnx_run` and
`qnx_debug_start` as they are.

## Tests

- `tests/driver-args.sh`: the accepted and refused `--target` values, `-V` dropped.
- A new `tests/cargo.sh` (skipped when `rustup` or `rust-src` is missing, like `tests/cmake.sh`
  without cmake): `qnx-mac cargo build` of a small project in `tests/rust/` (std, threads, a panic, a
  build script with C through `cc`); `llvm-readelf` checks the machine, interpreter and needed
  libraries; `--print-config` output works with plain cargo; `--json` is valid JSON; an unknown
  `--target` is refused; a toolchain without `rust-src` gives the `rustup` command.
- With the SDP, in `tests/target-tests.sh`: the project runs on QNX, both panic strategies give the
  expected status, `cargo test` passes through the runner.
- In `tests/debug-tests.sh`: a breakpoint in a Rust function, a backtrace, a `Vec` printed.

## Size

**Medium.** The driver change (small), `qnx-mac cargo` with its checks and `--json` (medium),
`run --env` (small), pretty-printers in `debug` (small), tests (medium), MCP tools (small).

## Open questions

1. Nightly or `RUSTC_BOOTSTRAP=1` on the project's release (above)?
2. Should `qnx-mac doctor` check for a Rust toolchain with `rust-src`, as a `warn` rather than a
   `fail`?
3. Backtrace symbols on QNX 8.0: the one-line fix is proven in the VM, and the owner will report
   it to rust-lang/backtrace-rs. Until a nightly has it, `qnx-mac debug` gives symbolised stacks;
   building std from a patched toolchain in `qnx-mac cargo` was considered and is not recommended.
