---
name: qnx-mac
description: Build C, C++ and Rust programs for QNX 8.0 (aarch64le) natively on an Apple Silicon Mac and run them on QNX in QEMU with qnx-mac (CLI, JSON, MCP). Use to write, port, build, test or debug a QNX program on a Mac; when a project uses qnx-clang, qnx-clang++, qnx-ar, qnx-mac's CMake toolchain, `qnx-mac run` or `qnx-mac cargo` (Rust, aarch64-unknown-qnx); to check that code works on QNX (message passing, pulses, resource managers, threads, POSIX); for a QNX program that crashed, corrupts memory or leaks (core files, heap checker, UBSan); for which lines tests reach (code coverage); for a serial board on the Mac or its recording (`qnx-mac vm serial`); for a new project (`qnx-mac new` templates); for why threads block or run late (kernel event traces, `qnx-mac trace`); to reach a QNX HTTP server from the Mac (`qnx-mac vm forward`); for what a driver or program wrote to slog2, the system log (`qnx-mac log`, `run --log`); for clangd's false errors (`qnx-mac editor`). Not for installing the SDP (the person does that).
license: Apache-2.0
compatibility: macOS on Apple Silicon with qnx-mac set up (QNX SDP 8.0 installed under the person's license), Homebrew LLVM and lld, QEMU and a Docker-compatible container runtime.
---

# qnx-mac

qnx-mac compiles and links QNX 8.0 aarch64le programs on the Mac with Homebrew Clang and lld, and
runs them on QNX 8.0 in QEMU. Use it in a loop: build, run, read the JSON, fix, run again.

## 1. Find the CLI

Run `command -v qnx-mac`. Installed with Homebrew (`brew install qnx-mac`, from the
`aacruzgon/qnx-mac` tap), it is on `PATH`. If it isn't, this skill is usually a link into a qnx-mac
checkout: the CLI is `<checkout>/bin/qnx-mac`, where `<checkout>` is two folders above the real
path of this skill's folder (`cd <skill folder> && pwd -P`); in Homebrew's installation the skill is
in `share/qnx-mac/skills`, four folders below the prefix whose `bin/qnx-mac` it is. Otherwise ask
the person where qnx-mac is. The examples below write `qnx-mac`; use the full path if it isn't on
`PATH`. `qnx-mac --version` says which qnx-mac it is (`qnx-mac 0.1.0 (Homebrew)`, or a checkout's
commit); give it when you report a problem with qnx-mac.
`qnx-mac <command> --help` (or `-h`, also with `--json`; `qnx-mac vm forward add --help` for a
subcommand) prints that command's options as text and exits 0 without running anything; one after
the program of `run`, `trace` or `debug`, or after `--`, is the program's, and an option's value is
its value, `-h` included (`qnx-mac log --program -h` filters by the name `-h`).

How you reach qnx-mac depends on how this skill reached you:

- **From a skills folder** (`qnx-mac skill install`, or `.claude/skills` and `.agents/skills` in a
  qnx-mac checkout): you have a shell on the Mac; use the CLI as above.
- **From qnx-mac's MCP server** (Claude Code lists it as `<server>:qnx-mac`, such as
  `qnx-mac:qnx-mac`, and its files are the server's `skill://qnx-mac/...` resources; read a
  reference through the same server): the server runs on the Mac, and its tools (`qnx_status`,
  `qnx_build`, `qnx_run` and so on) do what the CLI does, as [references/mcp.md](references/mcp.md)
  says. With a shell on the Mac too, the CLI also works.
- **Uploaded as a zip** (Claude Desktop, claude.ai): you run in Claude's own environment, with no
  shell on the Mac. In Claude Desktop with qnx-mac's MCP server, use its tools. claude.ai in a
  browser can't reach the Mac, so there you can explain and write code but not build or run it.

