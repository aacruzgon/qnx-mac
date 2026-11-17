---
name: qnx-mac
description: Build C, C++ and Rust programs for QNX 8.0 (aarch64le) natively on an Apple Silicon Mac and run them on QNX in QEMU with the qnx-mac CLI, reading JSON results. Use when asked to write, port, compile, link, test or debug a QNX program on a Mac; when a project uses qnx-clang, qnx-clang++, qnx-ar, `qnx-mac run` or `qnx-mac cargo` (Rust's aarch64-unknown-qnx); or when checking that code works on QNX (message passing, pulses, resource managers, threads, POSIX on QNX Neutrino); or when a QNX program must read a serial board plugged into the Mac, or a recording of one (`qnx-mac vm serial`); or when starting a new QNX project from a template (`qnx-mac new`: resource manager, message passing, pulse timer, serial sensor, C, C++); or when tracing why threads block, at which priority, with QNX kernel event traces (`qnx-mac trace`); or when a QNX program's HTTP or WebSocket server must be reached from the Mac (`qnx-mac vm forward`); or when a driver, resource manager or program reports through QNX's system log, slog2 (`qnx-mac log`, `run --log`). Not for installing the QNX SDP, which the person does themselves.
license: Apache-2.0
compatibility: macOS on Apple Silicon with qnx-mac set up (QNX SDP 8.0 installed under the person's license), Homebrew LLVM and lld, QEMU and a Docker-compatible container runtime.
---

# qnx-mac

qnx-mac compiles and links QNX 8.0 aarch64le programs on the Mac with Homebrew Clang and lld, and
runs them on QNX 8.0 in QEMU. Use it in a loop: build, run, read the JSON, fix, run again.

## 1. Find the CLI

Run `command -v qnx-mac`. If it isn't on `PATH`, this skill is usually a link into a qnx-mac
checkout: the CLI is `<checkout>/bin/qnx-mac`, where `<checkout>` is two folders above the real
path of this skill's folder (`cd <skill folder> && pwd -P`). Otherwise ask the person where
qnx-mac is. The examples below write `qnx-mac`; use the full path if it isn't on `PATH`.

## 2. Check the setup

```sh
qnx-mac doctor --json
```

It prints `{"ok":true|false,"checks":[{"name","status","detail","fix"?}...]}`. `status` is `ok`,
`warn`, `fail`, or `skip` (not checked because an earlier check failed), and `fix`, when present,
says how to repair it. `ok` is false when any check is `fail`.

- `sdp`, `license` or `target-files` not ok: stop and ask the person to run `qnx-mac setup` in their
  own terminal. It asks for their myQNX email and password. **Never run `qnx-mac setup` yourself,
  and never ask for, type or handle myQNX credentials or license keys.**
- `clang`, `lld` or `qemu` not ok: the fix is `brew install llvm lld` or `brew install qemu`. Ask
  before installing. Without QEMU (`warn`) you can build but not run.
- `container-runtime` not ok: ask the person to start OrbStack or Docker Desktop. But if you run
  in a sandbox (as Codex does by default), first retry `doctor` outside it: a sandbox that blocks
  the Docker socket makes `doctor` report "docker is installed but not running" while Docker is
  fine.

`build` works inside a sandbox that can write to the project folder. `doctor`, `run` and
`container` need the Docker socket, and `run` also needs to write `~/.qnx-mac/vm`, so in a sandbox
ask to run those outside it.

A broken setup is the person's to fix. Don't work around it by copying SDP files or editing
`~/.qnx-mac`.

## 3. Build

For one compiler command, use `qnx-mac build --json` with gcc-style arguments:

```sh
qnx-mac build --json -std=c++17 -O2 -Wall main.cpp util.cpp -o app
```

```json
{"ok":true,"exit_code":0,"seconds":0.18,"output":"app","diagnostics":"",
 "machine":"AArch64","interpreter":"/usr/lib/ldqnx-64.so.2","needed":["libc.so.6","libgcc_s.so.1"],"bytes":7184}
```

On a failure, `ok` is false, `exit_code` is the compiler's and `diagnostics` has the compiler's
messages, with file and line numbers as usual. `machine`, `interpreter`, `needed` and `bytes` appear
only when an executable or a shared library was written.

For Make or several commands, put the drivers on `PATH` first. For CMake, use the toolchain file,
which finds the drivers by itself; `qnx-mac env` prints its path as `QNX_MAC_CMAKE_TOOLCHAIN`:

```sh
eval "$(qnx-mac env)"   # PATH, CC=qnx-clang CXX=qnx-clang++ AR=qnx-ar RANLIB=qnx-ranlib STRIP=qnx-strip NM=qnx-nm
make
cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE="$QNX_MAC_CMAKE_TOOLCHAIN" && cmake --build build
```

With the toolchain file, `find_library`, `find_path`, `find_package` and `pkg-config` search the
target files and never the Mac, `-lsocket` is linked only where used, and
`$<LINK_LIBRARY:WHOLE_ARCHIVE,lib>` works. `try_run` and `check_c_source_runs` stop configuration
unless you add `-DCMAKE_CROSSCOMPILING_EMULATOR="$(command -v qnx-mac);run"`, which runs them, and
`ctest`, on QNX (start `qnx-mac vm start` first to make that fast).

`qnx-clang` and `qnx-clang++` behave like `gcc` and `g++` (`-c`, `-o`, `-I`, `-D`, `-L`, `-l`,
`-Wl,`, `-MD`, `@file` and so on). Things to know:

- Use `qnx-ar`, `qnx-ranlib`, `qnx-strip` and the other `qnx-` tools, never macOS's `ar`,
  `ranlib` or `strip`: those only handle Mach-O, and a library made with them links as if empty.
- Refused on purpose: `-static`, `-no-pie`, `-flto`, `-fsanitize=address` (and `thread`, `memory`,
  `leak`, `hwaddress`, `vptr`, `function`: QNX has no runtime for them that Clang's code can use),
  `-arch`, and `--target`, `-target` or qcc's `-V` naming any other target. Build
  position-independent executables or shared libraries, dynamically linked against QNX's libc. Don't
  try to get around these refusals. `-fsanitize=undefined` (UBSan) works: see "Memory errors and
  undefined behaviour" below. A target the drivers build anyway (`aarch64-unknown-qnx`,
  `aarch64-unknown-unknown`, `aarch64-unknown-nto-qnx800`, `aarch64-unknown-nto-qnx8.0.0`, or
  `-Vgcc_ntoaarch64le...`) is accepted and ignored, as Rust's `cc` crate passes them.
- `-shared` builds a shared library (`qnx-clang -shared foo.c -Wl,-soname,libfoo.so.1 -o libfoo.so.1`).
  Objects you link into one need `-fPIC` or `-shared` when you compile them. Install it with the
  program using `qnx-mac run --file libfoo.so.1 prog`. A program can replace a C library's function,
  as with qcc; in a C++ library, calls within one source file may be inlined and not see it.
- `-lpthread`, `-lrt` and `-ldl` are accepted and dropped, because QNX's libc has those functions.
- `<atomic.h>` works, in C and C++: `atomic_add()`, `atomic_add_value()` and the rest are QNX's libc
  functions. qnx-mac provides its own `<aarch64/atomic.h>`, because the SDP's doesn't compile with Clang.
  Sockets need `-lsocket`.
- `<csetjmp>` and `<setjmp.h>` work in C++: qnx-mac's `<setjmp.h>` adds a declaration ahead of the SDP's.
- `esb()`, `psb_csync()`, `tsb_csync()` and `sb()` from `<aarch64/inline.h>` don't compile at the
  default `-march`; README's "Known limitation" gives replacements. Don't add `-march` extensions.
- Strict standards (`-std=c11`, `-std=c++17`) hide POSIX and QNX declarations such as
  `CLOCK_MONOTONIC` and `getpid`, with qcc too. Use `-std=gnu11` or `-std=gnu++17`, or define
  `_POSIX_C_SOURCE=200809L` before the first include.
- Programs see `__QNX__` (800) and `__QNXNTO__`, as with qcc. QNX APIs are in the SDP's headers:
  `<sys/neutrino.h>` (channels, `ConnectAttach`, `MsgSend`, `MsgReceive`, `MsgReply`,
  `MsgSendPulse`, `MsgReceivePulse`, `ClockCycles`), `<sys/dispatch.h>` and `<sys/iofunc.h>`
  (resource managers), `<sys/syspage.h>`. To check a declaration, constant or struct, read the
  header itself rather than guessing: they're in `~/.qnx-mac/qnx800/target/qnx/usr/include`, or
  in `$QNX_MAC_SYSROOT/target/qnx/usr/include` when `QNX_MAC_SYSROOT` is set.
- `QNX_MAC_VERBOSE=1` prints the clang and ld.lld commands the drivers run.
- Editor or LSP diagnostics such as `'sys/neutrino.h' file not found`, `call to undeclared
  function 'ChannelCreate'` or `incomplete type 'struct _pulse'` mean clangd is reading the code
  with the Mac's target. They aren't build errors; the build's `diagnostics` are what count. To
  fix them, run `qnx-mac editor` in the project once: it writes a `.clangd` with the drivers' QNX
  flags. If a `.clangd` exists already, it refuses; pass `--force` only if the person agrees to
  replace theirs. For CMake, configure with `-DCMAKE_EXPORT_COMPILE_COMMANDS=ON` into `build/`.
  If C++17 code still shows errors such as `no template named 'optional' in namespace 'std'`, the
  editor runs Apple's clangd (`/usr/bin/clangd`, C++14 by default): point it at Homebrew's,
  `/opt/homebrew/opt/llvm/bin/clangd`, as `qnx-mac editor`'s note says. For VS Code,
  `qnx-mac editor --vscode` also writes `.vscode/settings.json` (Homebrew's clangd, and the
  Microsoft C/C++ extension's IntelliSense off) unless the person has one of their own.
- `qnx-mac container qcc ...` runs QNX's own qcc in the x86-64 container (slow, emulated). Use it
  only to compare with qcc, not for normal builds.

### Starting a project

To start a new QNX program, generate it rather than writing the boilerplate: `qnx-mac new` writes a
project that builds, opens in an editor and tests on QNX at once.

```sh
qnx-mac new --list                       # resmgr, msg, timer, sensor, c, cpp
qnx-mac new --json resmgr temp-logger    # into ./temp-logger; a third argument names another directory
cd temp-logger && cmake --build --preset qnx && qnx-mac vm start && ctest --preset qnx
```

| Template | What it makes |
| --- | --- |
| `resmgr` | A resource manager serving `/dev/<name>`: read, write, `devctl()` commands in a header |
| `msg` | A `name_attach()` server and `name_open()` client: typed messages, a pulse, disconnects |
| `timer` | A timer delivering pulses at an explicit priority, a `MsgReceivePulse()` loop, a clean stop |
| `sensor` | Reads lines from a serial port (`/dev/ser3`, where `vm serial attach` puts a board) and serves the latest at `/dev/<name>` |
| `c`, `cpp` | A plain C11 or C++17 program with a small library and its test |

`--json` prints `{"ok":true,"template","template_version","name","directory","files":[...],"kept":[],
"configured":true|false,"configure_error":null|"...","editor":{"clangd","vscode","zed"},"editor_error",
"next":[...]}`, or `{"ok":false,"error":"..."}` with exit status 1 for a bad name (1 to 32
characters: a lowercase letter, then lowercase letters, digits, `-` and `_`), an unknown template or
a directory that exists and isn't empty, and 126 if the files couldn't be written. Run the commands
in `next` in `directory`. `new --list --json` gives `{"ok":true,"templates":[{"name","version",
"description","programs","tests"}]}`.

- The project has a `qnx` CMake preset (`cmake --preset qnx`, `cmake --build --preset qnx`, `ctest
  --preset qnx`); `new` configures it once when CMake is installed. Each test runs on QNX through
  `qnx-mac run`, and prints `ok`/`not ok` lines; start the VM first so each takes a second.
- Programs land in `build/`; run one with `qnx-mac run build/<name>`, debug with
  `qnx-mac debug build/<name>`. A server that must keep running (`resmgr`, `msg`, `sensor`) runs with
  `qnx-mac run --timeout 3600 build/<name>` while `qnx-mac vm shell` or another run uses it.
- `.clangd` and `.vscode/` are already written (`--no-editor` skips them, `--no-configure` skips
  CMake). Never pass `--force` unless the person asks: it writes into a directory with files, keeping
  every file already there.
- Generated code is under 0BSD: the person may use it under any license.

### Rust

For a cargo project, use `qnx-mac cargo` with cargo's own command and arguments; qnx-mac's options
come first:

```sh
qnx-mac cargo --json build --release
qnx-mac cargo --json --env RUST_BACKTRACE=1 run -- arg1 arg2   # runs on QNX
qnx-mac cargo --json --timeout 600 test                        # each test binary and doctest on QNX
```

It builds Rust's `aarch64-unknown-qnx` target with `std` built from source, so the toolchain needs
`rust-src` (`rustup component add rust-src`); on a release toolchain it sets `RUSTC_BOOTSTRAP=1` and
says so on stderr, which is expected. The result has `ok`, `exit_code` (cargo's: the program's for
`run`, 101 for failed tests), `artifacts` (each program with `path`, `kind`, `machine`, `needed`),
`diagnostics` (cargo's messages: read it on a failure), and for `run` and `test` `runs` (each
program's `qnx-mac run` result) and `tests` (per test binary `passed`, `failed`, `ignored`, then
doctests). Exit status 126 with an `error` means qnx-mac refused before cargo ran: no toolchain, no
`rust-src` (the error gives the `rustup` command for the person to run), or another `--target`.
Don't install toolchains or components yourself unless the person asks. Start the persistent VM
first for `test`: without it each test binary boots QNX. The program is an ordinary QNX program for
`qnx-mac run` and `qnx-mac debug`. On QNX 8.0, Rust's backtraces show no symbols yet: use
`qnx-mac debug` and `bt` for a stack. Tests that open files by `CARGO_MANIFEST_DIR` fail on QNX
(a Mac path): pass the file with `--file` and open it next to `std::env::current_exe()`.

## 4. Run on QNX

```sh
qnx-mac run --json [--file <file>]... [--env <NAME>=<value>]... [--timeout <seconds>] [--max-output <bytes>] [--no-core]
  [--memcheck[=report|leaks|abort]] [--memcheck-stacks] [--memcheck-status <n>] [--log] <program> [args...]
qnx-mac vm start|stop|status [--json]   # optional: a VM that stays running makes runs fast
qnx-mac vm shell [-- <command> [args...]]
```

`<program>` is the executable on the Mac, as a relative or absolute path. qnx-mac exits with the
same status as `exit_code`, so `$?` works in scripts too.

```json
{"ok":true,"exit_code":0,"signal":null,"signal_source":null,"vm":"one-shot","boot_seconds":2.1,"run_seconds":0.0,"output":"three=3","stdout":"three=3","stderr":"","core":null}
```

| Field | Meaning |
| --- | --- |
| `ok` | true only when the program exited 0 |
| `exit_code` | The program's exit status, or 124, 125, 126 or an interrupt's status below |
| `signal` | For a status of 128 plus a signal number, the signal it probably was (`"SIGSEGV"` for 139), else null |
| `signal_source` | `"core"` when a core file confirms `signal`, `"status"` when it is only inferred from the status, `"memcheck"` for a crash that librcheck caught under `--memcheck` (it ends the program with SIGABRT; `signal` is the program's own), null without a signal |
| `core` | The crash's core file, kept on the Mac with the binary that crashed: `id` (for `qnx-mac core show <id>`), `path`, `bytes`, `pid`, `build_id`; or `skipped`, why it wasn't kept, with `id` null. Null when there was no core. See "Crashes" below |
| `vm` | Where it ran: `"persistent"` (deployed into a running VM from `qnx-mac vm start`) or `"one-shot"` (booted for this run) |
| `boot_seconds`, `run_seconds` | Time to boot QNX (0 in a persistent VM) and time the program ran; null if it didn't get that far |
| `output` | The program's stdout and stderr, interleaved, as it wrote them (a one-shot run removes only the `\r` QNX's console adds before each `\n`). They come back on two channels, so the order of writes to both within a few milliseconds is best effort |
| `stdout`, `stderr` | The two streams separately; invalid UTF-8 becomes U+FFFD |
| `deploy_seconds` | Persistent VM only: time to copy the program in |
| `error` | Only on 124, 125, 126 or an interrupt: what went wrong |
| `console_tail` | Only when QNX didn't finish booting: its last console lines, to see how far it got |
| `memcheck` | With `--memcheck`: QNX's librcheck's `errors` (a crash's `signal` first) and `leaks` (each with a `stack` of `function`, `file`, `line`), `error_count`, `leak_count`, `leaked_bytes`, `complete` and `incomplete_reason`, `signal`, `internal_error_count` (librcheck's own, left out), `truncated`, `warning`, `error`; null without it. See "Memory errors" below |
| `log` | With `--log`: what the program and its children wrote to QNX's system log during the run, `entries` (`time`, `pid`, `process`, `buffer_set`, `severity`, `code`, `message`), `matched`, `omitted`, `size_omitted` (entries past what a run brings back: 1 MB of them in a one-shot run, 16 MB in the persistent VM), `error` (why the log is missing, such as a capture that ran out of its 30 seconds, `QNX_MAC_LOG_CAPTURE_SECONDS`, which comes after the program's status and never counts against `--timeout` or `run_seconds`); null without it. See "The system log" below |
| `ubsan` | UBSan's runtime reports, for a program (or `--file` library) that needs `libubsan.so.1`, built with `-fsanitize=undefined`: `file`, `line`, `column`, `message`; null when there were none |
| `output_omitted_bytes`, `stdout_omitted_bytes`, `stderr_omitted_bytes` | Only with `--max-output <bytes>` (at least 256): the bytes left out of each field. A longer field keeps its first quarter and last three quarters, with a line `[… <n> bytes left out by qnx-mac run --max-output …]` where the rest was, in at most that many bytes. Use it for a program that may print a lot |

| Exit status | Meaning | What to do |
| --- | --- | --- |
| The program's | It ran and exited with that status | Read `output` |
| 124 | The timeout passed, counted from the start of the image build | Look for a hang or deadlock in the program; raise `--timeout` only if it's slow on purpose |
| 125 | QEMU stopped before the program finished, or `qnx-mac vm stop` stopped the persistent VM during the run | Read `error` and `console_tail`; the program may have shut down or rebooted QNX |
| 126 | qnx-mac couldn't run it: bad option, VM busy, Docker not running, image build failed | Read `error`; for "another qnx-mac run ... is using the virtual machine", wait and retry, don't kill it |
| 141 | qnx-mac's standard output was closed before it was done (its reader exited) | Don't pipe `run` into a command that exits early; read the whole output |
| 130, 143, 129 | qnx-mac got SIGINT, SIGTERM or SIGHUP (your tool's timeout, say); the program was stopped, on QNX too | Run it again, with a longer timeout in your tool if that is what stopped it |

How a run works, and what it means for testing:

- Without a persistent VM, every run builds a fresh image and boots QNX, about 8 seconds, under CPU
  emulation. Put many checks in one test program that prints a line per check and exits non-zero if
  any failed, rather than running many small programs.
- With a persistent VM up (`qnx-mac vm start`, which takes seconds), `qnx-mac run` deploys into it
  over SSH in about 0.7 seconds, and the JSON says `"vm":"persistent"`. Prefer this for a long
  build-test-fix loop: start the VM once, stop it with `qnx-mac vm stop` when you finish. `vm stop`
  ends runs and debug sessions in progress (a run it ends exits 125), so don't stop a VM that
  another task may be using.
- One virtual machine at a time: one-shot `qnx-mac run`s run one after another, never in parallel;
  runs into a persistent VM can overlap. `qnx-mac vm start` during a one-shot run, or a one-shot
  run during `vm start`, fails with a clear message: wait and retry, don't kill anything.
- The program runs as root from `/data/var/tmp`, with no standard input (reads get end of file).
  Arguments after the program are passed to it.
- Sockets work (link with `-lsocket`): a program can use `127.0.0.1` for local TCP and UDP. The
  network is isolated, so it can't reach the Mac or the internet (`10.0.2.2`, QEMU's address for the
  Mac, refuses every connection), and it gets no request from outside unless you forward a port to
  it in the persistent VM (below).
- The program and each `--file` are installed in `/system/qnx-mac/` (one-shot) or a directory of
  their own in `/tmp` that is also the working directory (persistent VM). File names may only use
  letters, digits and `. _ + -`. To find a data file in both modes, open `<dirname of argv[0]>/<name>`.
  That directory is on `LD_LIBRARY_PATH` in both modes, so shared libraries installed with `--file`
  are found, by `dlopen` too.
- In a persistent VM, stdout is a pipe, not a terminal, so `stdio` buffers it in blocks: output not
  yet flushed when the program crashes is lost. Call `fflush`, or `setvbuf(stdout, NULL, _IOLBF, 0)`
  at the start, when you need output from before a crash. `argv[0]` is under `/tmp/qnx-mac-<unique>/`
  there; the environment is the same as in a one-shot run. A timeout kills the program but keeps
  the VM running. Files written outside the run's directory stay on the VM's disk across restarts.
- The program gets QNX's environment, never the Mac's. `--env NAME=value` (repeatable) sets a
  variable for it, such as `--env RUST_BACKTRACE=1`; the value is passed exactly, newlines too. A
  name must use only letters, digits and `_` and not start with a digit, or the run exits 126.
  `--env LD_LIBRARY_PATH=<dirs>` goes after the program's own directory. `qnx-mac debug` takes
  `--env` too, except with `--attach` or `--core`.
- Output is collected until the program exits. Output from a background process it started is
  lost after that, so wait for children before returning. Children still running in the program's
  process group are then killed, in a one-shot run as in a persistent VM; a daemon that called
  `setsid` escapes, and in a persistent VM runs until `qnx-mac vm stop`.
- QEMU emulates the CPU, so time measured inside QNX doesn't reflect real hardware. Don't treat
  timings as benchmarks.
- If the tool you run commands with has a timeout, make it longer than `--timeout` (default 300
  seconds) plus a minute.

### Crashes: core files

A program killed by `SIGSEGV`, `SIGABRT`, `SIGBUS`, `SIGFPE`, `SIGILL` and the like leaves a core
file, which `run` keeps on the Mac with a copy of the binary that crashed, in a one-shot run too
(a few seconds more, over QNX's console). `core.id` in the result names it. Then:

```sh
qnx-mac core show --json <id>      # the signal, the thread that crashed, every thread's frames; no VM
qnx-mac core debug <id>            # GDB at the crash, on standard input: bt, frame 1, info locals, quit
qnx-mac core list --json           # the kept cores, newest first
```

Start with `core show`: in `threads`, the thread whose `id` is `faulting_thread` crashed, and its
frames give `function`, `file` and `line`, innermost first; the first frame in your own code is
usually where to look. An id can be shortened to a unique start, or be `latest`. `core debug` takes
GDB commands as `qnx-mac debug` does, with a time limit; nothing can be resumed in a core. The 20
newest cores are kept; `qnx-mac core rm <id>` removes one. Don't open a core with a rebuilt program:
`qnx-mac debug --core <file> <program>` refuses a program whose build ID isn't the one that crashed
(exit 126) unless `--force`, since the backtrace would be wrong. A core holds the program's memory:
don't copy it into the project. Only the program's own core is kept: a crashed child process's core
stays in `/data/var/dumper` on QNX, and `qnx-mac core pull --json` keeps it (persistent VM only).
`core show` warns when the backtrace can't help (no `-g`, a stripped binary) or the core has no heap
(a process over 128 MB).

### Memory errors and undefined behaviour

When a program corrupts memory, crashes in `free` or `malloc`, or may leak, run it with QNX's heap
checker. Build it with `-g -O0 -fno-builtin` first: `-g` for source lines in the stacks, and
`-fno-builtin` because the compiler writes a `memcpy` or `memset` of a constant size inline (even at
`-O0`), where librcheck can't see it. qnx-mac never adds the flag itself; a `report` run with no errors
says so in `memcheck.warning`.

```sh
qnx-mac run --json --memcheck <program> [args...]            # report every error and leak, let it run on
qnx-mac run --json --memcheck=leaks <program> [args...]      # leaks only, at about the program's own speed
qnx-mac run --json --memcheck=abort <program>                # stop at the first error; then qnx-mac core show <core.id>
qnx-mac run --json --memcheck --memcheck-stacks <program>    # also where each leak was allocated
```

Read `memcheck.errors` (the `function` given the bad pointer, the `block` and the `stack`: the first
frame in your own code is where to look) and `memcheck.leaks`. It finds overruns through calls to
`memset`, `memcpy`, `strcpy` and their kin, double and bad frees, a use after free through those
functions, `new[]` freed with `delete` for a type with a destructor, and leaks. It does **not** find
plain loads and stores (a use after free by one, or a store past a block, seen at best later in the
`free` of the block it damaged), stack and global overruns, leaked blocks of about 500 KB or more, or
a forked child's leaks, so a clean result doesn't rule those out. If the program crashes under
`--memcheck`, librcheck records the signal (code 15, listed first, with the line where it came) and
ends the program with SIGABRT: `exit_code` and `signal` are still the crash's (139, SIGSEGV), with
`signal_source` `"memcheck"`; leaks aren't looked for then (`complete` false, `incomplete_reason`).
Errors librcheck reports in its own unwinder or UBSan's runtime are left out (`internal_error_count`).
The exit status stays the program's; `--memcheck-status <n>` (1 to 123) makes a run with findings
exit `n` instead of 0, for CI. `memcheck.error` says why there is nothing to report (a report cut or
missing). `report` checks each call against every live block, so a program holding many blocks gets
far slower (a 20,000-node list: 16 s instead of 0.01 s): give it a longer `--timeout`, or use
`--memcheck=leaks` for its leaks. A one-shot run's timeout reports nothing (the persistent VM's
reports what came before it). `qnx-mac cargo --json --memcheck test` does the same for every Rust
test binary (`memcheck` sums them up).

For undefined behaviour (signed overflow, shifts, out-of-bounds indexes, null and misaligned
accesses; `unsigned-integer-overflow` and `float-divide-by-zero` on request, `object-size` from `-O1`),
build with `qnx-clang -g -O0 -fsanitize=undefined`: each bug prints `file:line:column:
runtime error: ...` on stderr, the program goes on, and `run --json`'s `ubsan` lists them; `run`
installs the runtime it needs on QNX itself. With `-fsanitize-trap=all` too, the first bug stops the
program with `SIGTRAP` (exit 133) and `qnx-mac core show --json` gives the check as `ubsan_check` on
the thread that crashed. AddressSanitizer isn't available for QNX with Clang; don't try to build it.

### The system log: what drivers, services and slog2f() said

A resource manager that won't register, a driver that rejects a device, `syslog()` and `slog2f()`
report in QNX's system log, not on stderr. `qnx-mac run --json --log` returns a run's own entries;
`qnx-mac log --json [--program <name>] [--buffer-set <name>] [--pid <n>] [--severity error] [-n <n>]
[--wait <s>]` reads the persistent VM's (exit 1: couldn't read it; 130 if interrupted; no match is an empty `entries`).

### Traces: why a thread waited, and at which priority

When a program is slow, hangs, misses its period or runs things in the wrong order, trace it in the
persistent VM (`qnx-mac vm start` first; one-shot runs don't trace):

```sh
qnx-mac trace --json --timeout 60 ./app args        # the program, with QNX recording kernel events
qnx-mac trace --json --seconds 2                    # the whole system, no program
```

The result is `run`'s, plus `trace`. Read `trace.process.threads`: for each thread (`name`, as
`pthread_setname_np` set it), `seconds` per state (`RUNNING`; `READY` means it could run but higher
priorities held the CPUs; `MUTEX`, `CONDVAR`, `SEND`, `REPLY`, `RECEIVE`, `NANOSLEEP`, `JOIN` say what it
waited on), `priorities` (inherited ones included: a thread that ran at a priority above its own got
it through a mutex or a message; a new thread also starts at its creator's priority until it sets
its own, so that one isn't inheritance), and `longest_blocked`. A thread id QNX reused for a later thread (created after an earlier one ended)
appears once per thread. `user_events` holds the program's own
`trace_logf()`/`trace_logi()` markers (`<sys/trace.h>`) with their times: add some around the code in
question. A hung program still gets its trace at the timeout (exit 124), ending where it was stuck.
QEMU emulates the CPU, so compare orders, states and priorities, never durations with real hardware.
`trace.path` is the file for the person: tell them to open it in https://ui.perfetto.dev (Open trace
file); `trace.warning`, when set, says the file is large enough (over about 500 MB) that Perfetto may
struggle: then trace again with `--seconds` or a lower `--max-mb`. Other options: `--max-mb <n>` (default 64; `truncated` says the recording was cut, `truncated_by`
why: `max_mb`, `seconds`, `memory`, `tracelogger` with `tracelogger_error`, or `ring`), `--ring`
(only the last part; `--max-mb` at most 384), `--fast`, `--no-kernel-calls`, `--no-interrupts`, `-o <file>`. Exit 126 with
`tracelogger is already running` means another trace is being recorded: wait and retry.

### Port forwards: reaching a QNX server from the Mac

A QNX program in the persistent VM that serves TCP (HTTP, WebSocket) is reached from the Mac through
a port on the Mac's `127.0.0.1`:

```sh
qnx-mac vm forward add <guest port> [--host-port N] --json   # default: the same number; below 1024, a free port
curl -s http://127.0.0.1:<host port>/                         # the result's "url"
qnx-mac vm forward list --json                                 # state: active, waiting (VM stopped) or failed; re-opens any that isn't open
qnx-mac vm forward rm <host port>... | --all --json
```

- The forward connects to `127.0.0.1` on QNX: a server bound to `0.0.0.0` (`INADDR_ANY`) or
  `127.0.0.1` is reached, one bound to `10.0.2.15` only is not. `add` warns about that, or that
  nothing listens yet, in `warnings` (`guest_listener` says where it listens); fix the program, the
  forward can stay.
- Start the server with `qnx-mac run` in the background (it runs until it exits or the run's
  `--timeout`), then add the forward; or add it first, it waits for a listener. Forwards are saved
  and applied at every `vm start` until removed; `vm stop` closes them. A `failed` forward whose
  SSH connection ended, or whose port came free, is applied again by `vm forward list` (so it isn't
  read-only); `vm status` only reports.
- A port on the Mac already in use fails with `"ok": false` and `holder`; pick another
  `--host-port` (or 0 for any free one), don't stop the holder.
- TCP only, and only on the Mac's `127.0.0.1`: no option opens it to the network. Many connections
  at once, as a browser opens them, are fine.

### Serial devices: a board on the Mac as /dev/serN in QNX

The persistent VM has seven serial ports: `/dev/ser2` (a UART, which drops bytes above about 100 KB/s)
and `/dev/ser3` to `/dev/ser8` (lossless virtio ports, also named `/dev/vcon3` to `/dev/vcon8`).
A Mac serial device (`/dev/cu.*`, a board on USB) is bridged to one of them, and a program opens that
`/dev/serN` as on hardware:

```sh
qnx-mac vm serial list --json                         # ports, what is on each, and the Mac's /dev/cu.* devices
qnx-mac vm serial attach /dev/cu.X --baud 460800 [--port N] [--record FILE] [--reset] --json
qnx-mac vm serial detach <port|/dev/cu.X|--all> --json   # byte counts; closes the recording
qnx-mac vm serial reset <port> --json                 # reboot an ESP32-style board (DTR/RTS drive reset)
qnx-mac serial record /dev/cu.X --output F.pcapng --duration 30 --json   # no VM needed
qnx-mac serial info F.pcapng --json                   # interfaces, bytes each way, span, events
qnx-mac vm serial replay F.pcapng [--port N] [--speed X | --max | --step] [--capture C.pcapng] --json
qnx-mac vm serial step <port> [--packets N | --seconds S] --json
```

- Use the `/dev/cu.*` name, never `/dev/tty.*`. Only one bridge per device and per port; an attach
  to a taken one fails with `"ok": false` naming the holder. Another program holding the device gives
  "Resource busy": ask the user to close it (`lsof <device>` names it); don't kill it.
- The baud rate is set on the Mac (`--baud`); the program's own `tcsetattr` rate is ignored, but it
  must still set raw mode (`cfmakeraw`) on its port. DTR and RTS are never touched unless you ask
  (`--reset`, `vm serial reset`), so attaching doesn't reboot the board.
- Attach the board, then `qnx-mac run` the program with the port as an argument: bytes that arrive
  before it opens the port are kept for it (a few kilobytes). Unplugging is survived: the port goes
  quiet, `device_state` is `waiting`, and data flows again when it is back.
- To test without the board: record once (`--record` or `serial record`), then `vm serial replay` it
  into a port before each run. `--step` sends nothing until `vm serial step`, so you can check the
  program's reaction after each packet; a step that fails with "stalled" means the program isn't
  reading the port, so fix that rather than stepping again. A replay never drops bytes and ends after its last packet
  (with `--capture`, at `detach`). Recordings are the user's data: write them where the user says,
  never into the repository, and never overwrite one (qnx-mac refuses).
- A recording or capture that can't be written any more (a full disk) stops while the bridge or
  replay goes on: `list` and `detach` give the reason in `record_error`. Tell the user; the file
  keeps what was written before.
- `vm stop` detaches everything. One-shot runs have no serial ports.

## 5. Debug on QNX

To debug a program on QNX, the persistent VM must be running (`qnx-mac vm start`):

```sh
qnx-mac debug <program> [args...]           # stops at main; a GDB prompt on standard input
qnx-mac debug --attach <pid> <program>      # a running process, left running afterwards
qnx-mac debug --core <file> <program>       # a core file on the Mac, or on QNX (/data/var/dumper/...)
qnx-mac core debug <id>                     # a core that run kept, with the binary that crashed; no VM
qnx-mac debug --interpreter mi2 <program>   # MI on stdin and stdout, for a program that drives GDB
```

Build with `-g -O0`. GDB reads commands from standard input, so a script can feed it: pipe in `break
main.cpp:10`, `continue`, `bt`, `info locals`, then `quit`, and read the replies. Always give it a
time limit (your tool's timeout, or `perl -e 'alarm 120; exec @ARGV' qnx-mac debug ...`): while the
program runs GDB reads nothing, not even the end of its input, so a program that never reaches a
breakpoint keeps the session open. The session leaves nothing behind when the limit kills it. `--file <file>`
installs a library next to the program, as `qnx-mac run` does, and finds its symbols. Arguments
reach the program as with `qnx-mac run`, except an empty one or one that starts with `<`, `>` or
`2>`, and any control character such as a newline: those are refused with 126. With no VM
running it exits 126 naming `qnx-mac vm start`: start one, don't work around it. The exit status is
GDB's; 126 means the session couldn't start. In a program with several threads, if `continue` or
`next` prints `PC register is not available` and returns to the prompt, GDB lost a thread that had
just ended (a GDB and `pdebug` fault), and a line starting `qnx-mac:` follows that names a thread
that is alive: send `thread <that number>`, then `continue` (or the step again). If the line says no
thread is left, end the session. With `--interpreter mi2`, qnx-mac does that itself, and names threads
`Thread T` (the QNX thread id) in `target-id`. If a thread stops with `SIGTRAP` at a breakpoint you
had deleted (or where a `finish` or `next` would have ended) and a `qnx-mac:` line says GDB had
already removed that breakpoint, two threads trapped at once and QNX reported the second late:
send `continue`. With `--interpreter mi2` qnx-mac resumes the program itself. Everything the session started on QNX and in the
container goes away when it ends, and the VM stays up; don't run `qnx-mac vm stop` during a session.

## 6. Through MCP instead

If your client has qnx-mac's MCP server (tools named `qnx_doctor`, `qnx_build`, `qnx_run`,
`qnx_cargo_build`, `qnx_cargo_test`, `qnx_debug_start` and so on), you can use those instead of the
CLI (`qnx_run` and `qnx_debug_start` take an `env` object, as `--env` does): they take the same programs and
return the same JSON fields. A call that would take longer than 45 seconds returns a job or session
id with `"state": "running"`; call `qnx_job_wait` or `qnx_debug_wait` with it until it is done. Paths
must be inside the server's root directories (`qnx_status` lists them). The person adds the server
with `qnx-mac mcp install --client <client>`; see the README's "The MCP server" section. Don't
install it yourself unless they ask. The `qnx_serial_` tools (list, attach, detach, reset, record,
info, replay, step) are there only if the person started the server with `--allow-serial`, since
they reach their hardware; `qnx_serial_record` is a job like a run. After `qnx_run` reports a `core`,
`qnx_core_show` with its `id` gives every thread's frames in one call, and `qnx_debug_start` with
`mode` core and `core_id` opens it for variables; `qnx_core_list` and `qnx_core_delete` manage them.
`qnx_run` and `qnx_cargo_test` take `memcheck` (`report`, `leaks` or `abort`), `memcheck_stacks` and
`memcheck_status`, as `--memcheck` does, and return `memcheck` (at most 16 errors and leaks, 8 frames
each, with `server_omitted` saying what was left out; the counts are of all) and `ubsan`;
`qnx_core_show`'s threads have `ubsan_check`.
`qnx_trace` is `qnx-mac trace` (a job like a run, persistent VM only), and `qnx_trace_query` reads the
trace file it wrote: the slices of one thread (`pid`, `tid`), a time window or some `kinds` (`state`,
`cpu`, `ipc`, `user`, `interrupt`, `kernel`), at most 500.
`qnx_log` is `qnx-mac log` (read-only, `wait_seconds` instead of a follow); `qnx_run`'s `log` is `--log`.
`qnx_vm_forward_add`, `qnx_vm_forward_list` and `qnx_vm_forward_remove` are `qnx-mac vm forward`,
always on the Mac's `127.0.0.1`; they are listed by default.
`qnx_project_templates` and `qnx_project_new` are `qnx-mac new --list` and `qnx-mac new` (into a
directory that doesn't exist or is empty, never with `--force`); build and test the project with the
CMake commands in `next`.

## Example loop

```sh
qnx-mac build --json -std=c++17 -Wall -O2 test_server.cpp -o test_server
qnx-mac run --json --timeout 120 test_server --iterations 100
```

If the build fails, fix the code from `diagnostics`. If the run fails, read `output`, `signal` and
`error`, fix, and build and run again. Report the final `output` and exit status to the person.