The person installs the skill for Claude Code (when it doesn't get it from the MCP server) and Codex
with `qnx-mac skill install`, and for Claude Desktop with `qnx-mac skill install --zip <file>`.

## 2. Check the setup

```sh
qnx-mac doctor --json
```

It prints `{"ok":true|false,"version":"0.1.0","checks":[{"name","status","detail","fix"?}...]}`
(`version` is what `qnx-mac --version` says; give it when you report a problem). `status` is `ok`,
`warn`, `fail`, or `skip` (not checked because an earlier check failed), and `fix`, when present,
says how to repair it. `ok` is false when any check is `fail`.

- `tools-image`, `sdp`, `license` or `target-files` not ok: stop and ask the person to run `qnx-mac
  setup` in their own terminal (`qnx-mac setup --sync-only` for `target-files` alone). It asks for
  their myQNX email and password. **Never run `qnx-mac setup` yourself, and never ask for, type or
  handle myQNX credentials or license keys.**
- `tools-image` `warn` (after an update of qnx-mac): the image wasn't built from this version's
  Dockerfile, or can't be dated. Things usually still work; the fix, `qnx-mac setup --sync-only`,
  rebuilds it in a few minutes with no login, but it is the person's to run, as setup always is.
- `persistent-vm` `warn`: the running VM was started by an earlier qnx-mac or its image is out of
  date. `qnx-mac vm stop && qnx-mac vm start` fixes it; ask first if anything else may be using the
  VM. `editor-files` `warn`: the current directory's `.clangd` lacks the drivers' flags; `qnx-mac
  editor --force` rewrites it (ask first if the person may have edited it).
- `clang`, `lld` or `qemu` not ok: the fix is `brew install llvm lld` or `brew install qemu`. Ask
  before installing. Without QEMU (`warn`) you can build but not run.
- `container-runtime` not ok: ask the person to start OrbStack or Docker Desktop. But if you run
  in a sandbox (as Codex does by default), first retry `doctor` outside it: a sandbox that blocks
  the Docker socket makes `doctor` report "docker is installed but not running" while Docker is
  fine.
- `coverage-runtime` is always `ok`: its detail says whether the code coverage runtime is built yet
  ([references/coverage.md](references/coverage.md)); nothing else needs it.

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

What the toolchain file does (`find_package`, `try_run`, `ctest` on QNX) is in
[references/cmake-and-templates.md](references/cmake-and-templates.md).

`qnx-clang` and `qnx-clang++` behave like `gcc` and `g++` (`-c`, `-o`, `-I`, `-D`, `-L`, `-l`,
`-Wl,`, `-MD`, `@file` and so on). Things to know:

- Use `qnx-ar`, `qnx-ranlib`, `qnx-strip` and the other `qnx-` tools, never macOS's `ar`,
  `ranlib` or `strip`: those only handle Mach-O, and a library made with them links as if empty.
- Refused on purpose: `-static`, `-no-pie`, `-flto`, `-fsanitize=address` (and `thread`, `memory`,
  `leak`, `hwaddress`, `vptr`, `function`: QNX has no runtime for them that Clang's code can use),
  `-arch`, and `--target`, `-target` or qcc's `-V` naming any other target. Build
  position-independent executables or shared libraries, dynamically linked against QNX's libc. Don't
  try to get around these refusals. `-fsanitize=undefined` (UBSan) works: see
  [references/memcheck.md](references/memcheck.md). A target the drivers build anyway (`aarch64-unknown-qnx`,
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
- `QNX_MAC_COMPILER_LAUNCHER=ccache` runs each compile (never the link) through a compiler cache,
  for Make, CMake and Cargo alike; use it instead of CMake's `CMAKE_<LANG>_COMPILER_LAUNCHER` (or
  `CC="ccache qnx-clang"`), which wraps the driver script: ccache would miss a `brew upgrade llvm`, and
  with `hash_dir` off would give one checkout another's `-g` objects, whose sources GDB then looks
  for in the other checkout.
  Compiles with `-gsplit-dwarf` and `-dumpdir` (every one-step build has one) or
  `-fsave-optimization-record` skip it, since a cache wouldn't give back their `.dwo` or `.opt.yaml`.
  Through it, a compile with debug information also gets `-fdebug-compilation-dir=$PWD`, so that
  ccache with `hash_dir` off never gives one checkout another's `-g` objects (which would name the
  other's sources).
  README's "Compiler caches" has the settings that let checkouts share the cache.
- Editor or LSP diagnostics such as `'sys/neutrino.h' file not found`, `call to undeclared
  function 'ChannelCreate'` or `incomplete type 'struct _pulse'` mean clangd is reading the code
  with the Mac's target. They aren't build errors; the build's `diagnostics` are what count. To fix
  them, see [references/editor.md](references/editor.md) (`qnx-mac editor`).
- `qnx-mac container qcc ...` runs QNX's own qcc in the x86-64 container (slow, emulated). Use it
  only to compare with qcc, not for normal builds.

For a Rust (cargo) project, use `qnx-mac cargo`:
[references/rust.md](references/rust.md). To start a new QNX program, generate it with `qnx-mac new`
rather than writing the boilerplate: [references/cmake-and-templates.md](references/cmake-and-templates.md).

## 4. Run on QNX

```sh
qnx-mac run --json [--file <file>]... [--env <NAME>=<value>]... [--timeout <seconds>] [--max-output <bytes>] [--no-core]
  [--memcheck[=report|leaks|abort]] [--memcheck-stacks] [--memcheck-status <n>] [--log]
  [--coverage[=<dir>]] [--coverage-continuous] <program> [args...]
qnx-mac vm start|stop|status [--json]   # optional: a VM that stays running makes runs fast
qnx-mac vm shell [-- <command> [args...]]
```

`<program>` is the executable on the Mac, as a relative or absolute path. qnx-mac exits with the
same status as `exit_code`, so `$?` works in scripts too.

```json
{"ok":true,"exit_code":0,"signal":null,"signal_source":null,"boot_seconds":2.1,"run_seconds":0.0,"output":"three=3","stdout":"three=3","stderr":"","vm":"one-shot","core":null,"memcheck":null,"ubsan":null,"log":null,"coverage":null}
```

| Field | Meaning |
| --- | --- |
| `ok` | true only when the program exited 0 |
| `exit_code` | The program's exit status, or 124, 125, 126 or an interrupt's status below |
| `signal` | For a status of 128 plus a signal number, the signal it probably was (`"SIGSEGV"` for 139), else null |
| `signal_source` | `"core"` when a core file confirms `signal`, `"status"` when it is only inferred from the status, `"memcheck"` for a crash that librcheck caught under `--memcheck` (it ends the program with SIGABRT; `signal` is the program's own), `"stop"` for a program that a stop signal (SIGSTOP, SIGTSTP, SIGTTIN, SIGTTOU) stopped, which qnx-mac ends as soon as it stops, even if something would continue it later, null without a signal |
| `core` | The crash's core file, kept on the Mac with the binary that crashed: `id` (for `qnx-mac core show <id>`), `path`, `bytes`, `pid`, `build_id`; or `skipped`, why it wasn't kept, with `id` null. Null when there was no core. See [references/debug-and-cores.md](references/debug-and-cores.md) |
| `vm` | Where it ran: `"persistent"` (deployed into a running VM from `qnx-mac vm start`) or `"one-shot"` (booted for this run) |
| `boot_seconds`, `run_seconds` | Time to boot QNX (0 in a persistent VM) and time the program ran; null if it didn't get that far |
| `output` | The program's stdout and stderr, interleaved, as it wrote them (a one-shot run removes only the `\r` QNX's console adds before each `\n`). They come back on two channels, so the order of writes to both within a few milliseconds is best effort |
| `stdout`, `stderr` | The two streams separately; invalid UTF-8 becomes U+FFFD |
| `deploy_seconds` | Persistent VM only: time to copy the program in |
| `error` | Only on 124, 125, 126 or an interrupt: what went wrong |
| `console_tail` | Only when QNX didn't finish booting: its last console lines, to see how far it got |
| `memcheck` | With `--memcheck`: QNX's heap checker's findings; null without it. See [references/memcheck.md](references/memcheck.md) |
| `log` | With `--log`: what the program and its children wrote to QNX's system log during the run; null without it. See [references/log.md](references/log.md) |
| `coverage` | With `--coverage`, for a program built with `-fprofile-instr-generate -fcoverage-mapping`: the profiles it brought back into the coverage directory, `complete`, `error`, and `summary` (lines, functions, regions, branches); null without it. See [references/coverage.md](references/coverage.md) |
| `ubsan` | UBSan's runtime reports, for a program (or `--file` library) that needs `libubsan.so.1`, built with `-fsanitize=undefined`: `file`, `line`, `column`, `message`; null when there were none |
| `output_omitted_bytes`, `stdout_omitted_bytes`, `stderr_omitted_bytes` | Only with `--max-output <bytes>` (at least 256): the bytes left out of each field. A longer field keeps its first quarter and last three quarters, with a line `[… <n> bytes left out by qnx-mac run --max-output …]` where the rest was, in at most that many bytes. Use it for a program that may print a lot |

| Exit status | Meaning | What to do |
| --- | --- | --- |
| The program's | It ran and exited with that status | Read `output` |
| 151, 152, 154, 155 with `signal_source` `"stop"` | A stop signal (SIGSTOP, SIGTSTP, SIGTTIN, SIGTTOU) stopped the program, by itself or from another process, and qnx-mac ended it: status 128 + QNX's number, as if killed by that signal | Find what stops it (`raise(SIGSTOP)`, a job-control call); a stopped program writes no coverage profile without `--coverage-continuous` |
| 124 | The timeout passed, counted from the start of the image build (in a persistent VM, of the deploy); the program was killed | Look for a hang or deadlock in the program; raise `--timeout` only if it's slow on purpose |
| 125 | QEMU stopped before the program finished, or `qnx-mac vm stop` stopped the persistent VM during the run | Read `error` and `console_tail`; the program may have shut down or rebooted QNX |
| 126 | qnx-mac couldn't run it: bad option, VM busy, Docker not running, image build failed or the image booted another run's script | Read `error`; for "another qnx-mac run ... is using the virtual machine", wait and retry, don't kill it; for "QNX booted an image that holds another run's script" or "the container still sees these files of the image as they were", run it again; after "lost the connection to the VM" the program may have run (the error says whether it had started): check its effects before running it again; if the error ends with "it may still start in the VM", run `qnx-mac vm stop` first, since it can start after that check |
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
  it in the persistent VM ([references/forward.md](references/forward.md)).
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


## 5. More: the references

Read a reference when the task needs it; each is short and stands on its own.

| Reference | Read it when |
| --- | --- |
| [rust.md](references/rust.md) | The project is Rust (cargo): `qnx-mac cargo` build, run and test on QNX, its JSON, Rust tests under the heap checker |
| [debug-and-cores.md](references/debug-and-cores.md) | Stepping through a program with GDB (`qnx-mac debug`), attaching to one, or a run that crashed (`core` in the result, `qnx-mac core show`) |
| [memcheck.md](references/memcheck.md) | Memory corruption, a crash in `malloc` or `free`, leaks, or undefined behaviour: `run --memcheck`, UBSan |
| [coverage.md](references/coverage.md) | Which lines and functions the tests reach, or which are never run: `run --coverage`, `qnx-mac coverage report`, `cargo --coverage`, the CMake preset; when to use `--coverage-continuous` |
| [log.md](references/log.md) | A driver, resource manager or service failed or misbehaved without saying why on stderr: QNX's system log, `run --log`, `qnx-mac log` |
| [trace.md](references/trace.md) | A program is slow, hangs, misses its period, or threads block or run at the wrong priority: `qnx-mac trace` |
| [forward.md](references/forward.md) | A QNX program serves TCP (HTTP, WebSocket) that must be reached from the Mac: `qnx-mac vm forward` |
| [serial.md](references/serial.md) | A program reads a serial device or board plugged into the Mac, or a recording of one: `qnx-mac vm serial` |
| [cmake-and-templates.md](references/cmake-and-templates.md) | A CMake project (the toolchain file, `try_run`, `ctest` on QNX), or starting a new project with `qnx-mac new` |
| [editor.md](references/editor.md) | The editor shows errors the build doesn't, or the person wants clangd or VS Code set up: `qnx-mac editor` |
| [mcp.md](references/mcp.md) | Your client has qnx-mac's MCP tools (`qnx_run`, `qnx_build`, ...) to use instead of the CLI |

## Example loop

```sh
qnx-mac build --json -std=c++17 -Wall -O2 test_server.cpp -o test_server
qnx-mac run --json --timeout 120 test_server --iterations 100
```

If the build fails, fix the code from `diagnostics`. If the run fails, read `output`, `signal` and
`error`, fix, and build and run again. Report the final `output` and exit status to the person.
