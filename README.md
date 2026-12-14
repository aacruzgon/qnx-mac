# qnx-mac

Build QNX 8.0 programs natively on Apple Silicon Macs.

QNX doesn't support macOS as an SDP 8.0 host: the Software Center and the compilers ship for x86-64
Linux and Windows only, so on a Mac the usual route is an x86 Linux VM or container, with every
compile running under x86 emulation. qnx-mac compiles and links with stock LLVM (Clang and lld)
running natively on the Mac's ARM cores, against the QNX headers and libraries from your own
licensed SDP. Only the SDP's own host tools stay in a slim x86-64 container: the Software Center,
mkifs and mkqnximage, and GDB, `traceprinter` and `coreinfo` for debugging, traces and core files.

| Step | Where it runs |
| --- | --- |
| Install the SDP and activate your license | x86-64 Linux container (Software Center's command-line mode) |
| Compile and link C, C++ and Rust for QNX aarch64le | **Natively on macOS**, with Homebrew Clang and lld (and your Rust toolchain) |
| Build bootable images (mkifs, mkqnximage) | x86-64 Linux container |
| Run QNX and your program | QEMU on macOS (`virt` board, aarch64) |
| Debug it (the SDP's GDB) and decode traces and core files | x86-64 Linux container, talking to QNX in QEMU over SSH |

## Requirements

- A Mac with Apple Silicon.
- A myQNX account with a QNX SDP 8.0 license. The free non-commercial license works. qnx-mac contains
  no QNX software; `qnx-mac setup` installs the SDP under your own license.
- [Homebrew](https://brew.sh). Installing qnx-mac with it brings Homebrew's LLVM and lld, and QEMU,
  to run programs in a QNX virtual machine. From a checkout, install those yourself: `brew install
  llvm lld qemu`.
- A Docker-compatible container runtime that runs `linux/amd64` images, such as
  [OrbStack](https://orbstack.dev) (`brew install --cask orbstack`) or Docker Desktop.
- For [projects from `qnx-mac new`](#starting-a-project) and the [CMake toolchain file](#cmake):
  CMake 3.24 or later (`brew install cmake`).
- For [Rust programs](#rust): [rustup](https://rustup.rs) with the `rust-src` component
  (`rustup component add rust-src`).
- For [code coverage](#code-coverage): `git` (from the Command Line Tools), and the network the first
  time, to fetch compiler-rt's sources from GitHub.
- For the [MCP server](#the-mcp-server) from a checkout only: Rust 1.92 or later (`brew install
  rust`, or [rustup](https://rustup.rs)), to build it. Homebrew's qnx-mac comes with it built.

Tested with QNX SDP 8.0.0, Homebrew LLVM 23.1.5, QEMU 11.1.3, OrbStack and macOS 27.2.

## Quick start

```sh
# 1. Install qnx-mac from its Homebrew tap. Homebrew loads a tap's formulae only once you trust it.
brew tap aacruzgon/qnx-mac
brew trust --tap aacruzgon/qnx-mac
brew install qnx-mac

# 2. Download the QNX Software Center for Linux Hosts (qnx-setup-*-linux.run) from myQNX:
#    Download Center > QNX Software Center. Leave it in ~/Downloads.

# 3. Install the SDP and copy its target files to ~/.qnx-mac. Asks for your myQNX login.
qnx-mac setup

# 4. Check everything is in place.
qnx-mac doctor

# 5. Build a QNX program natively.
cp "$(brew --prefix)/share/qnx-mac/examples/hello/hello.cpp" .
qnx-mac build -std=c++17 -O2 hello.cpp -o hello

# 6. Run it on QNX 8.0 in QEMU.
qnx-mac run ./hello
```

```text
qnx-mac: building the QNX image
qnx-mac: booting QNX 8.0 in QEMU
qnx-mac: QNX booted in 2s, running the program
Hello from QNX 8.0.0 on QEMU_virt (qnx-mac)
CPU clock: 62500000 cycles per second
qnx-mac: exit status 0 after 0.0s
```

The first run takes about 15 seconds, since the image build is slower the first time; later ones
take about 8 ([Running programs](#running-programs)). From there: [start a
project](#starting-a-project), keep a [persistent VM](#the-persistent-vm) running so that each run
takes under a second, [debug](#debugging) with GDB, or set up your [editor](#editors). `qnx-mac
--version` says which qnx-mac you have; give it when you report a problem. To update or remove
qnx-mac, see [Updating and removing](#updating-and-removing).

To learn QNX itself, follow the [codelabs](docs/codelabs/README.md): hands-on tutorials on message
passing, resource managers, debugging, Rust on QNX and working with an AI coding agent.

**From a checkout**, to work on qnx-mac itself or to follow `main`: clone the repository and run
`bin/qnx-mac` from it. It needs nothing installed beyond the requirements above, and `git pull`
updates it.

```sh
git clone https://github.com/aacruzgon/qnx-mac.git
cd qnx-mac
bin/qnx-mac setup && bin/qnx-mac doctor
bin/qnx-mac build -std=c++17 -O2 examples/hello/hello.cpp -o examples/hello/hello   # .gitignore keeps the binary out
bin/qnx-mac run examples/hello/hello
```

The rest of this README writes `qnx-mac`, `qnx-clang` and `qnx-clang++`, which Homebrew puts on
`PATH`. From a checkout, `bin/qnx-mac env` prints the exports that put them there, with `CC` and
`CXX` set for Makefiles:

```sh
eval "$(bin/qnx-mac env)"      # add it to your shell's profile, with the checkout's full path, to keep it
```

`setup` reads your myQNX email and password at prompts (the password is hidden) and passes them to
the container on standard input, so they never appear on a command line or in an environment
variable. The Software Center gets them from an options file in the container's memory. The output
masks your password, your email and license keys. A copy of the output is saved in
`~/.qnx-mac/logs/setup.log`, which only you can read.

## Updating and removing

**Updating.** With Homebrew, `brew upgrade qnx-mac`; in a checkout, `git pull`. There is no
`qnx-mac update`. Then run `qnx-mac doctor`: it says what else the new version needs, each with the
command that does it:

| doctor says | What changed | Run |
| --- | --- | --- |
| `tools-image` `warn` | The tools image was built from another version's Dockerfile (or by a qnx-mac before 0.1.0, which didn't label it, and doctor can't date it) | `qnx-mac setup --sync-only`: rebuilds the image in a few minutes; no login, and the SDP stays |
| `persistent-vm` `warn` | The running VM was started by an earlier qnx-mac, with other QEMU options, or its image is out of date | `qnx-mac vm stop && qnx-mac vm start` |
| `editor-files` `warn` | The current directory's `.clangd` doesn't have the flags the drivers now compile with | `qnx-mac editor --force` (with `--vscode` or `--zed` if you used them), in each project |

The VM image itself is rebuilt by the next boot whenever what it is made of changed. A checkout's
MCP server is rebuilt with `qnx-mac mcp build` (`mcp serve` says when it is older than its sources);
Homebrew's comes built with the formula. Paths that qnx-mac writes into your files (`.clangd`,
`.vscode/launch.json`, `.zed/debug.json`, new projects' `cmake/qnx-mac.local.cmake`, MCP clients'
entries, the skill's links, `qnx-mac env`, `qnx-mac cargo --print-config`) name Homebrew's
`$(brew --prefix)/opt/qnx-mac`, which leads to the version installed now, so they keep working after
`brew upgrade` and `brew cleanup`; so does a running MCP server, which keeps working across them.

**Removing.** `brew uninstall` (or deleting a checkout) removes only the program. What qnx-mac
leaves on the Mac, with this Mac's sizes:

| Item | Where | Size |
| --- | --- | --- |
| Target files from your SDP | `~/.qnx-mac/qnx800` | 1.0 GB |
| VM images, one-shot and persistent, and their logs | `~/.qnx-mac/vm` | 540 MB |
| Cores of crashes (your programs' memory) | `~/.qnx-mac/cores` | up to 1 GB (`QNX_MAC_CORE_MAX_MB`) |
| Setup's log, the coverage runtime and its sources, the system log's reader | `~/.qnx-mac/logs`, `coverage`, `tools` | about 30 MB |
| The SDP and your license activation | Docker volume `qnx-mac-sdp` | 4.8 GB |
| The tools image | `qnx-mac-tools:8.0` | 210 MB |
| MCP client entries, user scope (a project's `.mcp.json` or `.codex/config.toml` you remove by hand) | `~/.claude.json`, `~/.codex/config.toml`, `~/.copilot/mcp-config.json`, Claude Desktop's `claude_desktop_config.json` | |
| The skill's links | `~/.claude/skills/qnx-mac`, `~/.agents/skills/qnx-mac` | |
| Editor files | each project's `.clangd`, `.vscode/`, `.zed/debug.json` | |

`qnx-mac uninstall` lists what of this is on your Mac, asks, and removes it, before `brew
uninstall`:

```sh
qnx-mac uninstall --dry-run     # only list
qnx-mac uninstall               # list, ask, remove; asks again before the SDP's volume
qnx-mac uninstall --keep-sdp    # keep the SDP and your license activation, for a later reinstall
brew uninstall qnx-mac && brew untap aacruzgon/qnx-mac
```

It stops the persistent VM first, removes an MCP client's `qnx-mac` entry only when `qnx-mac mcp
install` wrote it (through `claude mcp remove`, `codex mcp remove`, or an edit of the JSON file that
keeps everything else; Zed's settings, which have comments, it only names), removes the skill's
links only where they lead to this qnx-mac, and keeps the cores with `--keep-cores`. It removes a
folder in `~/.qnx-mac` only when it holds nothing but what qnx-mac writes there: one that also holds a
file of yours stays whole, and the list names what is in the way (`manual`, exit 1). `~/.qnx-mac`
itself goes once it is empty, but a `QNX_MAC_HOME` with another name (a folder of yours) never does;
serial recordings in it are yours and stay. An edited JSON file's state just before the removal is
kept as `<file>.qnx-mac-uninstall-backup`, and one with a key twice is left for you to edit; that
copy and `<file>.qnx-mac-backup`, the file from before `mcp install` first changed it, are yours:
listed, never removed. The tools image and the SDP's volume are shared by every qnx-mac home, so
they are offered only when the home is one qnx-mac recognises: `~/.qnx-mac`, or a `QNX_MAC_HOME`
that holds at least one of qnx-mac's folders with nothing of yours in it. With any other
`QNX_MAC_HOME` (an empty folder, or one emptied by an earlier uninstall) they are listed as kept,
with why; run `qnx-mac uninstall` with `QNX_MAC_HOME` unset to remove them. A tools image or volume
that `QNX_MAC_IMAGE` or `QNX_MAC_VOLUME` names goes only if setup made it (or it has the default
name). Without docker on `PATH`, or with the container runtime stopped, it can't check
the image and the volume, says so, and exits 1. Editor files it lists for the current directory
only: it doesn't know your other projects. Reinstalling the SDP after removing its volume needs your
myQNX login and a new license activation; if your license limits activations, deactivate it before
removing the volume (whether removing it without that uses up an activation isn't known), or keep
it with `--keep-sdp`. `--yes` removes without asking (scripts need it, and `--json`), and the exit
status is 0, or 1 when something couldn't be removed or checked, which it names. It never runs `brew`, and
never deletes a checkout: it prints those last steps.

## Commands

| Command | What it does |
| --- | --- |
| `qnx-mac doctor [--json]` | Prints qnx-mac's version, then checks the host, LLVM, the container runtime, the tools image, the installed SDP, your license, the target files and QEMU, and whether the code coverage runtime is built (optional), and says how to fix anything missing. After an update it also says what else to do: a tools image built from another version's Dockerfile (`qnx-mac setup --sync-only`), a persistent VM started by an earlier qnx-mac or with an out-of-date image (`qnx-mac vm stop && qnx-mac vm start`), and a `.clangd` in the current directory without the drivers' flags (`qnx-mac editor --force`). See [Updating and removing](#updating-and-removing). |
| `qnx-mac setup` | Builds the tools image, installs SDP 8.0 into the `qnx-mac-sdp` volume, and copies the target files to `~/.qnx-mac/qnx800`. Run again to recopy. `--installer <file>` picks the installer, `--package <id>[,<id>...]` adds SDP packages, `--sync-only` only recopies. |
| `qnx-mac build [--json] <args>` | Compiles and links with `qnx-clang`, or `qnx-clang++` when there is a C++ source file or `-x c++`, then reports the binary's architecture, size and libraries. `--json` gives a machine-readable result, with the compiler's output, for scripts and coding agents. To link C++ object files with no C++ source on the command line, run `qnx-clang++` directly. |
| `qnx-mac run [options] <program> [args...]` | Builds a QEMU image with the program in `/system/qnx-mac`, boots QNX 8.0 (or, if a persistent VM is running, deploys into it over SSH), runs the program with your arguments, shows its output, and exits with its exit status. `--file <file>` installs another file next to it, on the library search path, so that a shared library installed this way is found, `--env <NAME>=<value>` sets an environment variable for the program (see [The program's environment](#the-programs-environment)), `--timeout <seconds>` (default 300) gives up after that long, `--console` also shows QNX's boot messages, `--no-core` keeps no core file of a crash (see [Crashes and core files](#crashes-and-core-files)), `--memcheck[=report\|leaks\|abort]` runs it with QNX's heap checker and reports overruns, bad frees and leaks with their source lines, with `--memcheck-stacks` and `--memcheck-status <n>` (see [Finding memory errors](#finding-memory-errors)), `--log` adds what the program and its children wrote to QNX's system log (see [The system log](#the-system-log)), `--coverage[=<dir>]` brings back the code coverage profiles of a program built with `-fprofile-instr-generate -fcoverage-mapping`, with `--coverage-continuous` for one that crashes or never returns (see [Code coverage](#code-coverage)), and `--json` prints one result object for scripts and coding agents. With `--json`, `--max-output <bytes>` (at least 256) keeps at most that many bytes of each of `output`, `stdout` and `stderr`: the first quarter and the last three quarters, with a line where the rest was left out, and `output_omitted_bytes`, `stdout_omitted_bytes` and `stderr_omitted_bytes` say how much. |
| `qnx-mac vm start\|stop\|status\|shell` | Runs a persistent QNX VM, so that `qnx-mac run` deploys into it in under a second instead of booting. See [The persistent VM](#the-persistent-vm). |
| `qnx-mac vm forward add\|list\|rm` | Opens a port on the Mac's `127.0.0.1` that leads to a TCP port on QNX in the persistent VM, so that a browser or `curl` on the Mac reaches a QNX program's HTTP or WebSocket server; kept across `vm stop` and `vm start` until removed. See [Reaching a QNX program from the Mac](#reaching-a-qnx-program-from-the-mac). |
| `qnx-mac vm serial list\|attach\|detach\|reset\|replay\|step` | Bridges a serial device plugged into the Mac (`/dev/cu.*`) to a serial port in the persistent VM (`/dev/ser2` to `/dev/ser8`), records its traffic, reboots an ESP32-style board, and plays recordings back into a port, in real time, faster or a step at a time. See [Serial devices](#serial-devices). |
| `qnx-mac serial record\|info` | Records what serial devices send, without the VM, as pcapng, and says what a recording holds. See [Recording and replay](#recording-and-replay). |
| `qnx-mac debug [options] <program> [args...]` | Debugs a program running on QNX in the persistent VM with the SDP's GDB, stopped at `main`; `--file` and `--env` as for `run`; also `--attach <pid>`, `--core <file>` (refusing a program whose build ID isn't the one that crashed, unless `--force`) and `--interpreter mi2\|dap` for editors. Exits with GDB's status, 128 + the signal's number if GDB crashed ([When GDB crashes](#when-gdb-crashes)), or 126 if the session couldn't start, which includes arguments GDB can't pass as given. See [Debugging](#debugging). |
| `qnx-mac core list\|show\|debug\|pull\|rm\|export` | The core files that crashes left, kept on the Mac with the binary that crashed: where every thread was, GDB at the crash, and the store's upkeep. See [Crashes and core files](#crashes-and-core-files). |
| `qnx-mac trace [options] <program> [args...]` | Runs the program in the persistent VM while QNX records kernel events, and writes a trace for [ui.perfetto.dev](https://ui.perfetto.dev): thread states and priorities, messages, pulses, interrupts, kernel calls and the program's own events. `--seconds <s>` alone traces the whole system; `--json` adds a summary for coding agents. See [Tracing](#tracing). |
| `qnx-mac log [options]` | Shows QNX's system log (slog2) from the persistent VM: what drivers, resource managers, system services and programs that call `slog2f()` or `syslog()` wrote, filtered by `--program`, `--buffer-set`, `--pid` and `--severity`, the last `--lines` (default 100), with control characters escaped. `--follow` prints new entries until Ctrl-C, `--wait <s>` waits a bounded time for them, and `--json` prints one result. See [The system log](#the-system-log). |
| `qnx-mac coverage report\|clean\|runtime` | Reports on the profiles `run --coverage` brought back, with Homebrew's `llvm-cov` (text, per function, lcov, HTML, JSON, or the lines never run), removes them, or builds the profile runtime for QNX now. See [Code coverage](#code-coverage). |
| `qnx-mac cargo [options] <cargo command> [args...]` | Runs cargo for Rust's `aarch64-unknown-qnx`: std built from the toolchain's `rust-src`, linked by `qnx-clang`, C code from the `cc` crate compiled by `qnx-clang`, and `cargo run`, `test` and `bench` running each program on QNX with `qnx-mac run`. `--json` prints one result, `--timeout`, `--env`, `--file` and the `--memcheck` options go to `qnx-mac run`, `--coverage` builds with code coverage and brings back each test binary's profile, and `--print-config` prints the same settings for plain cargo. See [Rust](#rust). |
| `qnx-mac editor [options] [<dir>]` | Writes a `.clangd` file in the project directory (default: the current one), so that editors that use clangd read QNX code as the drivers compile it; see [Editors](#editors). `--force` replaces the project's existing `.clangd`, `--force-target` the target files' one that another qnx-mac checkout wrote, `--headers c\|c++` says how to read `.h` files, `--print` prints the configuration and writes nothing, `--vscode` also writes VS Code's settings for it (see [VS Code](#vs-code)), and `--zed` writes a Zed debug configuration (see [Debugging](#debugging)). |
| `qnx-mac new [options] <template> <name> [<dir>]` | Writes a QNX project from a template into `<dir>` (default `./<name>`): CMake with a `qnx` preset, clangd's and VS Code's files, a README, and tests that `ctest` runs on QNX. `--list` lists the templates; `--json` prints one result. See [Starting a project](#starting-a-project). |
| `qnx-mac container <command>` | Runs an SDP host tool, such as `qcc`, `mkifs` or `mkqnximage`, in the container in the current directory. |
| `qnx-mac mcp build\|serve\|install` | Builds the [MCP server](#the-mcp-server) for coding agents (a checkout's; Homebrew's comes built), runs it on standard input and output as MCP clients do, or adds it to a client's configuration (`install --client claude-code\|codex\|claude-desktop\|vscode\|zed`, building it first if needed). |
| `qnx-mac skill install\|uninstall\|status` | Installs qnx-mac's [Agent Skill](#coding-agents) for coding agents: links in `~/.claude/skills` (Claude Code) and `~/.agents/skills` (Codex), or with `--zip <file>` a zip to upload in Claude Desktop or claude.ai; removes the links that lead to this qnx-mac's skill, and shows what is installed and whether Claude Code also gets the skill from [the MCP server](#the-mcp-server). `--json` prints one result. |
| `qnx-mac uninstall [options]` | Lists what qnx-mac left on this Mac, with sizes, and removes it after asking: the persistent VM (stopped first), the MCP clients' `qnx-mac` entries that `mcp install` wrote, the skill's links, the target files, the VM images, the cores, logs and builds in `~/.qnx-mac`, the tools image, and last, asked about again, the SDP's volume with your license activation (those two only for `~/.qnx-mac` or a `QNX_MAC_HOME` that holds qnx-mac's folders: every home shares them). `--dry-run` only lists, `--yes` removes without asking, `--keep-sdp` and `--keep-cores` keep those, `--json` prints one result. Removes only what it listed in the same run, and never runs `brew` or deletes a checkout: it prints those steps. See [Updating and removing](#updating-and-removing). |
| `qnx-mac version [--json]` | Prints qnx-mac's version and how it was installed, also as `qnx-mac --version`: `qnx-mac 0.1.0 (Homebrew)`, or in a checkout what `git describe` says (`qnx-mac 0.1.0-14-g3fa21c9-dirty (checkout /Users/you/qnx-mac)`). `--json` gives `version`, `release` (the release it is or leads to), `install` (`homebrew` or `checkout`), `root`, `commit` and `dirty`. `doctor` prints the same line first, and `doctor --json` has `version`. Give it when you report a bug. |
| `qnx-mac env` | Prints exports for `PATH`, `CC`, `CXX`, `AR`, `RANLIB`, `STRIP`, `NM` and `QNX_MAC_CMAKE_TOOLCHAIN` (the [CMake toolchain file](#cmake)): `eval "$(qnx-mac env)"`. With Homebrew, the paths are `$(brew --prefix)/opt/qnx-mac`'s, which outlive upgrades. |

`qnx-mac help` prints every command's options. Every command takes `-h` or `--help`, also with
`--json`: `qnx-mac <command> --help` prints that command's part of the usage on standard output and
exits 0, and `qnx-mac <command> <subcommand> --help` (`qnx-mac vm serial attach --help`) that
subcommand's; `qnx-mac help <command> [<subcommand>]` is the same, with or without `--json`. It never
runs anything: no container, no VM, no setup step, nothing written. An option's value is its value,
`-h` included: `qnx-mac log --program -h` shows the entries of a program named `-h`, and a value the
option can't take is refused before anything runs (`qnx-mac setup --package -h` starts no container
and asks for no login; `qnx-mac mcp install --client -h` doesn't build the server). An `-h` or
`--help` that belongs to something else is passed on: after the program of `run`, `trace` or `debug`
(`qnx-mac run ./prog --help` gives `--help` to the program), after the cargo command (`qnx-mac cargo
build --help` is cargo's, while `qnx-mac cargo +nightly --help`, before any cargo command, is
qnx-mac's), after `build`'s first compiler argument or `container`'s tool, and after `--`.

Settings come from the environment, each with a default that suits a standard install:
`QNX_MAC_HOME` (`~/.qnx-mac`: the target files, the VM, the core store, logs), `QNX_MAC_SYSROOT`
(`$QNX_MAC_HOME/qnx800`, the target files), `QNX_MAC_LLVM` and `QNX_MAC_LLD` (Homebrew's,
`/opt/homebrew/opt/llvm` and `/opt/homebrew/opt/lld`), `QNX_MAC_IMAGE` and `QNX_MAC_VOLUME` (the
tools image and the SDP's volume, `qnx-mac-tools:8.0` and `qnx-mac-sdp`), `QNX_MAC_VERBOSE=1`
to see the commands the drivers run, and `QNX_MAC_COMPILER_LAUNCHER` (none), a compiler cache for
the drivers to compile through ([Compiler caches](#compiler-caches)). The others belong to one feature each, and its section names
them; `qnx-mac help` lists them all.

### Exit statuses

`qnx-mac run` exits with the program's exit status, or with one of its own, as do `qnx-mac trace`
and `qnx-mac cargo run`:

| Status | Meaning |
| --- | --- |
| 124 | The timeout passed. It counts from the start of the image build. |
| 125 | QEMU stopped before the program finished. If QNX didn't finish booting, qnx-mac also shows the last console lines. In a persistent VM, also when `qnx-mac vm stop` shut it down during the run. |
| 124 (persistent VM) | The timeout passed; it counts from the start of the deploy. The program is killed on QNX and the VM stays up. |
| 126 | qnx-mac couldn't run the program: a bad option, a busy virtual machine, Docker not running, a failed image build, an image that booted another run's script ([Running programs](#running-programs)), and so on. With `--json`, it prints `{"ok":false,"exit_code":126,"error":"..."}`. |
| 141 | qnx-mac's standard output was closed: whatever read it is gone (`qnx-mac run prog \| head -1`). Without `--json` the run stops at the first line that can't be written, and the program is stopped, on QNX too; with `--json` the program runs to its end and the result can't be printed. |
| 151, 152, 154, 155 | A stop signal (SIGSTOP, SIGTSTP, SIGTTIN, SIGTTOU) stopped the program, and qnx-mac ended it as if that signal had killed it (below). |
| 130, 143, 129 | qnx-mac was interrupted by SIGINT (Ctrl-C), SIGTERM or SIGHUP. The program and everything in its process group are stopped, on QNX too, and its directory in a persistent VM is removed. With `--json`, the one result says `"error":"interrupted"` (or `"interrupted by SIGTERM"`, `"interrupted by SIGHUP"`) and has the output so far. |

QNX's shell gives a program killed by a signal the status 128 plus the signal number, so a segfault
gives 139. For such a status qnx-mac names the signal it probably was, for example
`exit status 139 (probably SIGSEGV)`, and `--json` gives `"signal":"SIGSEGV"`. It can only be
probable, because a program that calls `exit(139)` gives the same status.

A program that a stop signal stops (`raise(SIGSTOP)`, `kill(getpid(), SIGTSTP)`, or another process's
`kill`) would usually never finish, since qnx-mac gives it no terminal and no job control to continue
it. qnx-mac ends it with its process group as soon as it stops, even if something (a child of its
own, say) would have continued it later, and reports it as a program killed by that signal, with
QNX's numbers:

```console
$ qnx-mac run ./stops
qnx-mac: exit status 151 (SIGSTOP) after 0.2s
qnx-mac: the program was stopped by SIGSTOP (by itself or another process), so qnx-mac ended it as soon as it stopped
```

That is 151 for SIGSTOP, 152 for SIGTSTP, 154 for SIGTTIN and 155 for SIGTTOU, in both kinds of run,
and with `--json` `"signal":"SIGSTOP"` and `"signal_source":"stop"`: the signal isn't a guess there,
since QNX's shell said the program stopped. (Before, such a run exited 0.)

### Compiler drivers

`qnx-clang` and `qnx-clang++` work like `gcc` and `g++`, so they work as `CC` and `CXX` in
Makefiles:

```sh
eval "$(qnx-mac env)"           # sets CC, CXX and the rest; from a checkout, bin/qnx-mac env
qnx-clang++ -std=c++17 -O2 -c main.cpp -o main.o
qnx-clang++ main.o -o main -lsocket
make -C examples/hello
```

`qnx-ar`, `qnx-ranlib`, `qnx-strip`, `qnx-nm`, `qnx-objcopy`, `qnx-objdump` and `qnx-readelf` run
LLVM's `llvm-ar`, `llvm-ranlib` and so on. Use them instead of macOS's `ar`, `ranlib` and `strip`,
which only handle Mach-O files: a static library made with them links as if it were empty.
`qnx-mac env` also sets `AR`, `RANLIB`, `STRIP` and `NM`. For CMake, use the
[toolchain file](#cmake).

The drivers always build for QNX 8.0 aarch64le. A build tool that names that target anyway is
fine: `--target=` or `-target` with `aarch64-unknown-qnx`, `aarch64-unknown-unknown` (what Rust's
`cc` crate passes), `aarch64-unknown-nto-qnx800` or `aarch64-unknown-nto-qnx8.0.0`, and qcc's
`-Vgcc_ntoaarch64le` or `-Vgcc_ntoaarch64le_cxx`, are taken out and change nothing. Any other target,
and `-arch`, is refused.

`-shared` builds a shared library the way `qcc -shared` does: position-independent code, `crti.o`
and `crtbegin.o` as start files, and the same libraries as an executable, so a C++ library links
`libc++`. Use `-Wl,-soname,libfoo.so.1` to set its name:

```sh
qnx-clang -shared foo.c -Wl,-soname,libfoo.so.1 -o libfoo.so.1
qnx-clang main.c libfoo.so.1 -o main
qnx-mac run --file libfoo.so.1 main
```

As with qcc, a program can replace a C library's function with its own definition, and the
library's own calls to it use the program's: `qnx-clang` compiles with `-fsemantic-interposition`,
GCC's default. `qnx-clang++` doesn't, because in Clang that flag also stops the inlining of every
`inline` and template function in a library, which GCC still inlines; it made a test library's code
four times larger. In a C++ library compiled with `qnx-clang++`, a call to a function defined in the
same source file may be inlined, so a program's replacement of that function isn't seen by that
call (`__attribute__((noinline))` isn't enough: Clang still uses the return value it sees). If a C++
library relies on such replacement, define the function in a source file of its own, or compile the
file that calls it with `-fsemantic-interposition`.

`<atomic.h>` works as it does with qcc. Its header for this CPU, `<aarch64/atomic.h>`, has inline
assembly that GCC accepts and Clang rejects, so the drivers use their own copy,
`share/qnx-mac/include/aarch64/atomic.h`, written with compiler builtins and at least as strong in
memory ordering. `atomic_add()` and the other public functions are still the ones in QNX's libc.
In the same way, `share/qnx-mac/include/setjmp.h` adds one declaration ahead of the SDP's
`<setjmp.h>`, so that libc++'s `<csetjmp>` compiles: Clang requires the `[[noreturn]]` that
`<csetjmp>` gives `longjmp()` on its first declaration, and GCC doesn't. `setjmp()` and `longjmp()`
are unchanged. The other SDP headers compile with Clang as with qcc.

Known limitation: four barrier helpers in the SDP's `<aarch64/inline.h>` don't compile when a
program calls them, because their instructions belong to architecture extensions that
`-march=armv8-a` leaves out: `esb()` (RAS), `psb_csync()` (SPE), `tsb_csync()` (trace) and `sb()`
(speculation barrier). Including the header, and calling `isb()`, `dmb()`, `dmb_ishst()`, `csdb()`,
`ssbb()` and `pssbb()`, work. qcc accepts the first three, and refuses `sb()` too. qnx-mac doesn't
add those extensions, because that would change the architecture macros that must match qcc's. In
your own code, write the first three as the hint instructions they are, which GNU as also emits and
which do nothing on a CPU without the extension: `__asm__ __volatile__("hint #16" ::: "memory")` for
`esb`, `"hint #17"` for `psb csync` and `"hint #18"` for `tsb csync`. `sb` runs only on CPUs that
have it: put `__attribute__((target("sb")))` on the function that uses `__asm__ __volatile__("sb"
::: "memory")`.

Include directories are searched in qcc's order, wherever they are on the command line: `-I`, then
`-isystem` in the order given, then libc++'s headers (C++), qnx-mac's two headers and the SDP's, then
Clang's own, then `-idirafter`. So a header in your `-isystem` directory, such as a vendored `zlib.h`
in a CMake `SYSTEM` include directory, replaces the SDP's of the same name, as it would with qcc.

#### Compiler caches

Set `QNX_MAC_COMPILER_LAUNCHER` to a compiler cache, such as `ccache`, and the drivers run each
compile through it: `ccache /opt/homebrew/opt/llvm/bin/clang++ <every flag> -c ...`, with Clang's
own path and the SDP's include directories, so the cache hashes the QNX headers the compile reads.
The value is a command and its arguments separated by spaces. Links, `--version` and
`--print-compile-flags` run without it, and a launcher that isn't installed is an error, not an
uncached build. So do compiles whose extra files a cache wouldn't give back on a hit: `-gsplit-dwarf`
with `-dumpdir`, which every one-step build (`qnx-clang a.c b.c -o prog`) has, since ccache looks for
the `.dwo` only at the object's name and the cached object would name one that isn't there, and
`-fsave-optimization-record`, whose `.opt.yaml` ccache doesn't keep (`QNX_MAC_VERBOSE=1` says so for
each). It works the same from Make, CMake and Cargo's `cc` crate:

```sh
brew install ccache
export QNX_MAC_COMPILER_LAUNCHER=ccache
cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE="$QNX_MAC_CMAKE_TOOLCHAIN" && cmake --build build
```

Set it rather than CMake's `CMAKE_<LANG>_COMPILER_LAUNCHER`, which puts the cache in front of
`qnx-clang`, for two reasons. The cache would see a shell script as the compiler, and ccache, which
by default knows a compiler by its file's size and time, would not notice a `brew upgrade llvm`. And
it would hash `qnx-clang`'s command line, without the `-fdebug-compilation-dir` that the drivers add
(below): with ccache's `hash_dir` off, a second checkout gets the first one's `-g` objects, which
name the first checkout's directory, so that GDB looks for the sources there. The same holds for any
cache you run in front of `qnx-clang` yourself, such as `CC="ccache qnx-clang"`.

A cache reuses compiles across checkouts of a project, such as git worktrees, only when the command
lines match. With ccache, set `base_dir` to the folder that holds the checkouts and turn `hash_dir`
off (`CCACHE_BASEDIR=<folder> CCACHE_NOHASHDIR=1`), and keep each build directory inside its
checkout, so that the paths it rewrites relative to the build directory are the same in each. With
`hash_dir` off, ccache would give a second checkout the `-g` objects of the first, whose debug
information names the first one's directory, so that GDB looked for the sources there (gone, or
another version of them): the drivers name the directory of each compile with debug information
(`-fdebug-compilation-dir=$PWD`, only through `QNX_MAC_COMPILER_LAUNCHER`), which ccache hashes, so
those objects are each checkout's own and only objects without debug information are shared; your own
`-fdebug-compilation-dir`, `-ffile-compilation-dir` or `-fdebug-prefix-map` still wins.

fmt 11.0.2 with its 21 test programs (CMake, Ninja, `Release`, 54 compiles) built in 19 s without a
cache and 18 s on ccache's first build; the same build took 0.6 s again after `ninja clean`, and
0.5 s in a second checkout with the settings above (20 s without them). The cached programs' code
and data sections were byte for byte those of an uncached build. sccache 0.19 reused compiles only within one build directory there, with
`SCCACHE_BASEDIRS` set, and kache 2.3.0 passes every compile through uncached, because it doesn't
take `-fPIE` and `-fgnuc-version`, which the drivers always pass.

`-lpthread`, `-lrt` and `-ldl` are accepted and dropped, because QNX's libc provides those
functions and the libraries don't exist. Set `QNX_MAC_VERBOSE=1` to see the commands that run.

`-fsanitize=undefined` and its checks (`signed-integer-overflow`, `bounds`, `shift`, `null`,
`alignment` and the others of Clang's undefined group, and `unsigned-integer-overflow` and
`float-divide-by-zero`) build with UBSan, linked with the SDP's
`libubsan` as qcc links it, or with no runtime at all under `-fsanitize-trap=all`; AddressSanitizer
and the other sanitizers are refused, with the reason. See
[Finding memory errors](#finding-memory-errors).

## Starting a project

`qnx-mac new` writes a small QNX project that builds, opens in an editor and tests on QNX at once.
Its build needs CMake 3.24 or later (`brew install cmake`):

```sh
qnx-mac new resmgr temp-logger      # into ./temp-logger
cd temp-logger
cmake --build --preset qnx          # qnx-mac new configured it once with cmake --preset qnx
qnx-mac vm start                    # optional: each test then takes a second instead of a boot
ctest --preset qnx                  # the tests run on QNX, through qnx-mac run
```

```text
qnx-mac: wrote temp-logger/ from the resmgr template (version 1): 10 files
qnx-mac: configured temp-logger/build with cmake --preset qnx
qnx-mac: wrote .clangd and .vscode/ for clangd and VS Code
qnx-mac: wrote /Users/you/.qnx-mac/qnx800/.clangd, so that the SDP's headers open with QNX's flags
qnx-mac: next: cd temp-logger && cmake --build --preset qnx && qnx-mac vm start && ctest --preset qnx
```

| Template | What it makes | Its test on QNX |
| --- | --- | --- |
| `resmgr` | A resource manager serving `/dev/<name>`: `read`, `write`, and `devctl()` commands in a header that clients include; one thread, with a note on when to use a pool | A client reads, writes and sends commands; an unknown one gives `ENOTTY`; the path goes with the server |
| `msg` | A message-passing server (`name_attach()`, `MsgReceive()`, `MsgReply()`) and client (`name_open()`, `MsgSend()`, `MsgSendPulse()`), with typed messages in a shared header and the kernel's disconnect pulse handled | Replies, errors, the pulse and the disconnect, and the client program |
| `timer` | A timer delivering pulses to a channel at an explicit priority, a `MsgReceivePulse()` loop, and a stop pulse that a signal handler may send | 50 ticks of 10 ms arrive, in order, never early, in about 500 ms; a stop ends a run |
| `sensor` | Reads a serial port (`/dev/ser3`, where `vm serial attach` bridges a board) line by line and serves the latest line at `/dev/<name>` as a resource manager; nothing in it knows a device or a protocol | A pseudo-terminal stands in for the board: line endings, partial and long lines, one reading per open, stale input dropped |
| `c`, `cpp` | A plain C11 or C++17 program with a small library | The library's test, and the program's output matched |

The name is 1 to 32 characters: a lowercase letter, then lowercase letters, digits, `-` and `_`. It
names the directory (made with its parents), the programs, `/dev/<name>` and the C identifiers (with
`-` made `_`); the header is `include/<name>/<name>.h`, so it can't hide a system header. Names that
would break the build are refused: CMake's own targets, `m`, the C library's macros (`errno`,
`stdout`...), C and C++ keywords, an SDP library whose `<name/name.h>` the project's would hide
(`curl`), and for `resmgr` and `sensor` a device QNX's drivers serve (`null`, `tty`, `ser3`). Every
project has the same pieces:

- **CMake**: `CMakePresets.json` has a `qnx` preset for configure, build and test (Debug, into
  `build/`, with `compile_commands.json`). Its toolchain file is `cmake/qnx-mac.cmake`, which finds
  qnx-mac's [toolchain file](#cmake) from `QNX_MAC_CMAKE_TOOLCHAIN`, from the path `new` recorded in
  `cmake/qnx-mac.local.cmake` (ignored by git), or from `qnx-mac` on `PATH`, so the project itself
  names no path on your Mac. Tests run with `qnx-mac run`, which the toolchain file names as
  `QNX_MAC_COMMAND`. The preset runs tests one at a time, since one-shot runs can't share the VM.
  A `qnx-coverage` preset builds into `build-coverage/` with code coverage, and its tests bring
  their profiles back for `qnx-mac coverage report build-coverage/coverage` (see
  [Code coverage](#code-coverage)).
- **Configure once**: when CMake is installed, `new` runs `cmake --preset qnx`, so clangd has the
  project's own flags before the editor opens it. Without CMake, the project is still written, with
  a warning.
- **Editors**: `new` runs [`qnx-mac editor --vscode`](#vs-code), whose debug configuration offers the
  project's program; `--zed` adds Zed's. Those files hold paths on this Mac, so `.gitignore` keeps
  them out.
- **A README** with the commands, how to try the program (a server runs with `qnx-mac run --timeout
  3600` while `qnx-mac vm shell` uses it; the `sensor` README shows `vm serial attach` and `vm serial
  replay`), and `.qnx-mac-template`, which records the template, its version and qnx-mac's commit.
- **License**: the templates and what they generate are under [0BSD](share/qnx-mac/templates/LICENSE),
  so a project can use any license, or none.

`new` refuses an unknown template, a bad name, and a directory that exists and isn't empty (exit
status 1); with `--force` it writes into such a directory, but never replaces a file that is there,
and lists the ones it kept. 126 means the files couldn't be written: a new directory is written
beside its place and renamed into it at the end, so it appears whole or not at all, and what `new`
wrote into an existing one is removed again, the error naming it. `--no-configure` and
`--no-editor` skip those steps. `--json` prints one result:

```json
{"ok": true, "template": "resmgr", "template_version": 1, "name": "temp-logger",
 "directory": "/Users/you/src/temp-logger",
 "files": [".gitignore", ".qnx-mac-template", "CMakeLists.txt", "CMakePresets.json", "README.md",
           "cmake/qnx-mac.cmake", "cmake/qnx-mac.local.cmake", "include/temp-logger/temp-logger.h",
           "src/temp-logger.c", "tests/temp-logger_test.c"],
 "kept": [], "configured": true, "configure_error": null,
 "editor": {"clangd": true, "vscode": true, "zed": false, "clangd_target": true,
            "clangd_target_warning": null}, "editor_error": null,
 "next": ["cmake --build --preset qnx", "qnx-mac vm start", "ctest --preset qnx"]}
```

`editor.clangd_target` says whether the `.clangd` at the root of the target files, for the SDP's
headers ([Editors](#editors)), is this checkout's, and `editor.clangd_target_warning` why
not when `qnx-mac editor` left it as it is (another checkout's, a symbolic link on the target files'
path, a file that isn't qnx-mac's, target files that aren't writable). Neither makes `new` fail.

`qnx-mac new --list --json` gives `{"ok": true, "templates": [{"name", "version", "description",
"programs", "tests"}]}`; a refusal is `{"ok": false, "error": "..."}`.

## Editors

Editors and tools that use clangd, such as VS Code's clangd extension, Zed, Neovim and Claude
Code's LSP diagnostics, read a source file with the Mac's own target and headers, and report false
errors such as `'sys/neutrino.h' file not found` or `call to undeclared function 'ChannelCreate'`.
To have them read QNX code exactly as `qnx-clang` and `qnx-clang++` compile it, run once in your
project:

```sh
qnx-mac editor
```

```text
qnx-mac: wrote ./.clangd: .c files get qnx-clang's flags, C++ files qnx-clang++'s, .h files are C++ (the project has C++ files)
qnx-mac: wrote /Users/you/.qnx-mac/qnx800/.clangd, so that the SDP's headers open with QNX's flags
```

The project's `.clangd` adds the drivers' own compile flags, which `qnx-clang --print-compile-flags`
prints, to each file by its extension: the target, QNX's predefined macros (`__QNX__=800`,
`__QNXNTO__` and the rest), and the SDP's C headers, with its libc++ headers for C++.

- `.c` files get `qnx-clang`'s flags.
- `.cc`, `.cp`, `.cpp`, `.cxx`, `.c++` and `.cppm` files get `qnx-clang++`'s.
- `.hh`, `.hpp`, `.hxx`, `.h++`, `.ipp`, `.tpp`, `.txx` and `.inl` files are read as C++ headers.
- `.h` files are read as C++ if the project has a file with one of those C++ extensions, and as C
  otherwise. `--headers c` or `--headers c++` chooses.
- clangd matches extensions without regard to case on macOS, so `.C` and `.H` files are read as C.

qnx-mac then writes a `.clangd` at the root of the target files too, so that the SDP's headers that
go to definition opens are read with QNX's flags. Whenever it leaves that file as it is, it says why
in a line that starts with `qnx-mac: warning:` and carries on, with exit status 0: the project's
`.clangd` works without it.

- **Not writable**: make the target files writable and run `qnx-mac editor --force` again.
- **Another checkout's**: the file names the qnx-mac checkout that wrote it (its
  `share/qnx-mac/include`). While that checkout exists, its paths work, and replacing them with this
  checkout's would break the SDP's headers in every editor once this one is removed, as a worktree
  is. So `editor` leaves it, naming both checkouts, unless `--force-target`, which gives it this
  checkout's paths: run that only from the checkout you keep, never from a worktree or a scratch
  checkout. `--force` doesn't touch it: that flag is for the project's own `.clangd`. A file that
  names this checkout, or a checkout that no longer exists, is written again.
- **A symbolic link on the path**: it doesn't write the file through a link on the target files'
  path (the `qnx800` folder itself, or a folder above it, such as a `QNX_MAC_HOME` that is a link,
  also before a `..` in `QNX_MAC_SYSROOT`): the file would land in the folder the link leads to,
  which may be another qnx-mac home's target files, and give its editors this checkout's paths. The
  one link it writes through is your own `~/.qnx-mac/qnx800` (`~` from the user database, not
  `$HOME`) when that folder is the only link on the path, as when you keep the target files on
  another disk. For any other link, if the target files are yours alone, run `qnx-mac editor
  --force` with `QNX_MAC_SYSROOT` set to their real path; the warning leaves that advice out when
  the real path is your own `~/.qnx-mac/qnx800`. A scratch `QNX_MAC_HOME` for tests needs a `qnx800`
  folder of its own, with links to the libraries inside it, as `tests/editor.sh` makes one. macOS's
  own links (`/var` and `/tmp` lead into `/private`) are root's and don't count.
- **Not qnx-mac's**: a `.clangd` without qnx-mac's first line is yours, and is never replaced.

- **Single files and Make projects** need nothing else. If a Makefile passes flags of its own, such
  as `-Iinclude` or `-DDEBUG`, list them one per line in a `compile_flags.txt` next to the
  `.clangd`; clangd adds the QNX flags to them.
- **CMake**: configure with `-DCMAKE_EXPORT_COMPILE_COMMANDS=ON` into `build/`. clangd finds
  `build/compile_commands.json` by itself, takes each file's own flags from it and adds the QNX
  flags from `.clangd`. For another build directory, link its `compile_commands.json` into the
  project's root.
- **Mixed C and C++ projects**, in particular CMake ones: every `.h` file follows `--headers`, which
  is C++ as soon as the project has one C++ file. For a header that only `.c` files include, clangd
  would have inferred C from the compile database, but the `.clangd` comes after it and reads the
  header as C++, so C-only code such as `char *b = malloc(n);` shows false errors. If your `.h`
  files are mostly C, run `qnx-mac editor --force --headers c`, and give C++ headers a C++
  extension such as `.hpp`. Otherwise keep the C code and its headers in a directory of their own,
  outside the C++ project's, and run `qnx-mac editor --headers c` there. A `.clangd` in a
  subdirectory doesn't do it: clangd adds its flags to the parent's instead of replacing them.

The `.clangd` contains absolute paths to your target files, so keep it out of version control, and
run `qnx-mac editor --force` again after moving them or updating qnx-mac. qnx-mac never replaces an
existing `.clangd` without `--force`. With `--vscode`, `--zed` or `--force-target`, a `.clangd` that
already holds exactly what it would write is up to date, so those files can be added to a project
set up before, or the target files' `.clangd` replaced, without `--force`. It never writes through a
`.clangd` that is a symbolic link, or over a directory, even with `--force`. `--print` prints the
configuration for you to merge into your own, and writes nothing. It doesn't write a
`compile_commands.json`, so it never touches yours.

### Which clangd

Point your editor at Homebrew's clangd, `/opt/homebrew/opt/llvm/bin/clangd`: it is the tested one
(23.1.5). Editors start the `clangd` they find on `PATH` by default, and on a Mac that is Apple's,
`/usr/bin/clangd`, from the Command Line Tools, since Homebrew's LLVM isn't on `PATH`. Apple's
clangd reads C++ as C++14 by default, where `qnx-clang++` uses C++17, so C++17 code shows false
errors such as `no template named 'optional' in namespace 'std'`. `qnx-mac editor` prints a note
when the `clangd` on `PATH` is Apple's, or when there is none.

- **Zed** uses a `clangd` on `PATH` if it runs, and otherwise downloads its own. In Zed's
  `settings.json`:

  ```json
  "lsp": { "clangd": { "binary": { "path": "/opt/homebrew/opt/llvm/bin/clangd" } } }
  ```

- **VS Code**: run `qnx-mac editor --vscode`, which sets this up; see [VS Code](#vs-code). By
  hand, the clangd extension's `clangd.path` setting is `clangd` by default, found on `PATH`, and it
  offers to download clangd when there's none. In `settings.json`:

  ```json
  "clangd.path": "/opt/homebrew/opt/llvm/bin/clangd"
  ```

The `.clangd` doesn't set `-std`: its flags come after a compile database's, so it would override a
CMake project's own `-std=c++20`. The flags name no Clang path or version, so a clangd that an
editor downloads by itself should work too, but it isn't tested.

clangd's `--query-driver` option isn't needed and isn't enough: it reads include paths and the
target from a driver, but not QNX's predefined macros.

### VS Code

VS Code needs the [clangd extension](https://marketplace.visualstudio.com/items?itemName=llvm-vs-code-extensions.vscode-clangd)
(`llvm-vs-code-extensions.vscode-clangd`). Microsoft's C/C++ extension (`ms-vscode.cpptools`)
doesn't read `.clangd`, so its IntelliSense reports the false errors that `.clangd` fixes. In your
project, run:

```sh
qnx-mac editor --vscode
```

Besides the `.clangd`, it writes three files in `.vscode`:

- `settings.json` sets `clangd.path` to Homebrew's clangd, and turns off the Microsoft C/C++
  extension's IntelliSense with `"C_Cpp.intelliSenseEngine": "disabled"`, for this project only.
  The rest of that extension, such as its debugger, keeps working.
- `extensions.json` recommends the clangd extension and the Microsoft C/C++ extension, for its
  debugger, so VS Code offers to install them when the project opens.
- `launch.json` has a "QNX: debug a program" configuration (see [Debugging](#debugging)), and "QNX:
  open a core file", which asks for a core's id from `qnx-mac core list` (default `latest`) and
  opens it at the crash with the binary that crashed, kept with it, with no VM; the program it also
  asks for is used only for a core pulled from QNX, which has none. The session starts stopped at
  the crash, with the Call Stack, the variables and the source line shown. Continue and Step are
  refused for a core, as GDB refuses them, and Stop ends the session (the Debug Console then says the
  program "exited with code 42", the placeholder the extension gives at Stop; see [Debugging from an
  editor](#debugging-from-an-editor)). The configuration's
  `coreDumpPath` is what makes the extension treat the session as a core's: without it, VS Code
  shows the program running and never asks for its stack. It names the program, since the extension
  only checks that the file exists, and `qnx-gdb` opens the core you asked for.

VS Code has to trust the folder. In Restricted Mode, it runs neither the clangd extension nor the
workspace settings, and a status bar showing no errors means nothing has been checked.

qnx-mac never replaces a `.vscode/settings.json`, `extensions.json` or `launch.json` of your own, even with
`--force`: it leaves the file as it is and prints the lines to add. It rewrites only the files it
wrote, which start with a `// Written by qnx-mac editor --vscode` comment; delete that comment to
keep it from rewriting them. `clangd.path` and `miDebuggerPath` are absolute paths on your Mac, so
think twice before committing these files to a shared repository.

## Debugging

`qnx-mac debug` debugs a program running on QNX, with source lines, threads and variables. It runs the
SDP's own `ntoaarch64-gdb` in the container and `pdebug` on QNX, and connects them over the VM's SSH,
with an `ssh` that GDB runs in the container; native LLDB can't talk to `pdebug`. It needs a running
[persistent VM](#the-persistent-vm), and doesn't start one for you:

```sh
qnx-mac vm start
qnx-clang++ -g -O0 main.cpp -o app
qnx-mac debug app one two            # copy app to QNX, run it under pdebug, stop at main
qnx-mac debug --file libfoo.so.1 app # also install a library next to it
qnx-mac debug --env LOG_LEVEL=debug app  # an environment variable for the program, as with run
qnx-mac debug --attach 12345 app     # a process already running on QNX; left running afterwards
qnx-mac debug --core /data/var/dumper/app.core app   # a crash: a path on QNX
qnx-mac debug --core app.core app    # the same, on the Mac; needs no VM
qnx-mac core debug app-2026          # a core that qnx-mac run kept, with the binary that crashed
```

GDB reads its commands a line at a time, so a program argument, the program's path, a `--file` path
or a `--core` path with a control character in it, such as a newline, is refused with status 126:
it would end one GDB command and start another. A tab in an argument is fine. A core file's path on
QNX may have spaces or quotes in it.

Program arguments reach the program as `qnx-mac run` passes them, spaces, quotes, backslashes and
shell characters included, with two exceptions that GDB's QNX target can't pass, quoted or not, and
that `qnx-mac debug` refuses with 126: an empty argument, which the target drops along with every
argument after it, and an argument that starts with `<`, `>` or `2>` (so `>>` and `2>&1` too), which
it takes for a redirection of the program's input or output. `x<y`, `1>x` and ` <x` are passed.

Sources are found because they, and the target files, are mounted in the container read-only at
the same paths as on the Mac, so a path with a space works too. QNX's libraries are found with
symbols: `info sharedlibrary` shows `Yes`. A library installed with `--file` resolves the same way.

The source paths come from the program's debug information, which whoever built the program
chooses, so qnx-mac doesn't trust them to say what to mount:

- the program's directory and the current directory are the project's roots, unless one is your
  home directory, a folder above it, a whole disk (`/Volumes/<name>`, `/System/Volumes/Data`),
  `/Users`, `/Users/Shared`, `/private` or the temporary folder itself (`$TMPDIR`, `/tmp`), by its
  path, by its real one (`cd "/Volumes/Macintosh HD/Users/me"` is your home directory), or by its
  device and inode, which catch the names neither gives (`/System/Volumes/Data/Users/Shared` is
  `/Users/Shared`; the top of any disk, whatever its name, is a whole disk);
- for the sources inside a root, the deepest folder that holds all of them, and the program's
  directory's parent when that is inside the root, is mounted whole, never anything above the root:
  `cd ~/Documents && qnx-mac debug proj/build/prog` mounts `~/Documents/proj`, not `~/Documents`.
  The parent is left out when the program's directory is the top of a project, which a rebuild
  doesn't remove: it holds `.git` (or `.hg`, `.svn`, `.jj`), `CMakeLists.txt`, `meson.build`,
  `Cargo.toml` or `configure.ac`. A `Makefile` doesn't count, since CMake and `configure` write one
  into the build directory;
- any other source file is mounted alone, as that one file, up to 256 of them, and so is a source in
  the project reached through a symbolic link to a folder outside it; two or more sources through the
  same link (`vendor -> ../vendorlib`) have instead the deepest folder that holds them mounted, from
  where the link leads, when that folder passes the rules for a root, so that a vendored library with
  hundreds of sources loses none;
- a source named with `..` in its path (a header included as `../common/util.h`, or `../src/main.c` in
  an out-of-tree build) counts as the path it leads to, if that is the same file on the Mac: a
  symbolic link on the way can lead elsewhere, and then the source isn't mounted;
- qnx-mac never chooses a source inside your home directory's own dot-folders (`~/.ssh`, `~/.config`)
  or `~/Library`, by its path or by where its symbolic links lead, nor one in a dot-folder inside
  the project (`.git`) or, outside the project, in any dot-folder. The project itself may be inside
  one, as a git worktree in `.claude/worktrees` is, if that isn't one of your home directory's own.
  With `HOME` empty or unset (under launchd, or in CI), the home directory these rules mean is the
  one in the user database; if it has none, no source is mounted, and a warning says so.

So run `qnx-mac debug` from the project's directory, or keep the program in it, to have the
project's sources mounted together. A source that GDB can't show is one of the excluded ones: move
it out of the dot-folder, or copy it into the project, and build again. For VS Code the current
directory is qnx-mac's `bin`, so sources outside the program's directory are mounted file by file.
A folder that is mounted whole holds everything in it, read-only, dot-folders such as `.git` and
files such as `.env` included: GDB's container (and GDB's `shell`) can read them. If the program sits
at the top of a project with none of those files (a plain `Makefile` project, say), its directory's
parent is mounted when you run from there: `cd ~/Documents && qnx-mac debug proj/prog` mounts
`~/Documents`, so run it from `proj`.

The project's folder is mounted, not each source's own: a rebuild that removes a directory and
makes it again (`rm -rf build`, with the program and sources it generated in it) replaces the
mounted directory itself, and OrbStack then sometimes gave the next container the removed one,
so that GDB said `<program>: No such file or directory`. Measured after a 3-minute pause between
`vm stop` and `vm start`, with the program's directory removed and built again in it: the first
session failed 3 of 3 times with the program's own directory mounted, and passed 8 of 8 with the
folder above it mounted (and 3 of 3 more as a second session). When the program and its sources are
in the very directory a rebuild replaces, and you run `qnx-mac debug` from there or from outside the
project, that directory is still the one mounted, and so is `build/` when the only sources are ones
the build generated in it: if the first session after such a rebuild says the program is missing,
start another, which saw the new directory every time it was measured.

A file replaced inside a mounted directory (a new file, as a build or an editor that saves to a new
file writes) was always seen as it is now, and so was a source written in place (the same file, as
other editors save): 30 sessions of 30, on an external disk and on the internal one. Under `$TMPDIR`
an audit saw files written in place stay as they were, in new containers, for minutes, so keep
projects out of it.

No file is mounted by itself: the program, `--file` files, a core file on the Mac and each source
file mounted alone are copies the session makes in its own directory, mounted at the files' paths,
and removed with the session. That holds with `--attach` and `--core` too, which copy the program
(and a core on the Mac). A copy is an APFS clone, which takes no space, when the file is on the same
APFS volume as `QNX_MAC_HOME` (`~/.qnx-mac`); from another volume, such as a project on an external
disk, it is a full copy, which takes the file's size on the home's disk for as long as the session
lasts. A source file that can't be copied (one you can't read) is left out with a warning. A source
file is copied from its real path, the one qnx-mac checked, without following a symbolic link, and
only as a regular file: one replaced by a link after the check (to `~/.ssh`, by someone else who can
write to the project) is left out with a warning. A hard link is the same file under another name,
so no rule on paths can tell one to a key from a source: don't keep hard links to private files in a
project.

Why copies: a file mounted by itself may be one that was replaced just before, by a rebuild, an
editor's save, or `vm start`'s new `known_hosts`, and OrbStack then sometimes gave the container
the file as it was before, in one of two ways. Either the container saw the removed file, shown as
deleted (`ls` gives `-?????????`; GDB says `No such file or directory` for a program built again a
moment before, ssh `No ED25519 host key is known`), or docker refused to start the container, with
`bind source path does not exist`, while the file was there on the Mac. It happened mostly after a
pause of a few minutes between `vm stop` and `vm start`. So a session debugs the program as it was
when the session started, the copy that runs on QNX; to debug a new build, start a new session.

The session owns what it starts: a directory in `/tmp` on QNX, `pdebug` on a free port, and a
container, so two sessions at once work. The container is named `qnx-mac-debug-<pid>-<random>`
and labelled with its `QNX_MAC_HOME`, resolved (`docker ps --filter label=qnx-mac.home=<home>`
lists one home's). They all go away when GDB exits, whether it quits, the terminal closes or
qnx-mac is killed outright; the VM stays up. If qnx-mac's whole process group is killed at once,
QNX is still cleaned up, and the next session removes what is left on the Mac. A session cut short
by `qnx-mac vm stop` or a QEMU crash leaves its directory in `/tmp` on QNX, which is on the VM's
persistent disk, until the next `qnx-mac vm start`. The program that GDB started goes too: the SDP's
GDB detaches from it when it exits, rather than kill it, so with `--interpreter mi2` (VS Code, the
MCP server) qnx-mac has GDB kill it first, at `-gdb-exit` or the end of GDB's input, when the
editor's last command to start or attach started it (`-exec-run`, or `run`, `start` or `starti`,
also through `-interpreter-exec console`). A process GDB attached to (`--attach`, `-target-attach`
or `attach`), or detached from, is left running. In a terminal, type `kill` before `quit` to end it
under GDB; otherwise it runs on by itself for the moment until the session's teardown kills it.
`qnx-mac debug` exits with GDB's status, 128 + the signal's number if GDB crashed
([below](#when-gdb-crashes)), or 126 if it couldn't start the session.

From a script, feed GDB its commands on standard input. While the program runs, GDB reads no input,
the end of input included, as plain GDB does; a program that never reaches a breakpoint keeps the
session open. Give such a script a time limit: `perl -e 'alarm 120; exec @ARGV' qnx-mac debug app <
commands.gdb` ends it after two minutes, and leaves nothing behind.

In a terminal, Ctrl-C belongs to GDB as usual: it stops the running program at a `(gdb)` prompt. It
ends the session only before GDB has started. `quit` ends the session. If an interrupt leaves the
program stopped with `Program stopped.` in a system call, that is the normal effect of interrupting
a blocked program; `continue` carries on.

`pdebug` serves the first client that connects, with root's rights on QNX, so its port is never
opened on the Mac, where any local process could connect to it before GDB. GDB connects with
`target qnx | ssh -W`: the `ssh` runs in GDB's container, with copies of the VM's key and host key
mounted read-only from a directory of the session's own that only you can read (they are never put
in the image), and goes to the VM's SSH port on the Mac. Copies, because `qnx-mac vm stop` removes
the VM's `known_hosts` and `vm start` writes a new one: the first session after a restart, given the
file itself, could get the removed one from the container runtime (ssh: `No ED25519 host key is
known`, `Host key verification failed`), or none (docker: `bind source path does not exist`). It
finds the Mac at `host.docker.internal`, which OrbStack and Docker Desktop forward to ports bound to
`127.0.0.1` (tested with OrbStack); `host.lima.internal` is tried next for Colima and Lima. If neither
works, set `QNX_MAC_DEBUG_HOST` to a name or address that reaches the Mac from a container. If GDB
can't connect to `pdebug`, the session ends with 126 and says so.

GDB prints the program's output itself, on standard error when it isn't a terminal. libc++ has no GDB
pretty printers in the SDP, so a `std::string` prints as its internal representation, in which the
text is still readable. A spurious `SIGTRAP` was seen once in development after deleting a
breakpoint that another thread had already reached; 13 attempts to reproduce it with this GDB and
`pdebug` didn't. If you meet one in a program with several threads, `continue` recovers.

**A thread that ends as the program resumes.** Now and then, when a program with several threads is
continued or stepped, GDB prints `PC register is not available` and the program stops making
progress, with no stop reported. This is a fault of GDB's QNX target or of `pdebug`, which qnx-mac
can't change: each time a thread starts or ends, `pdebug` stops the program to tell GDB, naming a
thread, and GDB resumes the program from that thread. Usually it names a thread that is alive. When
it names the thread that has just ended, GDB can't read that thread's registers, gives up, and
leaves the program stopped on QNX. In testing it happened with `tests/debug/threads.cpp` stopped at
a breakpoint in one worker thread just as `main` created the other, stepped once, and then continued
without breakpoints, as both workers ended: once in 22 runs, and 4 times in 39 runs with GDB's own
tracing on (`set debug infrun 1`, which shows the thread `pdebug` names). A program that only starts
and ends 320 threads, with or without such a stop, didn't show it in 9 runs.

- With `--interpreter mi2` (VS Code, and programs that drive GDB's MI), qnx-mac handles it: it sees
  the message while the program runs, asks GDB which threads are alive, and resumes the program
  from one of them, as the command that was running asked: the same step from the same thread if
  that thread still lives, otherwise a continue. The editor shows GDB's message and a line starting
  `qnx-mac:`, and the session goes on.
- At GDB's own prompt (`qnx-mac debug` without `--interpreter`), qnx-mac doesn't resume the program
  for you, since you may be typing, but it tells you what to type. Right after GDB's message, before
  the prompt, a line like this one appears, naming a thread that is alive (the one that last stopped
  if it still is, as thread 1 can end too):

  ```text
  PC register is not available
  qnx-mac: a thread ended as GDB resumed the program, and GDB left the program stopped. To go on, type "thread 2", then "continue" (or the step you ran).
  ```

  Type those two commands. If no thread is left alive, the line says to end the session with `kill`
  or `quit`. The line comes from a few lines of GDB's own Python (`container/gdb-hint.py`) that run
  when GDB is about to show its prompt after the program was resumed and no stop was reported; your
  typing, history, completion, Ctrl-C and GDB's output don't pass through qnx-mac.
- With `--interpreter dap` (Zed) it wasn't seen in testing, and qnx-mac doesn't handle it there; if a
  session stops responding after a continue, end it and start again.

**A breakpoint that two threads reach at once.** When two threads of a program hit breakpoints at the
same moment, each on its own CPU (the VM has two), both trap, but GDB reports only one stop; QNX keeps
the other thread's trap and reports it when the program is resumed. By then GDB may have no
breakpoint there: you deleted it, or it was one GDB set for a step of its own (`finish`,
`next` over a call) and dropped when that step ended. GDB then reports the late trap as the program
receiving `SIGTRAP`, at the old breakpoint's line or where the step would have ended, and stops the
program, though nothing is wrong with it. This is how GDB's `qnx` target handles a trap it no longer
expects; qnx-mac can't change GDB or `pdebug`. In testing, with `tests/debug/threads.cpp` stopped in
one worker, stepped with `next` and `finish`, its breakpoint deleted and the program continued, it
happened in 4 of 22 sessions; with `tests/debug/together.c`, whose two threads reach one line
together, in about half.

- With `--interpreter mi2` (VS Code, the MCP server, and programs that drive GDB's MI), qnx-mac
  handles it: it holds back a `SIGTRAP` stop that arrives while the program runs and asks GDB for the
  thread's signal and instruction. A breakpoint trap (`si_code` 1) at an instruction that isn't a
  trap instruction is one that GDB had already removed: qnx-mac resumes the program as the command
  that was running asked, the same step from the same thread or a continue, and the editor sees
  GDB's message and a line starting `qnx-mac:` instead of a stop. A `SIGTRAP` of the program's own,
  from `raise`, `kill` or a trap instruction in its code, is reported as usual.
- At GDB's own prompt, qnx-mac doesn't resume the program, but a line before the prompt says what
  happened:

  ```text
  Thread 3 received signal SIGTRAP, Trace/breakpoint trap.
  qnx-mac: thread 3 stopped at a breakpoint that GDB had already removed: it trapped there as another thread stopped the program, and QNX reported it only now. Nothing is wrong with the program: type "continue" (or the step you ran) to go on.
  ```

- With `--interpreter dap` (Zed), the stop is reported as GDB gives it: continue.

The same race can end a step early, and that is GDB's normal behaviour on every target: while one
thread steps (`next`, `finish`), the others run, and if one of them reaches a breakpoint first, the
step ends with a stop at that breakpoint, in that thread.

#### When GDB crashes

The SDP's GDB (14.2) crashes now and then in a program with several threads; the fault is in GDB,
which qnx-mac can't change. While one thread steps (`next`) and another reaches a breakpoint, GDB can
fail one of its own checks, `internal-error: finish_step_over: Assertion
'ecs->event_thread->control.trap_expected' failed` (or `resume_1: Assertion ...`), and then end with
`Fatal signal: Aborted` (or `Segmentation fault`). In testing (`tests/debug-stress.sh`: sessions that
stop at a breakpoint in a worker thread of `tests/debug/threads.cpp` and step once, two at a time on
a busy Mac) it happened in 4 of 200 sessions, and each `resume_1` failure also crashed or hung the
session running beside it. A conditional breakpoint on a function that two threads call in a loop
(`break tick if id == 99`, which `tests/debug-tests.sh` uses) sets it off within seconds every
time, since GDB steps each thread over the breakpoint to test the condition. No GDB setting avoids
it on this target: GDB's `qnx` target refuses `set scheduler-locking step` and non-stop mode, and
doesn't use displaced stepping.

When GDB crashes, `qnx-mac debug` ends the session, leaving nothing behind, exits with 128 + the
signal's number (134 for `SIGABRT`, 139 for `SIGSEGV`), as a shell reports a process that a signal
ended, and says so on standard error, with the last lines GDB wrote when it spoke MI:

```text
qnx-mac: GDB crashed (signal 6, SIGABRT): a fault in the SDP's GDB, not in the program or qnx-mac. The session has ended; start it again.
qnx-mac: the last of what GDB wrote:
qnx-mac:   &".../gdb/infrun.c:6265: internal-error: finish_step_over: Assertion `ecs->event_thread->control.trap_expected' failed.\nA problem internal to GDB has been detected,\nfurther debugging may prove unreliable."
qnx-mac:   &"Fatal signal: "
```

With `--interpreter mi2`, the editor's debug console also gets the first of those lines and GDB's
`internal-error` text, as console output (`~` records): VS Code shows those, and not GDB's own
message, which GDB writes as log records (`&`), which VS Code drops. VS Code then adds "GDB exited
unexpectedly with exit code 139". A crash during a command typed in VS Code's Debug Console (`-exec
...`) shows only that: the C/C++ extension takes what GDB writes until the command's reply as that
command's output, and no reply comes.

GDB has also been seen to stay after such a crash until it read another line, back in its loop; an
editor with nothing to send would then wait until you press Stop. With `--interpreter mi2`, qnx-mac
watches GDB's output for its fatal error, sends GDB a harmless command of its own, and if GDB is
still there 3 seconds later, ends its input, so that the session ends by itself with the crash's
status. In a terminal, or with `--interpreter dap`, GDB's message is shown, and the next line you
type, or ending the session, ends it.

Start the session again. GDB runs under the container's init, not as its first process: a first
process that crashes ends with 127, which looked like a missing command, or doesn't end at all.

GDB also crashed, with `terminate called after throwing an instance of 'gdb_exception_quit'`, when an
interrupt reached it as it ended a session (`-gdb-exit` in MI, or the end of its input). qnx-mac
interrupts GDB to end a session only while the program runs, when GDB can't read the request
otherwise, and not while an interrupt asked for just before (`-exec-interrupt`, or Ctrl-C to qnx-mac)
is still on its way: that one stops the program, and GDB then reads the request. In the testing
above, it ended 11 of 100 sessions before that change, and none of 100 after.

### Debugging from an editor

Both editors run `bin/qnx-gdb`, a small wrapper, in place of GDB. It runs `qnx-mac debug --interpreter
mi2` or `dap`, and the protocol is the only thing on standard output. Start the VM yourself first
with `qnx-mac vm start`. Your program needs to be built with `-g`.

**VS Code**: `qnx-mac editor --vscode` adds the "QNX: debug a program" configuration to
`.vscode/launch.json` and recommends the Microsoft C/C++ extension for its debugger. To debug:

1. Start the VM: `qnx-mac vm start`. Build the program with `-g`, for example `qnx-clang++ -g -O0
   main.cpp -o app`.
2. In the project directory, run `qnx-mac editor --vscode` once, then open the folder in VS Code,
   trust it, and install the recommended extensions when VS Code offers them.
3. Open Run and Debug, choose "QNX: debug a program" and press F5 (Run > Start Debugging). VS Code asks
   for the program's path, relative to the project: `app`.

Breakpoints, stepping, variables, watches and Stop work. The path you give is passed twice, as
`program` and as the wrapper's argument in `miDebuggerArgs`. Arguments for your program go after it
in `miDebuggerArgs`, for example `"\"${workspaceFolder}/${input:qnxProgram}\" one two"`; VS Code's
`args` key isn't used, because the extension's own launch steps, which would pass it, are replaced
by one harmless command (`customLaunchSetupCommands`): GDB is already connected and has the program
loaded. The configuration names `"targetArchitecture": "arm64"`, the program's architecture
(QNX's aarch64le, not the Mac's): without its own launch steps the extension doesn't ask GDB, and
without that key it stops at once with "Unable to start debugging. Specified argument was out of
the range of valid values. (Parameter 'arch')". Run `qnx-mac editor --vscode` again to update a
`launch.json` it wrote before; add the key yourself to a configuration of your own.

On macOS the extension checks that the GDB it starts is code-signed (`codesign --display`), and
`qnx-gdb` is a shell script, so the Debug Console starts with "WARNING: Debugger executable
'…/bin/qnx-gdb' is not signed. As a result, debugging may not work properly." It is only a message:
no dialog, and nothing is blocked. It is meant for a GDB that debugs Mac programs, which macOS
allows only when signed; this GDB runs in a container and debugs a program on QNX. No launch setting
turns it off: the extension checks every GDB it starts itself, and skips the check only for LLDB
(`"MIMode": "lldb"`) or a `pipeTransport`, neither of which fits. If the launch fails for another
reason, the extension shows the warning with that error, so read past it to the error.

The Call Stack lists the program's threads by their QNX thread ids, as `[1]`, `[2]` and so on:
GDB calls a QNX thread `pid P tid T`, a form the extension doesn't read and for which it would make
up ids (-2, -3, shown as `[4294967294]`), so `qnx-mac debug --interpreter mi2` names it `Thread T` in
GDB's replies.

While the program runs, the Call Stack lists its threads as running, and the Pause button stops it.
The extension learns the threads only from GDB's `-thread-info`, which GDB, unable to read input
while the program runs on this target, answered only at the next stop: the Call Stack showed
"Running" with no thread, and VS Code had no thread to pause. `qnx-mac debug --interpreter mi2`
answers `-thread-info` itself while the program runs, from the threads GDB has reported starting
and ending, with no frames, and drops GDB's late reply; once the program stops, GDB answers. GDB
reports a program it stopped as having received signal 0, because of how `pdebug` reports it; the
extension would take that for a signal the program got, so `qnx-mac debug` reports it as `SIGINT`,
the pause the extension asked for.

A breakpoint added while the program runs takes effect without leaving it stopped: the extension
pauses the program, adds the breakpoint and resumes it, and the next stop is the breakpoint's.

A thread that ended while the program ran is left out of the threads GDB lists at a stop, and of the
threads listed as running after it: GDB on QNX doesn't see a thread end until the program does (and
warns `Thread ... already exists!` when QNX gives a new thread its id), can't read its registers,
and the extension ended the session at that stop with "Error while trying to enter break state.
Debugging will now stop."

GDB takes a new thread with the ended one's id for the ended one, and reports no new thread. So a stop
in it, such as a breakpoint in a thread that the program starts and ends many times a second, named a
thread the extension had been told was gone. The session then ended with "Failed to find thread 2 for
break event", every time once an earlier stop had listed the threads without it. `qnx-mac debug
--interpreter mi2` tells the extension about that thread again, with the `=thread-created` record
GDB writes for a new thread: after GDB's warning, or else just before the stop.

After Stop, the Debug Console says the program "exited with code 42" or "with code 0". Neither is the
program's status. Both are placeholders of the extension's own: it adds an exit record with code 42
when it stops a session, and makes one with code 0 when GDB says the program has gone. When the
program was running at Stop, the 42 often wins a race inside the extension; when it was stopped, the
0 does. In fact, the `kill` that Stop sends ends the program with `SIGKILL`, as the line before it
says: `[Inferior 1 (pid N) killed]`.

In a program that starts and ends threads many times a second, GDB sometimes loses the interrupt
for a pause, or for the end of the session, altogether, a fault of GDB's with `pdebug`: on QNX, a
program that started a thread every 50 ms lost about one pause in three, and the interrupt for
`-gdb-exit` in 3 of 8 sessions, after which the program ran on and the session never ended.
`qnx-mac debug --interpreter mi2` sends GDB the interrupt again every 3 seconds while the program
runs and no stop has come, so such a pause takes 3 to 9 seconds rather than a tenth of a second. It
never sends one once GDB has stopped the program or read a command: a SIGINT that reaches GDB as it
ends the session crashes it (see [When GDB crashes](#when-gdb-crashes)). Nor does it send two less
than 3 seconds apart before a stop comes, whoever asked: the extension asks again for the pause it
makes to add a breakpoint 3 seconds after the first, as qnx-mac does, and when both SIGINTs reached
GDB together, GDB gave up the program as if it had exited (in 2 of 32 sessions). A pause asked for
again while a SIGINT is on its way waits for that one, and one that comes once GDB has reported the
program stopped (the extension's second request can cross the stop) gets no SIGINT: GDB reads it. With the program above, through the
extension's adapter (two pauses, a breakpoint added while it ran, Stop; 32 sessions each), 29
sessions passed, 27 when two SIGINTs could go together, and 12 with no SIGINT sent again (15
hung at a lost pause).

In such a program `pdebug` also falls behind now and then, just after GDB's first SIGINT for a
pause (after 31 of 816 on QNX, and after none of 676 SIGINTs sent again), and GDB says
`Remote exhausted 2 retries.` (in 3 to 5 of 32 sessions through the extension's adapter). GDB may
then report the pause's stop only in its reply to the next command it reads, with no stop record;
`qnx-mac debug` passes it on as the stop record the extension waits for. Or GDB loses the program:
its registers read as nonsense, the next continue ends with `ERROR: Process N has no active
threads!`, the program doesn't run again, and the extension, which takes it for running, tries to
pause it every 3 seconds and doesn't answer Stop. No command brings it back. Stop the session; when
the adapter ends, `qnx-mac debug` ends with it and removes everything it started, as the test with
the adapter showed (no process or container left).

**Zed**: `qnx-mac editor --zed` writes `.zed/debug.json`, using Zed's GDB adapter. Replace `a.out` in
`gdb_args` with your program's path; Zed has no prompt for that. Your program's arguments go after
it in `gdb_args`, for example `["-i=dap", "$ZED_WORKTREE_ROOT/build/app", "one", "two words"]`; an
`args` list in the configuration, if you add one, is used instead. `program` there is a fixed path,
not your program: GDB's DAP interface runs `file` on it without quoting, so a path with a space can't
be given to it directly. Breakpoints, stepping, variables and the end of the session work.

Two things don't work in Zed, both limits of GDB 14.2's DAP interface with QNX's `pdebug` target:

- **Pause**: GDB's DAP interface runs the program synchronously against this target, and
  interrupting it doesn't stop the program. Set breakpoints before running.
- **The program's output** doesn't reach Zed: GDB's DAP interface drops what the target forwards,
  and sends only GDB's own messages to Zed's console. Debug from the terminal or VS Code to see it,
  or have the program write to a file and read it with `qnx-mac vm shell`.

To end a session, qnx-mac interrupts GDB, which can't read Zed's request otherwise while the program
runs. GDB then sometimes ends with status 1 or 130 rather than 0, with no message (on QNX, 5 of 19
sessions); the session has ended as asked, and nothing is left on QNX.

## Crashes and core files

When a program that `qnx-mac run` started is killed by a signal that makes QNX write a core file
(`SIGSEGV`, `SIGABRT`, `SIGBUS`, `SIGFPE`, `SIGILL`, `SIGQUIT`, `SIGTRAP`, `SIGEMT`, `SIGSYS` or
`SIGXCPU`), the run keeps that core on the Mac, with a copy of the program and its `--file` files
exactly as they ran, and says where. Only the program's own core: a child process it started that
crashes leaves its core in `/data/var/dumper` on QNX, and the run doesn't mention it. In the
persistent VM, `qnx-mac core pull` keeps it; in a one-shot run it goes with the VM.

```text
$ qnx-mac run ./app crash
qnx-mac: exit status 139 (SIGSEGV) after 0.4s
qnx-mac: core file kept as app-20261112-134043-2330641 (3.2 MB): qnx-mac core show app-20261112-134043-2330641
```

```sh
qnx-mac core show app-2026     # what crashed and where: the signal, every thread's backtrace
qnx-mac core debug app-2026    # GDB at the crash, with the binary that crashed: bt, frame 1, info locals
qnx-mac core list              # the kept cores, newest first
```

Neither `core show` nor `core debug` needs a VM: GDB runs in the container, on the Mac's copy. An id
can be shortened to any start of it that names one core, as git takes a commit, or be `latest`.
Rebuilding the program doesn't break an old core, since the store keeps the binary that crashed;
GDB shows today's sources, and says when one is newer than the binary.

| Command | What it does |
| --- | --- |
| `qnx-mac core list [--json]` | Lists the kept cores, newest first: id, time, signal, size and program. |
| `qnx-mac core show [--json] [--max-frames <n>] [--force] <id \| core file> [<program>]` | Prints the signal, the thread that got it and every thread's backtrace (50 frames each, at most 200), read from GDB/MI. A core file on the Mac, given as a path with a `/` (`./core`), needs its program; a word without one is an id. |
| `qnx-mac core debug [--interpreter mi2\|dap] [--force] <id> [<program>]` | Opens GDB on a kept core with the binary that crashed, as `qnx-mac debug --core` does, and exits with GDB's status. A program is needed only for a core pulled from QNX. |
| `qnx-mac core pull [--json] [<path on QNX>...]` | Copies cores from the persistent VM's `/data/var/dumper` (all of them by default) into the store and removes them from QNX: crashes of programs that `run` didn't start, such as one started with `vm shell`, or a child of a run's program. |
| `qnx-mac core rm [--json] <id>... \| --all` | Removes kept cores; every id is checked before any is removed. |
| `qnx-mac core export <id> <directory>` | Copies a core, its binaries and `info.json` to `<directory>/<id>`, for a bug report. |

Each exits 0, 1 for an id that names no kept core or several, or 126 when the work couldn't be done
(no container runtime, a damaged core); `core debug` exits with GDB's status.

**Where they are.** `~/.qnx-mac/cores/<id>/` (`$QNX_MAC_HOME/cores`, or `QNX_MAC_CORE_STORE` if you
set it), mode 700, outside every project, so that a core, which holds the process's memory and maybe its secrets, never ends up in a
repository by accident: `core export` copies one out when you mean to share it. Each entry has
`core`, `program/` (the copies) and `info.json` (the program's path when it ran, its arguments, the
signal, the process id, where it ran, the binary's build ID). The 20 newest cores are kept, and at
most 1 GB in all, the oldest removed first each time one is added; `QNX_MAC_CORE_KEEP` and
`QNX_MAC_CORE_MAX_MB` change that. `qnx-mac run --no-core` keeps none.

**In the persistent VM** the core is copied over SSH as soon as the program's status is known, within
the run's `--timeout`, and removed from QNX, whose `/data` is only 257 MB. **In a one-shot run**, whose
VM is thrown away, QNX sends the core over its console, gzipped and in base64: about 5 seconds for a
1 MB core, with 120 seconds of its own after the program ends, so that a program that crashes just
before its timeout still gets it. A core over 16 MB gzipped (`QNX_MAC_CORE_CONSOLE_MAX`, in
megabytes) is left behind, and the result says so: run in the persistent VM to keep it. Each line of
the core starts with a colon, so anything else printed meanwhile, such as a child of the program
still writing, stays the program's output and doesn't damage the core. The core's lines are taken
out of `~/.qnx-mac/vm/console.log` once the run is over, and that log, like the persistent VM's, can
be read only by you.

The markers around the program's status and its core are plain lines on QNX's console, with a
random token from the run's script, which the program can read (it runs as root). So a program that
prints them on purpose can make a run report a status or a crash of its choosing, or send a file as
its core. qnx-mac only checks what arrives: it keeps a file only if it is an ELF core file no
larger than the size announced and the console's limit, and only as a new entry in the store; it
never writes anywhere else, nor over another core.

**The image's dumper.** Both images restart QNX's `dumper` at boot with `-I`, which puts the process
id in a core's name (`app-2330641.core`), so that a run finds its own program's core and two crashes
never overwrite one another, and with `-H 128M`, which writes no memory into the core of a process
using more than 128 MB, rather than one that fills `/data`: such a core still has every thread's
registers and the stacks' addresses, but not the heap. The other options are read from the dumper
the image started, so a later SDP's own defaults are kept. The setting is part of the persistent
image's fingerprint: the first `vm start` after updating qnx-mac rebuilds the image.

**With `--json`**, `run`'s result has `signal_source`, `core` when a core file confirms the signal,
`status` when it is only inferred from 128 + N, `memcheck` for a crash that librcheck caught under
`--memcheck` ([A crash under --memcheck](#a-crash-under---memcheck)), `stop` for a program that a stop
signal stopped and qnx-mac ended ([Exit statuses](#exit-statuses)), null without a signal, and `core`:

```json
{"ok": false, "exit_code": 139, "signal": "SIGSEGV", "signal_source": "core", "vm": "persistent",
 "core": {"id": "app-20261112-134043-2330641", "path": "/Users/you/.qnx-mac/cores/app-20261112-134043-2330641/core",
          "bytes": 3346432, "pid": 2330641, "build_id": "14649b2af4b238a7883b98dc3ba4f841", "skipped": null}, ...}
```

`core` is null when there was no core. `skipped` says why one that QNX wrote wasn't kept
(`--no-core`, too large for the console, the store couldn't take it), with `id` and `path` null.
`core show --json` gives `id`, `core`, `program`, `binary`, `signal`, `pid`, `args`, `qnx_command`,
`build_id_match`, `faulting_thread`, `threads` (each with `id`, `name`, `frames` and `more_frames`;
each frame with `level`, `function`, `file`, `line`, `address` and `library`) and `warnings`.
`core list --json` gives `cores` (each with `id`, `created`, `program`, `signal`, `bytes`, `vm`, `pid`,
`has_binary`, `core`, `binary` and `files`), `bytes_total` and `store`. A failure is
`{"ok": false, "error": ...}`.

**The right binary.** GDB itself only warns when a program is newer than its core, and then shows a
backtrace that may be wrong. So `qnx-mac debug --core` (and `core show`, `core debug`) first reads the
build IDs in the core with the SDP's `coreinfo`, in the container, and refuses a program whose GNU
build ID isn't the one that crashed, with status 126, unless `--force`:

```text
qnx-mac: /Users/you/app (build ID 5b3306fe...) is not the binary that crashed (c781107c..., /tmp/qnx-mac-.../app on QNX): the backtrace would be wrong. Give the binary that crashed, or add --force to open the core with this one anyway
```

A program without a build ID (one that another linker made; `qnx-clang` always adds one) gives a
warning instead, as does a core that `coreinfo` can't read, its license check included. QNX's own
libraries in the core are compared with the Mac's target files too: after an SDP update they may
differ, and a warning names the ones whose frames may be wrong.

## Finding memory errors

Two tools find what a crash shows too late, or never: **QNX's heap checker, librcheck**, with
`qnx-mac run --memcheck`, for any program and with no rebuild; and **Clang's UBSan**, built in with
`-fsanitize=undefined`, for undefined behaviour. AddressSanitizer isn't available
([below](#why-there-is-no-addresssanitizer)).

### qnx-mac run --memcheck

```text
$ qnx-clang -g -O0 -fno-builtin tests/memerr.c -o memerr
$ qnx-mac run --memcheck ./memerr overflow
memerr: overflow
memerr: overflow: reached the end
qnx-mac: exit status 0 after 0.3s
qnx-mac: memcheck found 1 error
  error: in memset: pointer points to heap but not to a user writable area (a 32-byte block from malloc)
    #0 write_past at tests/memerr.c:21
    #1 main at tests/memerr.c:45
    #2 _start at /builds/workspace/QNXOS_805/build_aarch64/lib/c/startup/aarch64/crt1.S:80
```

The program runs with librcheck preloaded (`LD_PRELOAD`, set for the program alone, before any
`LD_PRELOAD` of yours), which replaces `malloc` and its family and checks the pointers given to
`free`, `realloc` and the string and memory functions, and looks for leaks when the program exits.
After the program, qnx-mac brings librcheck's report back to the Mac and names each frame's
function and source line there with LLVM's `llvm-symbolizer` (build with `-g` to get lines). It
works in a persistent VM and in a one-shot boot, in C, C++ and Rust, threads included.

**Build with `-fno-builtin`** for a memcheck run. The compiler writes a `memcpy` or `memset` of a
constant size as plain stores, even at `-O0`, and librcheck only sees calls: `memcpy(p, "...", 16)`
into a 10-byte block goes unseen without the flag and is found with it. At `-O2` more is inlined
and moved, and some overruns vanish altogether. A `report` run that finds no errors says so in a
`hint` line (and `memcheck.warning` in `--json`); qnx-mac never changes your build flags.

| It finds | It doesn't find |
| --- | --- |
| an overrun through a call to `memset`, `memcpy`, `strcpy` or another string or memory function | the same through a `memcpy` or `memset` the compiler inlined (build with `-fno-builtin`) |
| a double free, a `free` or `realloc` of a block already freed, a free of a pointer into a block | plain loads and stores: a use after free by one, or a store past a block, which is seen at best later, as an error in the `free` of the block whose header it damaged, and may never be; a store into a block's slack (40 bytes for 32 asked) never |
| a use after free through a string or memory function (`memset` into a freed block) | anything on the stack or in globals: it is a heap checker |
| `new[]` freed with `delete`, for a type with a destructor (as a free of a pointer into the block, and a leak) | `new[]` freed with `delete` for a type without one, or `new` with `free`: they all reach the same `malloc` |
| blocks nobody points to at exit (leaks), with where they were allocated given `--memcheck-stacks` | a leaked block of about 500 KB or more (600,000 bytes wasn't reported, 250,000 was); a forked child's leaks (its errors are reported) |
| a crash: the signal, with the program's line where it came ([below](#a-crash-under---memcheck)) | leaks in a program that crashed, or was killed: librcheck looks for them only at a normal exit |

So a clean run doesn't prove the program free of memory errors.

**What it costs.** librcheck checks each call against every block the program holds:
`MALLOC_CKACCESS` the pointers given to string and memory functions, `MALLOC_CKALLOC` those given
to `malloc`, `free` and `realloc`. Each call's cost grows with the number of live blocks, so a
program that holds many becomes quadratic: in QEMU, a list of 5,000, 10,000 and 20,000 nodes took
0.56, 3.2 and 16 seconds to build and free (0.01 s without librcheck); 1,000 `memset`s with 10,
2,000 and 8,000 live blocks took 0.006, 0.084 and 0.49 s. A program with few live blocks pays
less: a 6-thread C++ program using `map`, `string` and `stringstream` ran in 36 s instead of 1.5 s,
a 96×96 matrix product no slower. Give such a run a longer `--timeout`, or use
`--memcheck=leaks`, which turns both checks off and finds leaks at about the program's own speed (the
20,000-node list in 0.093 s; 10,000 nodes in 0.033 s against 2.1 s with `report`). Timing-sensitive
code may behave differently under either.

- **`--memcheck`** (or `--memcheck=report`) reports every error and leak and lets the program go
  on: for finding bugs. **`--memcheck=leaks`** looks for leaks only, with the checks of calls off:
  for a long run, a program that holds many blocks, or a leak check in CI. A bad free then goes to
  QNX's allocator, which may abort the program as it would without librcheck.
  **`--memcheck=abort`** stops the program at the first error with `SIGABRT`, and the core file it
  leaves (see [Crashes and core files](#crashes-and-core-files)) has the whole stack, librcheck's
  frames included: `qnx-mac core show` gives it. librcheck gives no stack of its own in that mode.
- **`--memcheck-stacks`** also records where each leaked block was allocated. librcheck then logs
  every allocation, which grows with the program.
- **`--memcheck-status <n>`** makes a run that found errors or leaks, and whose program exited 0, exit
  `n` (1 to 123) instead, for CI; otherwise the exit status is the program's, as always.
- Stacks are 20 frames deep (`MALLOC_EVENTBTDEPTH=20`, `MALLOC_TRACEBTDEPTH=20`; librcheck's own 5
  seldom reach the program's code from a Rust allocation or a check in `free`). The text shows 8
  frames of each; when the first frame of your own code is further in, under Rust's `std` and
  `alloc` frames, the frames before it are left out but the first two, so that it shows.
- Your own `--env MALLOC_...` settings win over qnx-mac's (`MALLOC_CKACCESS`, `MALLOC_CKALLOC`,
  `MALLOC_DUMP_LEAKS`, `MALLOC_VERBOSE`, `MALLOC_FILE`, the two depths, and `MALLOC_ACTION=1` for
  abort). Setting `MALLOC_ACTION` at all, even to 0, makes librcheck leave the stacks out, and an
  `MALLOC_FILE` of your own leaves qnx-mac nothing to report.
- librcheck's own lines on standard error (its settings at start, in every process that loads it,
  a line when it looks for leaks, and, after a crash, a line that its unwinder failed and two that it
  set the depths to 0) are taken out of the program's, by exact match; a program that prints exactly
  such a line loses it. In a one-shot run without `--json`, where standard output and error share
  QNX's console, both are filtered.
- The report comes back over the run's SSH connection in the persistent VM, at most 16 MB of it,
  and over the console in a one-shot boot, at most 1 MB; librcheck's per-allocation log is left out
  on QNX first. Beyond that, the findings are those of the part that came, and the result says so.
  In the persistent VM, a program killed at the timeout still reports the errors found until then;
  a one-shot run sends the report only after the program ends, so its timeout reports nothing. The
  report is removed from QNX either way.

#### A crash under --memcheck

librcheck catches a crash's signal itself: it records it as an error (code 15, `signal received`,
with the stack where the signal came), and its handler then ends the program with `SIGABRT`,
without looking for leaks. qnx-mac reports the program's own signal from that error, as without
`--memcheck`:

```text
$ qnx-mac run --memcheck ./memerr null
memerr: null
qnx-mac: exit status 139 (SIGSEGV, caught by librcheck, which ended the program with SIGABRT) after 0.7s
qnx-mac: memcheck found 1 error
  error: signal received (SIGSEGV)
    #0 __signalstub at /builds/workspace/QNXOS_805/build_aarch64/lib/c/1/aarch64/sigstub.S:58
    #1 main at tests/memerr.c:98
    #2 _start at /builds/workspace/QNXOS_805/build_aarch64/lib/c/startup/aarch64/crt1.S:80
qnx-mac: memcheck left out 53 errors that librcheck reported in its own unwinder or UBSan's runtime, not in the program
qnx-mac: the program got SIGSEGV, and librcheck doesn't look for leaks then
```

The signal is listed first. As its handler walks the stack, librcheck checks its own unwinder
(libunwind) too, and reports what it does with memory that isn't the heap's as errors: 53 for a
null dereference, 81 for `raise(SIGSEGV)`. UBSan's runtime gives a few the same way. An error whose
stack reaches libunwind or `libubsan.so.1` before the program's own code is left out of `errors`
and `error_count`, and counted in `internal_error_count`. The core file is the `SIGABRT`'s:
`qnx-mac core show` gives librcheck's handler on top and the program's frame where the signal came
under it.

**With `--json`**, `run`'s result has `memcheck` (null without `--memcheck`), and for a crash that
librcheck caught, `signal` is the program's (`SIGSEGV`), `exit_code` 128 + its number and
`signal_source` `memcheck`:

```json
"memcheck": {"tool": "librcheck", "mode": "report", "stacks": false,
  "errors": [{"code": 10, "message": "pointer points to heap but not to a user writable area",
    "function": "memset", "signal": null, "pid": 7913489, "thread": 1,
    "block": {"address": "0x2103a609f0", "bytes": 32, "allocated_by": "malloc"},
    "stack": [{"address": "0x354a61109c", "function": "write_past", "file": "tests/memerr.c",
               "line": 21, "library": null}]}],
  "leaks": [], "error_count": 1, "leak_count": 0, "leaked_bytes": 0, "events_omitted": 0,
  "complete": true, "truncated": false, "unparsed_events": 0, "status_applied": false, "error": null,
  "signal": null, "ended_by_signal": null, "internal_error_count": 0, "incomplete_reason": null,
  "warning": null}
```

| Field | Meaning |
| --- | --- |
| `mode` | `report`, `leaks` or `abort` |
| `errors` | At most 100, a signal first: librcheck's `code` (null for a damaged block, below) and `message`, the `function` given the bad pointer, the `signal` librcheck caught (code 15), the `pid` and `thread` on QNX, the `block` (its address, the size the program asked for, the allocator; null for a block already freed), and the `stack`, innermost first, without librcheck's frames (empty with `--memcheck=abort`). A block whose header was overwritten, which librcheck reports as a leak of no size, is an error here: `a damaged block` |
| `leaks` | At most 100: `address`, `bytes`, `allocated_by`, `pid`, and `stack` with `--memcheck-stacks` |
| `error_count`, `leak_count`, `leaked_bytes` | Of all of them, listed or not; `events_omitted` counts those beyond the 100 of each |
| `stack` frames | `address`, `function`, `file` (as compiled) and `line`, and `library` for a frame in a library of QNX's (null in the program and its `--file` files) |
| `complete` | Whether the program exited normally, so that leaks were looked for; `incomplete_reason` says why not |
| `signal`, `ended_by_signal` | The signal librcheck caught (the program's crash), and the one QNX saw instead (`SIGABRT`), or null |
| `internal_error_count` | Errors librcheck reported in its unwinder or UBSan's runtime, left out |
| `truncated` | Whether the report was larger than a run brings back, so that the counts are lower bounds |
| `status_applied` | Whether `--memcheck-status` replaced the program's 0 |
| `warning` | For a `report` run with no errors: that a `memcpy` or `memset` the compiler inlined isn't seen without `-fno-builtin` |
| `error` | Why there is nothing, or less, to report: no report came, it was cut, it was sent elsewhere |

`qnx-mac cargo test --memcheck` (and `--memcheck=leaks`) checks every test binary the same way; with
`--json`, each run has its `memcheck`, and a top-level `memcheck` adds them up ([Rust](#rust)). A
test binary with findings fails only with `--memcheck-status`.

### UBSan

`qnx-clang -fsanitize=undefined` (or any of its checks, such as `-fsanitize=signed-integer-overflow,bounds`)
builds the checks into the program. `object-size` is one of them from `-O1` (Clang leaves it out
at `-O0`); `unsigned-integer-overflow` and `float-divide-by-zero`, which aren't, are taken too, and
the checks that haven't been tried with QNX's `libubsan` are refused. Two modes:

- **Runtime mode**, the default, as qcc builds it: the program links the SDP's GCC `libubsan.so.1`,
  prints `file:line:column: runtime error: ...` on standard error at each bug, and goes on. QNX's
  image has neither that library nor the `libstdc++.so.6` it needs, so `qnx-mac run` installs both from
  the target files when the program needs them: in a one-shot image with the program, and in the
  persistent VM once, in `/data/qnx-mac/lib`, so that the 18 MB of `libstdc++.so.6` isn't copied on
  every run (a version that no run has used for 30 days is removed then). `run --json`'s `ubsan` lists the reports (at most 100 of `{file, line, column,
  message}`, or null), read only from a program or `--file` library that needs `libubsan.so.1`, so
  that another program's `runtime error:` lines aren't taken for UBSan's. With `--memcheck` too,
  what librcheck reports inside `libubsan` is left out ([above](#a-crash-under---memcheck)).
- **Trap mode**, `-fsanitize-trap=all` (or `-fsanitize-trap` alone), needs no runtime: the first bug
  stops the program with `SIGTRAP`, its core is kept, and `qnx-mac core show` names the check
  (`UBSan's check that trapped: Array index out of bounds`, and `ubsan_check` in `--json`). Clang
  gives the two shift checks one trap, so either is named `Shift out of bounds: ...`. Build with
  `-O0` for the exact line.

`-fsanitize=undefined` leaves out `function`, whose handler isn't the one GCC 12's `libubsan` has
(so a program with an indirect call wouldn't link), and `-fsanitize=function` and `vptr` are refused
(`vptr` needs libstdc++'s type information, and `qnx-clang++` programs use libc++). C++ programs
otherwise get every check. In Rust, C code built by the `cc` crate gets UBSan from
`CFLAGS_aarch64_unknown_qnx="-fsanitize=undefined -fsanitize-trap=all"`; for runtime mode, also
`RUSTFLAGS="-C link-arg=-lubsan"`, since rustc links with `-nodefaultlibs` (qcc leaves `libubsan` out
then too). Rust's own code has no UBSan; its debug builds check overflow themselves.

### Why there is no AddressSanitizer

`-fsanitize=address` (and `hwaddress`, `leak`) is refused, with this reason: the SDP's
AddressSanitizer runtime is GCC's, which puts its shadow memory where GCC's code looks for it, while
Clang's code for this target looks elsewhere, so a Clang-built program crashes in its first function
(tried: [docs/design/memcheck.md](docs/design/memcheck.md#addresssanitizer)); and Homebrew's LLVM
has no runtime for QNX. Rust's compiler refuses ASan for `aarch64-unknown-qnx` too. ThreadSanitizer
and MemorySanitizer have no runtime for QNX at all. `--memcheck` covers heap overruns through
memory functions, bad frees and leaks; nothing here covers a use after free by a plain load or
store, or a stack overrun.

## Code coverage

`qnx-mac run --coverage` tells you which lines and functions of a QNX program a run reached, with
Clang's source-based coverage: build with `-fprofile-instr-generate -fcoverage-mapping`, run with
`--coverage`, and report with `qnx-mac coverage report`, on the Mac, as text, per function, lcov,
HTML or JSON.

```text
$ qnx-clang -g -fprofile-instr-generate -fcoverage-mapping -fprofile-update=atomic main.c -o app
$ qnx-mac run --coverage ./app 2 3
total 5
qnx-mac: exit status 0 after 0.2s
qnx-mac: coverage: 81.25% of 16 lines, 2 of 2 functions; qnx-mac coverage report /Users/you/app/qnx-coverage for the details
$ qnx-mac coverage report --uncovered      # the lines never run: here, a negative argument's branch
/Users/you/app/main.c:7-9
$ qnx-mac coverage report --format html    # qnx-coverage/html/index.html
```

- **Building.** A link with `-fprofile-instr-generate` gets compiler-rt's profile runtime, which
  `qnx-clang` builds for QNX the first time (below), and each module (the program, each shared
  library) its own copy, writing its own profile. Pass the flags at the link too, as CMake does.
  `-fprofile-update=atomic` makes the counters of threads exact: plain counters race, and four threads
  on QEMU's two CPUs lost up to 43% of their counts (a line that ran still shows as run). gcov-style
  coverage (`--coverage`, `-fprofile-arcs`, `-ftest-coverage`) is refused, with the flags to use
  instead: it needs notes files beside the objects, gives only `.gcov` text and keeps nothing after a
  crash.
- **Running.** `--coverage[=<dir>]` gives the program `LLVM_PROFILE_FILE` in a directory of the run's
  own on QNX (`%m`: one profile per module, the processes of each merged under a file lock), and once
  the program has ended, however it ended, brings the profiles back and removes them from QNX: over
  the console in a one-shot run, at most 16 MB gzipped (`QNX_MAC_COVERAGE_CONSOLE_MAX`), about 90
  seconds' worth; over SSH in the persistent VM, at most 256 MB gzipped, at about 0.4 MB a second
  (QNX's `base64`), so the most takes about 11 minutes. The copy goes on as long as data keeps
  coming (it ends after 60 seconds with nothing new, `QNX_MAC_COVERAGE_SSH_IDLE`, or an hour), files
  of at most 1 MB first; if it stops, the files that came whole are kept, and the run says the rest
  were lost. A real profile is mostly zeros, which gzip shrinks to a small part of its size. They
  go into `<dir>` (default `./qnx-coverage`, or `QNX_MAC_COVERAGE`: set, it turns `--coverage` on
  for every `qnx-mac run` that inherits it, which is what CMake's `ctest` preset wants and a shell
  that exported it may not; the MCP server removes it), never overwriting one, with a
  copy of each binary under its build ID (`binaries/<build ID>/<name>`), so that two programs of one
  name from two directories (`ctest`'s) are both kept. The profiles of each program's latest build
  are merged into `coverage.profdata`, so the runs of a build accumulate, as `ctest` and `cargo test`
  need. A program is its file's real path (run through a link, it is the same program): rebuilt, its
  earlier build's profiles are kept but left out of the counts, never added to the new build's, and
  the run and the report say how many. So are the profiles of a program whose file has changed since
  it last ran, until it runs again: rebuilt and not run (`make` rebuilt three tests and `ctest -R`
  ran one: "`<path>` was rebuilt since it last ran: run it again"), or older than one of its sources
  (after an edit of a library, `cargo test --lib` rebuilds only the unit tests: "`<path>` is older
  than its source `<file>`: build it and run it again"). A program whose file is gone keeps its last
  build's counts. A profile knows its build only by the build ID, which `qnx-clang` always links in:
  a program linked with `-Wl,--build-id=none` can't be told from its earlier builds, so their counts
  add up, and the run that replaces one says so (and that the earlier build's copy was replaced).
  `qnx-mac coverage clean` removes every profile and `coverage.profdata`, to start over; the copies
  of each program's latest build stay. Functions of one name and the same
  structure in two programs (two tests' `main`, say) share one count in the report: LLVM's profiles
  know a function by its name and structure. A profile that Homebrew's `llvm-profdata` can't read (written by another
  LLVM's runtime, or damaged) is left out, and the run and the report say which and why; a run whose
  own profile is one of them isn't `complete`. The exit status stays the program's; a program not built with coverage is
  said, and runs as usual. Your own `--env LLVM_PROFILE_FILE` wins: a file name alone (`%p.profraw`)
  goes in the run's directory; a path elsewhere stays on QNX, and the result says so. Such a name
  comes back only if it holds letters, digits and `. _ % + -`, doesn't start with a dot and is at most
  255 bytes once `%m` and `%p` are filled in (and has no `%t`); another is refused before the run.
  A process the program left running (one that called `setsid()`) can print markers of its own as the
  profiles come back: they carry a secret of the collection's, so the run tells them apart, leaves
  its profiles out and says why. The limit: programs run as root on QNX, and a root process can read
  that secret in the collecting shell's memory (`/proc/<pid>/as`), so a program written to forge its
  own counts can. Coverage is as trustworthy as the program under test; nothing else is at stake (a
  forged profile is checked like any other, and goes only into the coverage directory).
- **What is lost.** The runtime writes the profile when the program exits. A crash, `abort()`,
  `_exit()`, a kill or a timeout leaves nothing, and the run says so. **Continuous mode** keeps the
  counters in the profile file itself: build with `-fprofile-continuous` too and run with
  `--coverage-continuous`, and a crash, a kill or a timeout in the persistent VM keeps the counts (a
  one-shot run's profiles come back only after the program ends, and a timeout ends QEMU). A binary
  built without `-fprofile-continuous` runs in plain mode instead, with a warning: QNX's runtime
  would write nothing at all. A program that never returns from `main` (a resource manager) can also
  call `__llvm_profile_write_file()` itself, on a request it handles, not from a signal handler.
- **`fork()`.** The child inherits the counters and writes them again at its exit, so the lines that
  ran before the fork count once per process (every line that ran still shows as run). In continuous
  mode nothing counts twice, but the parent's lines after the fork show as not run.
- **Reports.** `qnx-mac coverage report [<dir>]` runs Homebrew's `llvm-cov` on the directory's
  merged profile and binaries: `--format text` (the default: per file), `functions`, `lcov`, `html`
  (into `<dir>/html`) or `json` (the summary, and per file its summary, its uncovered line ranges and
  its functions' counts); `--uncovered` lists the lines never run; `--output <path>`, `--object
  <file>` (another binary), `--ignore <regex>`. The SDP's headers and Rust's standard library are
  left out unless `--all-files`. A profile whose binary isn't in `binaries/` (removed by hand) makes
  the report fail with 1, naming the binary and its build ID; `--object` gives it.

**Rust.** `qnx-mac cargo --coverage test` builds the workspace's own crates with `-C
instrument-coverage` (the standard library can't be, and dependencies aren't yours), Rust's profile
runtime crate `profiler_builtins` with the same compiler-rt archive, and runs each test binary with
`--coverage`, into `./qnx-coverage` of the project: `qnx-mac coverage report` then covers every test
binary together, and `--json`'s `coverage` sums them up (its `warning` holds what each run said of
itself, after the test binary's name, then what the directory's summary says, once: each run's own
`coverage.warning` in `runs` leaves the directory's out). A profile's format changes with LLVM's
major version and Homebrew's `llvm-cov` reads only its own, so a toolchain whose LLVM has another
major version is refused, naming the installed ones that would do (`rustc -vV` says a toolchain's).
Building `profiler_builtins` the first time makes cargo fetch the `cc` crate for its build script.

**CMake.** Projects from `qnx-mac new` have a `qnx-coverage` preset: `cmake --preset qnx-coverage`,
`cmake --build --preset qnx-coverage` (in `build-coverage/`, with `-fprofile-update=atomic`), `ctest
--preset qnx-coverage` (each test's profiles into `build-coverage/coverage`, through
`QNX_MAC_COVERAGE`), then `qnx-mac coverage report build-coverage/coverage`.

**The runtime.** Homebrew's LLVM ships compiler-rt's profile runtime for macOS only, and the SDP
none for Clang. qnx-mac builds it in a few seconds, with `qnx-clang` and no CMake, from the
llvm-project sources at the tag of Homebrew's Clang (`llvmorg-23.1.5`), so that its profiles are in
the format Homebrew's `llvm-profdata` reads, with three small changes for QNX
([share/qnx-mac/coverage/qnx-profile-runtime.patch](share/qnx-mac/coverage/qnx-profile-runtime.patch);
a tag that already has them is built as it is). It does so at the first link that needs it, or with
`qnx-mac coverage runtime`, into `~/.qnx-mac/coverage/runtime/<version>` with compiler-rt's license,
and again after `brew upgrade llvm`. The first build fetches a sparse, shallow clone of about 30 MB
from GitHub, once per LLVM version; `QNX_MAC_COVERAGE_SOURCES` names a checkout to use instead (of
that tag, or of another commit whose raw profile format is the one Homebrew's LLVM reads, with a
warning), and a runtime built from it stays current once the variable is unset, offline too;
`QNX_MAC_COVERAGE_RUNTIME` names an archive built some other way. The runtime is compiled against the SDP's
headers, so it stays on your Mac, like the target files; profiles hold counts, build IDs and function
names, and stay in your coverage directory.

`run --json`'s `coverage` (null without `--coverage`):

| Field | Meaning |
| --- | --- |
| `dir` | The coverage directory |
| `profiles` | This run's profiles, one per module |
| `profdata` | Every profile in the directory, merged; null when there is none |
| `continuous` | Whether the program ran in continuous mode |
| `complete` | Whether this run's counts are whole: false after a crash or a timeout without continuous mode, when a profile couldn't come back, or when there is none |
| `error` | Why there is no profile: a program not built with coverage, a crash in plain mode, `_exit()` |
| `warning` | What else to know: a profile left out (one that can't be read, and why; one of an earlier build of a program, or of a program rebuilt or older than its sources since it ran), a binary missing from `binaries/`, plain mode instead of continuous |
| `summary` | `lines`, `functions`, `regions` and `branches` over every profile in the directory, each `{count, covered, percent}`; null when there is none |

## Tracing

`qnx-mac trace` runs a program in the persistent VM while QNX's `tracelogger` records kernel events,
and writes a trace you open in [ui.perfetto.dev](https://ui.perfetto.dev) or `chrome://tracing`: each
thread's states over time (`RUNNING`, `READY`, `MUTEX`, `SEND`, `REPLY`, `RECEIVE`, ...) with its
priority, which thread each CPU ran, arrows from each message to its receiver and from the reply
back (a message sent just as the recording stopped, whose receive isn't in the trace, has its send
but no arrow), pulses, signals, interrupts, kernel calls, and the program's own events.

```text
$ qnx-mac vm start
$ qnx-mac trace ./app
qnx-mac: recording a trace of app
...the program's output...
qnx-mac: decoding the trace (926 KB)
qnx-mac: converting the trace
qnx-mac: exit status 0 after 0.7s
qnx-mac: trace of 8578 events (0.5s, 2 CPUs) in app-trace.json: open it in https://ui.perfetto.dev
qnx-mac: QEMU emulates the CPU: the trace shows order and priorities, not real-time durations
```

**Opening it.** Go to [ui.perfetto.dev](https://ui.perfetto.dev), choose **Open trace file** in the
menu on the left (or drag the file onto the page) and pick `app-trace.json`. The file is read in your
browser and isn't uploaded. Each QNX process is a group of tracks, the program's first, one track per
thread named as the thread named itself (`pthread_setname_np`); a **CPUs** group shows which thread
ran on each CPU. Perfetto puts the process id after a process's name, and a number after a thread's:
its thread id, except for thread 1, which Perfetto numbers with the process id, and a thread that got
the id of one that had ended; those say `(tid N)` in their name. A short process named **exec of**
your program is QNX's loader for the program's `exec`, which QNX doesn't name. Click a slice to see
its arguments: its `priority`, and `cpu`, the CPU that logged the change of state (the one the thread
runs on for a `RUNNING` slice; for another state, the CPU that blocked or woke it). `W`/`S` zoom,
`A`/`D` pan. A slice named `MUTEX 30` is a thread of priority 30 blocked on a mutex; a thread whose
`RUNNING` slices change priority, from `RUNNING 10` to `RUNNING 30`, inherited a higher priority,
through a mutex or a message. A new thread first runs at its creator's priority, until it sets its
own: `low-10` created by a thread of priority 40 has a `RUNNING 40` slice before its `RUNNING 10`
ones, which isn't inheritance.

**What the times mean.** QEMU emulates the CPU, so a trace in the VM shows the order of events and what
caused what: which thread ran, blocked or waited, on which CPU, at which priority, priority
inheritance and inversion, which messages and pulses went where. It doesn't show real-time
behaviour: a duration in the trace says nothing about the same code on your board, nor about
interrupt latency or jitter. Use it to understand scheduling and blocking, not to measure.

**Your own events.** `trace_logf(code, "format", ...)` and `trace_logi(code, a, b)` from
`<sys/trace.h>` (codes 0 to 1023) add instants to the trace, named `user <code>: <text>`; they cost
nothing when nobody is tracing.

| Option | What it does |
| --- | --- |
| `-o, --output <file>` | The trace to write, replaced if it exists (default `<program>-trace.json`, or `qnx-trace.json`, in the current directory). |
| `--seconds <s>` | Stop recording after that long (0.1 to 3600), even if the program still runs. Without a program, record the whole system for that long. |
| `--max-mb <n>` | Stop recording after about that many megabytes of raw trace (1 to 512, default 64), which QNX holds in RAM; the trace is then the run's first part. A busy program writes several megabytes a second, a mostly idle one about a hundred kilobytes. The JSON trace is 3 to 4 times the raw trace's size: up to about 250 MB at the default, 2 GB at 512. |
| `--ring` | Keep only the last `--max-mb` instead (at most 384: the ring is kernel memory, and QNX can't allocate a larger one in the VM's 1 GB), written when the program ends: a flight recorder for a long run whose end matters. |
| `--fast` | Smaller events: no priorities, no kernel call arguments. |
| `--no-kernel-calls`, `--no-interrupts` | Leave those out: kernel calls are about a third of a trace. |
| `--kev <file>` | Also keep the raw `.kev` file, which QNX's System Profiler (Momentics) opens. |
| `--file`, `--env`, `--timeout`, `--json`, `--max-output`, `--no-core` | As for `run`. |

`trace` exits with the program's status, or with `run`'s 124, 125, 126, 129, 130, 141 and 143. A
**timeout** tells `tracelogger` to stop, kills the program, and still writes the trace: a hung
program's trace ends with its threads where they were stuck (`MUTEX`, `REPLY`, ...). As for `run` in
the persistent VM, the timeout counts from the deploy's start, so the trace covers a little less than
`--timeout`, and seconds less when the Mac is busy (copying the program took 0.4 s on an idle Mac and
2.4 s with every CPU busy). Ctrl-C kills
both at once and writes nothing. Everything that could keep the trace from being made is checked before the program
starts, with status 126: the persistent VM must be running (`qnx-mac vm start`; one-shot runs don't
trace), the container runtime too (the SDP's `traceprinter` decodes the trace in it), and only one
trace can be recorded at a time, so a second `qnx-mac trace`, or a `tracelogger` you started in `vm
shell`, is refused. If the program ran but its trace couldn't be decoded, the status is 126 and the
raw `.kev` file is kept next to the output. The trace is written in QNX's `/dev/shmem`, which is RAM,
and removed from QNX however the run ends.

**With `--json`**, `run`'s result gets a `trace` object, the summary a coding agent reads instead of a
viewer:

```json
{"ok": true, "exit_code": 0, "vm": "persistent", "stdout": "...", ...,
 "trace": {"path": "/Users/you/app/app-trace.json", "kev_path": null, "events": 8877, "seconds": 0.445,
   "cpus": 2, "cycles_per_second": 62500000, "bytes_kev": 349193, "truncated": false,
   "truncated_by": null, "tracelogger_error": null, "mode": "wide",
   "kernel_calls": true, "interrupts": true, "timing": "emulated", "unparsed_lines": 0,
   "bytes_json": 963424, "warning": null,
   "process": {"pid": 2678811, "name": "app", "messages_sent": 108, "pulses_received": 33,
     "threads": [{"tid": 4, "name": "high-30", "priorities": [30],
                  "seconds": {"RUNNING": 0.0003, "READY": 0.0005, "MUTEX": 0.1377, "NANOSLEEP": 0.0523},
                  "longest_blocked": {"state": "MUTEX", "seconds": 0.1377}}, ...]},
   "user_events": [{"seconds": 0.0001, "pid": 2678811, "tid": 1, "code": 0, "text": "app: start", "values": [...]}],
   "user_events_omitted": 0, "error": null}}
```

`threads` has one entry per thread, in thread id order: QNX gives a thread id to a new thread once its
thread has ended, so a program that creates and joins threads one after another has several entries
with the same `tid`, each with its own name and times, and the trace shows each on a track of its
own. `seconds` per state is time in QEMU's emulated clock; `longest_blocked` is the longest single stretch
in a state other than `RUNNING` (a `READY` one means the thread could run but higher priorities held
the CPUs). `priorities` includes inherited ones, and the creator's priority, at which a new thread
starts until it sets its own. `messages_sent` counts every message the process
sent, the C library's to QNX's servers included. `user_events` keeps the first 200, each with its
`text` when it holds one and its words as `values` (`trace_logi`'s two numbers; QNX's tools can't
always tell a short string from numbers, so both are given). `text` is rebuilt from the words as
UTF-8, so quotes, accents, tabs and newlines come through as the program logged them. `truncated`
says the recording was cut, and `truncated_by` why. A recording that tracelogger stopped by itself
is one whose trace lacks the program's end (its `PROCDESTROY`; qnx-mac stops tracelogger only after
the program has ended, and QNX can still list a tracelogger that has stopped as running, for
seconds): `max_mb`, `seconds` (the end is missing, in a ring too), `memory` (QNX's `/dev/shmem`,
which is RAM, filled up first: `tracelogger` stops without an error then, so qnx-mac tells it from
`--max-mb` by the file's size), `tracelogger` (it failed; `tracelogger_error` has its message), or
`ring` (the ring lost the program's start). After a timeout, qnx-mac stops tracelogger before the
program, so the program's end is never in the trace; it is still cut by `max_mb` when the file
reached `--max-mb`, and by `seconds` when the trace lasted about `--seconds` (at most half a second
less) and at least a second less than the program had (the timeout less `deploy_seconds`; a trace
that tracelogger recorded to the timeout lasts that long or a little longer). Any other timeout's
trace is `truncated: false`: it covers the program until the timeout, unless QNX's `/dev/shmem`
filled up first, which a timeout leaves unsaid. Without a program, `process` is
null and `processes` lists the ten busiest processes, each with `running_seconds`. `trace` is null
when no trace was made (refused, interrupted); when the program ran but the trace failed,
`trace.error` says why and `kev_path` names the raw file. `unparsed_lines` counts lines of
`traceprinter`'s output that qnx-mac didn't understand and left out. `bytes_json` is the trace file's
size; above about 500 MB, `warning` says that Perfetto may be slow to open it, or fail (Perfetto in a
browser has a few gigabytes of memory at most; how large a JSON trace it opens wasn't tested), and the
text output prints it. `--seconds`, a lower `--max-mb` or `--fast` give a smaller trace.

**How it works.** `tracelogger` records wide events (`-w`) into `/dev/shmem` with `-c -S <max-mb>M`, or
`-r` with a ring of the kernel's buffers (`-k`) for `--ring`, and `-s` for `--seconds`; qnx-mac waits
for the file's header before it starts the program, so its first events are in the trace, and stops
`tracelogger` with `SIGINT` when the program ends. The `.kev` file is copied back over SSH,
`traceprinter -n` decodes it in the container, and `libexec/qnx-mac/trace-json.pl` converts that
into the Chrome Trace Event Format and writes the summary. qnx-mac never reads the `.kev` format
itself.

## The system log

Drivers, resource managers and system services on QNX (`io-sock`, `devb-virtio`, `devc-*`,
`random`), and programs that call `slog2f()` or `syslog()`, report through **slog2**, QNX's system
log, not on a program's standard error. A resource manager that fails to register, or a driver that
rejects a device, says why only there. `qnx-mac log` reads it from the persistent VM, over the VM's
SSH, with a small reader of qnx-mac's own built on QNX's `libslog2parse` (`qnx-mac-slog`: qnx-mac
builds it with `qnx-clang` the first time, and installs it in the VM once):

```text
$ qnx-mac vm start
$ qnx-mac log --severity warning --lines 3
2026-11-15 15:13:58.321 devc-pty[135178] devc_pty/slog WARNING io-char: Invalid option
2026-11-15 15:34:29.592 log-probe[4251665] logprobe/main ERROR code 101: R1 error: level 2
2026-11-15 15:34:29.597 [4255771] logprobe_child/main ERROR code 7: child R1: pid 4255771
```

Each line is the time on the Mac's clock, the process (its name while it runs, else only its pid),
the buffer set and buffer it wrote to, the severity, the code the program gave (when not 0), and the
message, whose further lines are indented. Each entry is one packet of the log as slogger2 keeps
it, with its process id and names: a program can't write a message whose second line passes for an
entry of another process, as it can in `slog2info`'s text, and a message's empty lines and final
newline are kept. The log is data from QNX: control characters come out as
`\x1b`, `\t`, `\r` and the like, bytes that aren't UTF-8 as `\xNN`, and a backslash as `\\`, so
nothing in it can drive your terminal, and a message that holds the text `\x1b` reads as `\\x1b`.
A newline in a buffer set's or a buffer's name (slogger2 keeps them) comes out as `\n`, so each entry
starts a line of its own and only a message continues on further lines.

| Option | What it does |
| --- | --- |
| `--program <name>` | A running process with this name, or a buffer set named after the program, as `syslog()` and most code name theirs: an exited program leaves only that. The set's name is matched as given and as slogger2 stores it, with `-` and `+` as `_` and a first character that isn't a letter or `_` as `_` (`log-probe` writes to `log_probe`, `9prog` to `_prog`). Repeatable. |
| `--buffer-set <name>` | Buffer sets with this name: `io_sock`, `devb_virtio`, or what a program gave `slog2_register()`. Repeatable. |
| `--pid <pid>` | That process. Repeatable. |
| `--severity <level>` | That severity and more severe: `critical`, `error`, `warning`, `notice`, `info`, `debug1`, `debug2` (or 0 to 7). |
| `-n`, `--lines <n>\|all` | The last n matching entries (default 100, 10 with `--follow`). |
| `-f`, `--follow` | Then print new entries as they come, until Ctrl-C (exit 130); nothing is left running on QNX. If the VM stops, the connection is lost, or slogger2 restarts (which wipes the log), it says which and exits 1. |
| `--wait <s>` | Then wait up to s seconds for new entries, ending half a second after the first ones come: for a script that starts a server and waits for its line. Ctrl-C (or SIGTERM, SIGHUP) ends it with 130 (143, 129) and what came so far; with `--json`, `ok` false and `error` `interrupted`. |
| `--json` | One result: `entries` (`time` in UTC, `epoch_ms`, `pid`, `tid`, `process`, `buffer_set`, `buffer`, `severity`, `severity_level`, `code`, `message`), `matched`, `omitted`, `warnings`, `error`; with `--wait`, `new_entries`; with `--follow`, one entry per line. `--max-output <bytes>` keeps the newest entries whose messages fit. |

`qnx-mac log` exits 0 when it read the log, matching entries or not, 1 when it couldn't (no VM, SSH,
the reader failing or impossible to build or install), 2 for a usage error, and 130, 143 or 129 when
SIGINT, SIGTERM or SIGHUP ended it (the way a `--follow` ends; a `--wait` cut short too); each error
says what to do.

**A run's own entries.** `qnx-mac run --log` adds, after the exit status (and as `--json`'s `log`),
what the program and its children wrote to the system log during the run, in a persistent VM or a
one-shot boot:

```text
$ qnx-mac run --log ./resmgr
resmgr: can't attach /dev/sample
qnx-mac: exit status 1 after 0.3s
qnx-mac: 1 system log entry from the program and its children (slog2):
2026-11-15 15:40:02.118 resmgr[602117] resmgr/slog ERROR <11>Nov 15 20:40:02 resmgr: resmgr_attach: Permission denied
```

The run's script notes slogger2's buffer sets and the running processes before the program starts,
and reads the new sets once it ends, before its process group is killed, so the entries are those
of the program and of every process that started during the run: its children, whether they have
exited, still run in its process group, or became daemons (`setsid()`, `procmgr_daemon()`), named
while they run. A process that was already running, such as `io-sock`, isn't counted, even with a
new buffer set. In a persistent VM where other runs start programs at the same time, one of theirs
that logged meanwhile counts too: QNX keeps no record of an exited process's parent. A one-shot run
and a persistent VM give the same entries.

A run brings back at most 1 MB of the reader's text over the console in a one-shot run (about 2,000
entries of 200 bytes), and 16 MB over SSH in the persistent VM. Beyond that, the first entries
within the limit come back whole, and a line (`--json`: the log's `size_omitted`) says how many more
were left out.

The program's status, `--timeout` and `run_seconds` end when the program does: the capture comes
after, with a time of its own, 30 seconds on QNX (`QNX_MAC_LOG_CAPTURE_SECONDS`, a whole number of
seconds from 1 to 3600, gives it longer or shorter; any other value falls back to 30, with a warning
on standard error). A capture that runs out of time leaves the run without its log, says why in
`log.error` (and on standard error), and never changes the exit status.

**How long QNX keeps it.** slog2 lives in RAM. A running process's buffers are rings that keep its
latest entries; an exited process's stay until 16 more buffer sets of exited processes have come
after them (most processes have one set), then go.
`run --log` reads them before that, in the run's own connection. qnx-mac's own SSH connections no
longer count toward the 16: the persistent VM's `sshd` writes its log to `/dev/null` (each connection
used to leave four buffer sets), so its logins aren't in the system log. The design, with what
`slog2info` and `libslog2parse` do on QNX 8.0, is in [docs/design/log.md](docs/design/log.md).

## Coding agents

`doctor`, `build` and `run` take `--json` and print one result object, as do `trace`, `log`, `vm`,
`core`, `coverage`, `cargo`, `new` and `skill`, so a coding agent can build a program, run it on QNX,
read the result and fix its code in a loop.
[skills/qnx-mac](skills/qnx-mac) is an [Agent Skill](https://agentskills.io) that teaches an agent
that loop: [SKILL.md](skills/qnx-mac/SKILL.md) has the JSON fields, the exit statuses, what the QNX
virtual machine provides, and what it must leave to you, such as `qnx-mac setup` and your myQNX
login; the agent reads the reference in [references/](skills/qnx-mac/references) for a feature (Rust,
debugging and core files, the heap checker and UBSan, code coverage, traces, the system log, port
forwards, serial devices, CMake and templates, editors, MCP) only when a task needs it.

Agents working in this repository find the skill by themselves: Claude Code through
`.claude/skills/` and Codex through `.agents/skills/`, which both link to `skills/qnx-mac`. To use
it in your own projects, give each agent the skill in the one way it reads it:

| Agent | How it gets the skill |
| --- | --- |
| Claude Code with [the MCP server](#the-mcp-server) (2.1.331 or later) | From the server, listed as `qnx-mac:qnx-mac`: nothing more to install. Claude Code doesn't load a server's skills in `claude -p` or cloud sessions; for those, `qnx-mac skill install --claude` too |
| Claude Code without the server | `qnx-mac skill install --claude` |
| Codex | `qnx-mac skill install --codex`: Codex 0.174.0 doesn't load skills from MCP servers |
| Claude Desktop, claude.ai | The zip: `qnx-mac skill install --zip <file>`, uploaded (below) |

With both the server and the link, Claude Code lists the skill twice, `qnx-mac` and
`qnx-mac:qnx-mac` (it may not hide either), and `qnx-mac skill status` says so:
`qnx-mac skill uninstall --claude` keeps the server's.

```sh
qnx-mac skill install                 # Claude Code and Codex: links in ~/.claude/skills and ~/.agents/skills
qnx-mac skill install --claude        # only Claude Code (--codex, or --agents: only Codex and other Agent Skills tools)
qnx-mac skill install --zip ~/Downloads   # ~/Downloads/qnx-mac.zip, to upload in Claude Desktop or claude.ai
qnx-mac skill status                  # what is installed where, and whether Claude Code gets it from the MCP server
qnx-mac skill uninstall               # removes the links that lead to this qnx-mac's skill
```

`install` links `~/.claude/skills/qnx-mac` and `~/.agents/skills/qnx-mac` (the user skills folder that
Codex reads, as do other tools that follow the Agent Skills layout) to this checkout's
`skills/qnx-mac`, or Homebrew's `$(brew --prefix)/opt/qnx-mac/share/qnx-mac/skills/qnx-mac`, creating
the skills folders if needed, so the skill follows qnx-mac as you update it. Running it again changes nothing. It never replaces a directory or file named `qnx-mac`
in a skills folder, which may be another skill, and replaces a link that leads elsewhere (another
checkout, or one that moved) only with `--force`; it says what it found and goes on with the other
target, then exits 1. `uninstall` removes only links that lead to this checkout's skill. `--json`
prints one result: `ok`, and per target its `path`, `state` (`linked`, `absent`, `other`, `broken`,
`not_a_link`, or `unknown` for a path it can't look at, such as a skills folder it may not read; that
target's `ok` is false and the command exits 1), `changed`, `link_target`, `previous` and `error`.
`status` adds `mcp_server` to the Claude Code target: null, or the qnx-mac MCP server entry in
Claude Code's configuration that serves the skill and that Claude Code uses when started in the
current directory (`scope` `user`, `local` or `project`, `config`, the file, and `command`), with a
`note` when the link is installed too; and `mcp_servers_unused`, the entries that serve the skill
but that Claude Code won't use there, each with its `reason`: an entry of the same name in a higher
scope (local, then project, then user; a `.mcp.json` entry only once approved), the server turned
off for the project in `/mcp`, or a `.mcp.json` server rejected by `disabledMcpjsonServers` or not
approved yet. Run it in the folder where you start `claude`, a subfolder of a project included: it
looks where Claude Code 2.1.345 does, for local servers under the main checkout's top in a git
repository and for `.mcp.json` in the folder and every parent. It reads `~/.claude.json` (only its
`mcpServers` and the entries of the projects it needs, quickly even when the file is tens of MB),
`.mcp.json` and the settings files, never managed settings, and never runs `claude`.

Claude Desktop and claude.ai don't read a skills folder: upload the zip in **Plugins → Add → Upload
plugin**, which takes a skill's zip too and adds it as a plugin holding the skill (Claude Desktop
19.9903.1, tested on 2026-12-11; older versions, and claude.ai until it changes the same way, have it
under **Customize → Skills**, **+**, **Create skill**, **Upload a skill**; skills need code execution
turned on). It holds the `qnx-mac` folder at its top, as the upload asks, with only the skill's own
files (`SKILL.md` and `references/*.md`; a symbolic link in the skill's folder is refused). Its
`SKILL.md` carries a description of at most 200 characters, as Claude's upload asks, from
`share/qnx-mac/skill-zip-description.txt`; the links keep the full one. The zip is a copy: it doesn't
follow the checkout, so write and upload it again after you update qnx-mac (`--zip` replaces a zip
of this skill that holds the same files, and any other file, an older qnx-mac's zip with other
references included, only with `--force`). Claude runs an uploaded skill in its own sandbox, not on
your Mac. In Claude Desktop it builds and runs QNX programs through [the MCP server](#the-mcp-server)
(`qnx-mac mcp install --client claude-desktop --root <your project>`), whose tools the skill
describes. claude.ai in a browser can't reach an MCP server on your Mac, so there the skill can
explain qnx-mac and write code, but not build or run it. The design is in
[docs/design/skill-install.md](docs/design/skill-install.md).

For agents that change qnx-mac itself, [AGENTS.md](AGENTS.md) has the project's rules and checks.
Claude Code reads it through [CLAUDE.md](CLAUDE.md), which imports it.

### The MCP server

For clients that speak the [Model Context Protocol](https://modelcontextprotocol.io) rather than run
shell commands, `qnx-mac mcp` serves qnx-mac's commands as MCP tools: `qnx_doctor`, `qnx_status`,
`qnx_vm_start`, `qnx_vm_stop`, `qnx_vm_processes`, `qnx_build`, `qnx_run`, `qnx_job_wait`,
`qnx_job_cancel`, Rust with `qnx_cargo_build` and `qnx_cargo_test`, and debugging with GDB across tool calls: `qnx_debug_start`, `qnx_debug_wait`,
`qnx_debug_resume`, `qnx_debug_interrupt`, `qnx_debug_breakpoint`, `qnx_debug_stack`,
`qnx_debug_variables`, `qnx_debug_evaluate`, `qnx_debug_memory` and `qnx_debug_stop`, and crashes'
core files with `qnx_core_list`, `qnx_core_show` and `qnx_core_delete` (`qnx_debug_start` opens one
with `core_id`; see [Crashes and core files](#crashes-and-core-files)), and kernel event traces with
`qnx_trace`, which returns the summary and writes the file you open in Perfetto, and
`qnx_trace_query`, which reads a thread's or a time window's slices from it (see
[Tracing](#tracing)), and port forwards with `qnx_vm_forward_add`, `qnx_vm_forward_list` and
`qnx_vm_forward_remove`, always on the Mac's `127.0.0.1` (see
[Reaching a QNX program from the Mac](#reaching-a-qnx-program-from-the-mac)), and QNX's system log
with `qnx_log`, read-only, which waits for new entries with `wait_seconds` but has no follow mode,
while `qnx_run`'s `log` returns a run's own entries, at most the 50 newest (see
[The system log](#the-system-log)). `qnx_run` and
`qnx_cargo_test` take `memcheck` (`report`, `leaks` or `abort`), `memcheck_stacks` and `memcheck_status`, and
return `memcheck` and `ubsan` (see [Finding memory errors](#finding-memory-errors)); the server lists
at most 16 of `memcheck`'s errors and leaks, 8 frames each, and says what it left out. They also
take `coverage` (`qnx_run` with `coverage_dir` and `coverage_continuous` too) and return `coverage`,
and `qnx_coverage_report` lists a coverage directory's summary and the 16 files with the most lines
never run, with their uncovered ranges and the functions that never ran (see
[Code coverage](#code-coverage)), and new projects with `qnx_project_templates` and
`qnx_project_new`, as `qnx-mac new` writes them (see [Starting a project](#starting-a-project)).
Those are the 33 tools listed by default. Ten more are listed only if you turn them on:
`qnx_vm_shell` (`--allow-vm-shell`) runs commands as root on QNX,
`qnx_debug_console` (`--allow-gdb-console`) runs any GDB command, and the eight serial tools
(`--allow-serial`), which reach the boards plugged into your Mac: `qnx_serial_list`,
`qnx_serial_attach`, `qnx_serial_detach`, `qnx_serial_reset`, `qnx_serial_record`,
`qnx_serial_info`, `qnx_serial_replay` and `qnx_serial_step` (see [Serial devices](#serial-devices)).

```sh
qnx-mac mcp install --client claude-code     # or codex, claude-desktop, vscode, zed
```

The server also serves [the skill](#coding-agents) from qnx-mac's `skills/qnx-mac` (Homebrew's
`share/qnx-mac/skills/qnx-mac`), as MCP
resources (`skill://qnx-mac/SKILL.md` and its references) through MCP's skills extension, and its
instructions point to it. Claude Code 2.1.331 and later (a public beta) lists it as
`qnx-mac:qnx-mac` in interactive sessions; other clients don't load skills from servers yet, so
[Coding agents](#coding-agents) says how each one gets it. Without the folder, the server serves its
tools alone and its log says why.

Homebrew's qnx-mac comes with the server built. In a checkout, `install` builds it the first time
(`qnx-mac mcp build`, about a minute). Then it writes the client's configuration: an entry named
`qnx-mac` that runs this checkout's `bin/qnx-mac mcp serve` (Homebrew's
`$(brew --prefix)/opt/qnx-mac/bin/qnx-mac`, which outlives upgrades)
with a `PATH` that has docker, QEMU and ssh, which apps started from the Dock don't. `--root <dir>`
names the directories its tools may read programs from and build into (default: the current
directory, if it is a project); paths outside them, and in your home directory's dot-directories
and `~/Library`, are refused. `--scope project` writes the project's configuration instead,
`--print` shows what would be written, and `--force` replaces an entry named `qnx-mac` that
something else wrote. `qnx-mac uninstall` removes the entry again (through `qnx-mac-mcp uninstall
--client <name>`), only where `install` wrote it. Its design, every tool and what was tested are in
[docs/mcp.md](docs/mcp.md).

`serve` and `install` take the server's limits too, which `install` writes into the entry:
`--max-sessions <n>` (debug sessions at once, default 2, at most 4), `--max-runs <n>` (runs in the
persistent VM at once, default 4, at most 8) and `--session-idle-timeout <t>` (a debug session unused
this long is stopped, such as `90s`, `30m` or `2h`; default `30m`). `install` checks every option
before it builds, so a mistake costs no build. Two settings belong to the server alone:
`QNX_MAC_MCP_TARGET` is cargo's target directory for a checkout's (default `mcp/target`), and
`QNX_MAC_MCP_LOG` (`error`, `warn`, `info`, `debug` or `trace`; default `info`) how much it logs to
standard error, which clients keep in their MCP logs. `install` copies your `QNX_MAC_*` settings into
the entry, so the server finds the same binary and files. More in
[docs/mcp.md](docs/mcp.md#server-command-line).

No tool call lasts more than 45 seconds, since Codex and Zed end a call after 60: a boot, a run or a
VM start that takes longer becomes a job that the agent waits on with `qnx_job_wait`, and a debug
session waits with `qnx_debug_wait`. Start the persistent VM with `qnx_vm_start` once; runs then
take about a second, and debugging needs it. The VM keeps running when the client exits; debug
sessions and runs don't.

It works with Claude Desktop, Claude Code, Codex, VS Code with GitHub Copilot and Zed:
[docs/mcp.md](docs/mcp.md#client-support) says how to set up each one, what was tested and what each
client limits, with [the steps to try it in Claude Desktop](docs/mcp.md#trying-it-in-claude-desktop),
and which clients may come later (Cursor, a Claude Desktop extension bundle, GitHub Copilot CLI).

## How it works

Clang doesn't accept QNX target triples yet
([llvm/llvm-project#116423](https://github.com/llvm/llvm-project/issues/116423)), so the drivers
compile for a generic `aarch64-unknown-none-elf` target and add what qcc's GCC configuration supplies:
QNX's predefined macros (`__QNX__=800`, `__QNXNTO__` and the rest), the SDP's C and libc++ include
paths, and qcc's link line with the same startup files and libraries (`crt1.o`, `crti.o`,
`crtbegin.o`, `libc++`, `libc`, `libgcc_s`, `libgcc_eh`, and so on).

The drivers add two flags to qcc's link line for lld. `--no-rosegment` is required: without it, lld
puts read-only data in a segment of its own, and QNX 8.0 refuses to run the binary.
`-z max-page-size=0x1000` isn't required, but it aligns segments to 4 KiB, as qcc's GNU ld does,
instead of lld's 64 KiB. The result has three loadable segments (code, read-only-after-relocation
data, data), where GNU ld makes two.

### Running programs

Each `qnx-mac run` builds a fresh image (about 3 seconds, or 11 the first time) and boots it, so a
run takes about 8 seconds. QEMU emulates the CPU, so timings inside QNX don't reflect real
hardware. The program runs as root at the end of startup, from `/tmp` (which is `/data/var/tmp` on
QNX), with no standard input. Sockets work: QNX has a virtual network card and a loopback
interface, so a program can talk to itself over `127.0.0.1`, but the network is isolated
(QEMU's `restrict=on`), so it can't reach the Mac or the internet: `10.0.2.2`, the address QEMU's
network gives the Mac, refuses every connection (it would lead to the Mac's own `127.0.0.1` only with
`restrict=off`, which qnx-mac doesn't use). The other way, from the Mac to a QNX program, is a port
forward in the persistent VM ([below](#reaching-a-qnx-program-from-the-mac)). It and its `--file` files are
in `/system/qnx-mac`, which is on `LD_LIBRARY_PATH` so that QNX's loader finds libraries installed
with it;
their names can only use letters, digits and `. _ + -`. The program runs in a process group of its
own, as in the persistent VM: once it exits, whatever it started that is still in that group is
killed, so output from a background process it started is lost after that. A program that stops
(`raise(SIGSTOP)`, or a stop signal from another process) ends the run as it does in the persistent
VM: qnx-mac ends it with its group as soon as it stops, and the run reports it as
one killed by that signal: exit status 128 plus the signal's number (151 for SIGSTOP, 152 SIGTSTP, 154
SIGTTIN, 155 SIGTTOU), `"signal":"SIGSTOP"` and `"signal_source":"stop"` with `--json`, and a line
that says so on standard error ([Exit statuses](#exit-statuses)). A stopped program writes no coverage
profile (only `--coverage-continuous` keeps its counts) and librcheck doesn't look for its leaks. Its group isn't the console's
foreground group, but the console isn't a controlling terminal either way, so terminal calls on it
fail with `ENOTTY` and never stop the program with `SIGTTOU`. One virtual
machine runs at a time, and Ctrl-C stops it, also while the image is being built. The image and
console log are in `~/.qnx-mac/vm`.

What qnx-mac adds to the image (the program, its files, the script that runs it, and the snippets it
gives `mkqnximage`) is written in directories made anew for each build, `payload` and `image-files`.
The container runtime can show a container a file the Mac wrote a moment ago as it was before, so
the build is given each of those files' SHA-256 and waits until it sees them all as written, for up
to 30 seconds. After that the build fails (`run` exits 126, `vm start` 1): its error (`error` with
`--json`) names the first five files it still saw as they were, and its log names them all. The log
is `~/.qnx-mac/vm/image-build.log` for `run`, `~/.qnx-mac/vm/persistent/image-build.log` for `vm
start`. The list of files goes to the build on its standard input, so that any number of `--file`
files fits. Before, `mkqnximage` sometimes built the last run's snippets
into the image, so that QNX ran the last run's script and the run waited for its timeout (124).
Should an image hold another run's script all the same, the run stops as soon as QNX prints that
script's start, with status 126 and the error `QNX booted an image that holds another run's
script`. The program may not have run, or may have been stopped as it started; run the command
again.

### The persistent VM

`qnx-mac vm start` boots a QNX VM and leaves it running, so `qnx-mac run` copies the program in over
SSH and runs it, in about 0.7 seconds instead of 8:

```sh
qnx-mac vm start                       # boot it (seconds; rebuilds its image only when needed)
qnx-mac run examples/hello/hello       # deploys into the running VM, about 0.7s
qnx-mac vm status [--json]             # exits 0 only if it's running and SSH answers
qnx-mac vm shell                       # an interactive QNX shell
qnx-mac vm shell -- ls -l /proc/boot   # one command; arguments are passed as given
qnx-mac vm stop                        # clean shutdown; leaves no QEMU behind
```

`vm stop` during runs or `qnx-mac debug` sessions says how many it ends (`active_sessions` with
`--json`); a run it ends exits 125. `vm start` removes the directories that runs and sessions which
ended with an earlier VM left in its `/tmp`.

**When a connection is reset.** QEMU's user network takes one new connection at a time on the VM's
SSH port, so connections opened at the same instant (several runs at once) are sometimes reset, and
`ssh` says nothing about it: it says the same nothing for a connection lost after its command
started. So qnx-mac tries a connection again only where that can't do anything twice. Each attempt
of a run, and of each copy after the program (the core, librcheck's events, the log, the profiles),
first makes a directory beside the run's (`/tmp/qnx-mac-<unique>.claim.<step>.<n>`), out of the
program's way, and a failed attempt is tried again only when a new connection can make that
directory itself: then the attempt never started, and now can't. A copy's directory stays until the
run's end, and the run's own goes only after the run's, so a finished attempt is never taken for one
that never started. A program is never started twice, unless it removes those directories beside its
own (`/tmp/qnx-mac-<unique>.claim.run.*`) itself. A run that can't tell
exits 126 with `lost the connection to the VM (ssh failed without a message, after the program had
started)`, or `... couldn't tell whether the program had started`.
One whose directory QNX won't let it make (a full or read-only `/tmp`) exits 126 with `mkdir`'s
reason, and the program never ran.
`qnx-mac debug` claims its start of `pdebug` the same way, so that a start QNX's `sshd` took up late
never leaves a second `pdebug` (which gives root on QNX) running.
One case is left open: if the VM accepts no connection at all for the ten seconds or so after a
silent failure, and QNX's `sshd` starts that attempt only after them, the program runs once on its
own, after the run has exited 126; it is ended when it exits, or at `qnx-mac vm stop`. The run then
couldn't remove its directory in the VM either, and its error ends with `it may still start in the
VM: run qnx-mac vm stop before running it again`. Do that before you run the program again: until
the VM stops, nothing keeps that attempt from starting, and how late `sshd` starts it is up to QNX,
so waiting doesn't make sure. Without that ending, the run removed its directory, and no attempt can
start the program any more.

**When SSH refuses connections.** The VM's `sshd` writes its own log to `/dev/null`, so that its
connections don't push programs' entries out of [the system log](#the-system-log). qnx-mac prints
`ssh`'s last line when a connection fails. For the whole client side, run `ssh -v` with the VM's
key and port (`qnx-mac vm status --json` gives `ssh_port`, `ssh_key` and `known_hosts`):

```sh
ssh -v -F /dev/null -p <ssh_port> -i <ssh_key> -o IdentitiesOnly=yes \
  -o UserKnownHostsFile=<known_hosts> root@127.0.0.1 true
```

For the server's reasons (`MaxStartups`, a refused key or user), while one connection still works,
start `sshd` again with its own log in a file: the connections it already serves stay up, and the
next `vm stop` and `vm start` bring back the image's `sshd`.

```sh
qnx-mac vm shell -- /bin/sh -c 'a="$(pidin -p sshd -F "%A" | tail -1)"; slay -s TERM sshd; ${a%-E /dev/null*} -E /tmp/sshd.log'
qnx-mac vm shell -- cat /tmp/sshd.log   # after the connection that failed: "Invalid user ...", and the like
```

`qnx-mac run` keeps its options and exit statuses, and its JSON adds a `vm` field: `"persistent"`
when the VM was running and healthy, `"one-shot"` when it booted as usual. In the persistent VM each
run gets a directory of its own (`/tmp/qnx-mac-<unique>`, also the working directory), so several
`run`s at once don't interfere, and the directory is removed afterwards, also after a failure or an
interrupt (one left by a run killed outright, or by a VM stopped during a run, goes at the next
`vm start`).
`--timeout` still applies: it kills the program on QNX, not just the connection, and the VM stays up.
The program runs in a process group of its own: when it exits, times out or is interrupted, whatever
is still running in that group (children it forked and didn't wait for) is killed, so nothing piles
up in the VM. A process that moved to a session of its own (it called `setsid`, as daemons do)
escapes that and keeps running until `qnx-mac vm stop`.
The run's directory is first on `LD_LIBRARY_PATH`, so shared libraries installed with `--file` are
found, as in a one-shot run.

A program sees the same environment in both modes (the variables `sshd` adds, such as
`SSH_CONNECTION` and `USER`, are removed, and `LD_LIBRARY_PATH` is its directory followed by QNX's
usual path), and its output comes back the same: in a one-shot run only the `\r` that QNX's console
adds before each `\n` is removed, so a program's own `\r` stays in both. What still differs:

- Standard output is a pipe, not a terminal, so C `stdio` buffers it in blocks rather than lines:
  output still in the buffer when the program crashes is lost (`printf("x\n"); abort();` shows `x`
  in a one-shot run and nothing here). Call `fflush`, or `setvbuf(stdout, NULL, _IOLBF, 0)`.
- `argv[0]` is `/tmp/qnx-mac-<unique>/<name>` rather than `/system/qnx-mac/<name>`, and the working
  directory is that directory rather than `/data/var/tmp`.
- `--console` has no effect.
- Files the program writes outside its run directory stay on the VM's disk, also across `vm stop`
  and `vm start` (`/tmp` is on the persistent `/data` partition), until the image is rebuilt.

Programs in the persistent VM can use `127.0.0.1` too; the network stays isolated (`restrict=on`).

SSH is forwarded on a free port on `127.0.0.1` only, never on other interfaces, with a key pair that
qnx-mac generates under `$QNX_MAC_HOME/vm/persistent` (mode 600) and a known-hosts file of its own, so
your `~/.ssh` is neither read nor changed. The VM's `sshd` lets in only `root` with that key: password
and keyboard-interactive logins are off, since anyone on the Mac can reach the port and the image's
`qnxuser` account has a known password. Local port forwarding stays on, for `qnx-mac debug` and
`qnx-mac vm forward`.
`sshd-auth`, which the SDP's `sshd` needs and `mkqnximage` leaves out, is added from your SDP when the
image is built.

The VM and one-shot `run`s use one lock. `vm start` while a one-shot run holds the VM, or a
one-shot `run` while `vm start` is booting, fails with a clear message. The lock is a kernel `flock`
that the VM's QEMU holds, so a killed QEMU, a killed `vm start` or a rebooted Mac can't leave it
stuck: `vm status` checks the QEMU process is really that QEMU and that SSH answers, and `vm start`
recovers from stale state by itself. A `vm start` killed while booting leaves a VM nobody will hand
over; `vm status`, `vm start` and `run` take it for stopped and stop its QEMU. Ctrl-C during `vm start` leaves no QEMU behind.

`vm start` rebuilds the image when its inputs change: the settings (the options passed to
`mkqnximage`, what is added to the image, `sshd`'s and `dumper`'s options among them, the SSH key, the tools image's
name and ID, the volume name) or the target files (each file's name,
size and modification time under `~/.qnx-mac/qnx800`, so a `qnx-mac setup` resync is noticed). A
running VM keeps the image it booted; `vm status` says if a new one is due
(`image_stale`); `vm stop` then `vm start` rebuilds it. `vm start --timeout <seconds>` (default 120)
limits the image build and the boot together.

### Reaching a QNX program from the Mac

A QNX program in the persistent VM that serves TCP (an HTTP server, a WebSocket, your own protocol)
can be reached from the Mac through a port forward: a port on the Mac's `127.0.0.1` that leads to a
port on QNX. The VM's own SSH carries the forwards: one ssh connection per VM, started when a forward
needs it, with each forward added to it and removed from it.

```sh
qnx-mac vm forward add 8080              # 127.0.0.1:8080 on the Mac -> port 8080 on QNX
curl http://127.0.0.1:8080/              # reaches the program on QNX
qnx-mac vm forward add 80                # a free port on the Mac, printed (macOS keeps ports below 1024)
qnx-mac vm forward add --host-port 9000 8080   # another port on the Mac; --host-port 0 picks a free one
qnx-mac vm forward list [--json]         # each forward: active, waiting or failed (with the reason);
                                         # first re-opens any saved forward that isn't open
qnx-mac vm forward rm 8080               # by the port on the Mac; or rm --all
```

- **Where the program listens on QNX.** A forward connects to `127.0.0.1` on QNX, so a server bound
  to `0.0.0.0` (`INADDR_ANY`) or to `127.0.0.1` is reached; one bound to QNX's network address
  (`10.0.2.15`) only is not. `add` asks QNX who listens on the port and warns about that case, and
  when nothing listens yet (the forward is ready for when something does). In C,
  `addr.sin_addr.s_addr = htonl(INADDR_ANY)`; in Rust, `TcpListener::bind("0.0.0.0:8080")`.
- **The port on the Mac** is the guest port's number by default, so a bookmark keeps working. A
  guest port below 1024 gets a free port instead, since macOS doesn't let an ordinary user listen on
  those; it is saved and asked for again at every `vm start`. A port that something else on the Mac
  listens on is refused, naming the process (other users' too, as far as `netstat -anv` shows them)
  (`holder` with `--json`), and qnx-mac never moves to another port by itself. macOS gives `netstat`
  no sockets at all in a process started from an ad-hoc-signed program, such as a locally built MCP
  server: there, a port that lsof and a bind find free is used with a warning that another user's
  listener on it can't be ruled out. Adding the same
  forward again, `--host-port 0` included, is a no-op that says `already`.
- **Lifecycle.** `add` works with the VM stopped too: forwards are saved in
  `$QNX_MAC_HOME/vm/persistent/forwards` and applied at every `vm start` until removed. `vm stop`,
  or QEMU dying, closes their ports on the Mac at once and keeps the list. If a forward's port is
  taken when the VM starts, that forward is `failed` with the reason and `vm start` still succeeds.
  If the ssh connection ends while the VM runs (killed, or the VM's SSH stopped answering for 30
  seconds), `vm status` shows the forwards `failed`, and the next `vm forward` command, `list`
  included, opens a new connection and applies them again; so does `list` for a port that has come
  free. `vm status` only reports: it never starts, ends or signals the connection, so it can be polled
  while forwards are added. `vm start --json` and `vm status --json` list them in `forwards`. `rm` closes the port and
  checks that it did; connections already open through it stay open until they end. A VM started
  by an older qnx-mac works as it is: only its SSH is needed.
- **What it isn't.** TCP only, and always on the Mac's `127.0.0.1`, so that only programs on this
  Mac can reach it: there is no option to open a forward to the network. QNX programs still can't
  reach the Mac.
- **Many connections.** Connections opened at the same instant all get through: a browser loading a
  page with its assets, 64 connections opened together, 16 at once in each of 10 rounds, and an
  idle connection of 130 seconds were measured with no failure, at about 22 MB/s for a 100 MB
  download (docs/design/forward.md has the numbers).

The ssh connection's control socket is `$QNX_MAC_HOME/vm/persistent/control/fwd.sock`, in a
directory only you can open: whoever can connect to it can use the VM's SSH as root.

### Serial devices

A QNX program in the persistent VM can read and write a serial device plugged into the Mac, such as
a sensor board on USB, by opening a serial port on QNX as it would on hardware:

```sh
qnx-mac vm start
qnx-mac vm serial list                               # the VM's ports and the Mac's /dev/cu.* devices
qnx-mac vm serial attach /dev/cu.usbserial-0001 --baud 460800
qnx-mac run ./reader /dev/ser3                       # the board's bytes, on QNX
qnx-mac vm serial detach /dev/cu.usbserial-0001      # or the port: detach 3; or detach --all
```

The VM has seven ports, whatever is attached: `/dev/ser2`, QEMU's second PL011 UART driven by
`devc-serpl011`, and `/dev/ser3` to `/dev/ser8`, virtio consoles driven by `devc-virtio` (the driver
names them `/dev/vcon3` to `/dev/vcon8`, and `/dev/serN` links to them). `attach` takes the first
free virtio port unless `--port` says otherwise. The virtio ports are lossless at several megabytes a
second; the UART is there for a program that needs a real UART driver, and drops bytes above about
100 KB/s, as a real one would. One-shot runs don't have the ports.

- **The Mac side owns the line.** `attach` opens the device raw, 8N1, at `--baud` (default 115200;
  any rate from 50 to 4,000,000, those termios lacks through `IOSSIOSPEED`). The program must still
  put its port in raw mode (`cfmakeraw`), since the line discipline is QNX's, but the baud rate,
  parity and flow control it sets don't reach the device. A program can't toggle DTR or RTS.
- **One user.** The device is opened with `TIOCEXCL`, so other programs (a terminal, a flashing tool)
  get "Resource busy" while it is attached, and `lsof <device>` names the bridge. A second attach of a
  port or of a device fails at once, naming who has it. Another project's own board lock isn't known
  to qnx-mac: take it before `attach` and release it after `detach`.
- **Unplugging is fine.** The port stays in QNX and goes quiet; what the program writes meanwhile is
  dropped and counted, and the bridge opens the device again when it comes back under the same name
  (USB serial devices are named after their chip's serial number, or after the USB port if they have
  none, which `attach` warns about). A board powered by USB reboots when plugged back in.
- **DTR and RTS are left alone**: opening and closing the port doesn't reset the board. For boards
  whose DTR and RTS drive reset and boot mode (ESP32 DevKits and the like), `attach --reset` and
  `qnx-mac vm serial reset <port>` reboot it on purpose: DTR off for 100 ms, then RTS off, then both on.
- **A program that doesn't read** gets 256 KiB kept for it, then bytes are dropped and counted
  (`dropped_to_vm`), as a UART overruns. Bytes sent while no program has the port open are kept for
  the next one, up to what QEMU and the driver hold (8 KB, measured on a virtio port); a program
  that wants only fresh data flushes its input when it opens the port.
- `list --json` gives each port's state and byte counts, `vm status` how many ports are attached, and
  `vm stop` detaches everything first (`serial_detached`). The ports' sockets and the bridges' files
  are in `~/.qnx-mac/vm/persistent/serial/` (mode 700).

The first `vm start` after updating qnx-mac rebuilds the VM's image once, since its driver lines
changed.

#### Recording and replay

A device's traffic can be recorded as [pcapng](https://www.ietf.org/archive/id/draft-ietf-opsawg-pcapng-03.html),
which tcpdump and Wireshark read, and played back into a port later, to test a program without the
board, the same way every time:

```sh
qnx-mac vm serial attach /dev/cu.usbserial-0001 --baud 460800 --record run1.pcapng --reset
qnx-mac serial record /dev/cu.usbserial-0001 --baud 460800 --output bench.pcapng --duration 60   # no VM
qnx-mac serial info run1.pcapng --json                # devices, bytes each way, span, events
qnx-mac vm serial replay run1.pcapng --port 3         # in real time; --speed 4, --max or --step
qnx-mac vm serial step 3 --packets 10                 # with --step: send port 3's next 10 packets
```

A bare file name goes in `~/.qnx-mac/recordings/`, and an existing file is never overwritten. A
recording that can't be written any more (a full disk) stops, keeping what it has, while the bridge
or replay goes on; `list` and `detach` say why in `record_error`. Each
read from the device is one packet with its time (a USB packet of up to 64 bytes, about 1 ms
apart), and writes to the device that come within 1 ms are merged into one (`--merge-us`); unplugging,
plugging back in and resets are events in the file. A replay plays only what the device sent, never
drops bytes (a program that doesn't read holds it back, and the result says how long), keeps the
recorded timing to within a few milliseconds, and can take a part (`--from`, `--to`), repeat it
(`--loop`: each pass ends at `--to`, or one average packet interval after its last packet, so a
part of one packet needs `--to` or `--max`), play several devices into several ports on one clock (`--map 0=3 --map 1=4`), and record
what the program writes back (`--capture`). `--label <name>` names the device in a recording
(`serial record` takes one per device, in order), and a replay of a recording with several devices
picks one with `--interface`, by its index, name or label. `detach` stops a replay as it stops a bridge.
`serial info` says when a file was cut off (`truncated`: read up to its last whole block) and how
many blocks were too short for what they say they hold (`corrupt_blocks`), which it skips.

### The program's environment

A program on QNX gets QNX's environment, never the Mac's. `--env <NAME>=<value>` sets one variable
for it, in `run` and `debug`, in a one-shot run and in the persistent VM alike; give it once per
variable, and the last one for a name wins:

```sh
qnx-mac run --env RUST_BACKTRACE=1 --env 'GREETING=hello, world' ./app
```

- The name uses letters, digits and `_`, and doesn't start with a digit, so that QNX's shell can set
  it; anything else (`A-B=1`, `1X=1`, no `=`) is refused with status 126 before anything runs.
- The value is passed exactly: spaces, quotes, `$`, backslashes and newlines included.
- The variables are the program's alone: setting `PATH` or `IFS` changes nothing for the shell that
  starts the program and reports its status.
- `LD_LIBRARY_PATH` keeps the program's own directory first, so the libraries installed with
  `--file` are still found: `--env LD_LIBRARY_PATH=/opt/lib` gives `<program's directory>:/opt/lib`.
- In `qnx-mac debug`, the variables are given to `pdebug`, which starts the program with them; GDB's
  own environment in the container never reaches it. They can't be given with `--attach` or
  `--core`, where qnx-mac starts no program.

### CMake

`share/qnx-mac/qnx-mac.toolchain.cmake` builds a CMake project for QNX 8.0 aarch64le. It finds the
drivers relative to its own location, so `qnx-mac env` isn't needed, though it prints the path:

```sh
eval "$(qnx-mac env)"
cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE="$QNX_MAC_CMAKE_TOOLCHAIN"
cmake --build build
qnx-mac run --file build/libfoo.so.1 build/app
```

The toolchain file does what a Linux-style project expects on QNX:

- It uses `QNX_MAC_SYSROOT`, with the same default as the drivers. `find_library`, `find_path`,
  `find_package` and `pkg-config` find the target files and never anything on the Mac, even with
  `CMAKE_PREFIX_PATH`, `PKG_CONFIG_PATH` or `PKG_CONFIG_LIBDIR` pointing at a Mac directory.
  Programs such as `ninja` are the Mac's own. To add your own target dependencies, also pass
  `-DCMAKE_FIND_ROOT_PATH=<dir>`.
- `-lsocket` is linked with `--as-needed` for every target, because QNX keeps the socket API in a
  library Linux projects never link. Programs that don't use sockets get no `DT_NEEDED` for it,
  and `check_function_exists(socket)` works.
- `$<LINK_LIBRARY:WHOLE_ARCHIVE,lib>` works.

`try_run`, `check_c_source_runs` and `check_cxx_source_runs` have to run a QNX program while CMake
configures, so by default they stop configuration with `try_run() invoked in cross-compiling mode`,
as with any cross-compiler. The usual fix is to give the results yourself: the variable a check
sets (`-DHAVE_WORKING_THING=1`), or for `try_run` the cache variables CMake's error names. To have
them run on QNX instead, make `qnx-mac run` CMake's emulator, after `eval "$(qnx-mac env)"`:

```sh
qnx-mac vm start    # optional: each run then takes under a second instead of booting QNX
cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE="$QNX_MAC_CMAKE_TOOLCHAIN" \
  -DCMAKE_CROSSCOMPILING_EMULATOR="$(command -v qnx-mac);run"
```

A test program that uses the project's own shared library needs it installed next to it on QNX:
add it to the emulator's command, as in `"$(command -v qnx-mac);run;--file;$PWD/build/libyaml.so"`.

The checks then see the program's exit status and its standard output (`RUN_OUTPUT_STDOUT_VARIABLE`)
exactly. Its standard error ends with qnx-mac's own `qnx-mac: exit status ...` line, and so does
`RUN_OUTPUT_VARIABLE`, which holds both. A run that qnx-mac itself couldn't do (status 126, for
example Docker not running) counts as a failing program, so check CMake's log when a check fails
unexpectedly. Without a persistent VM, each run boots QNX, about 8 seconds. The setting also makes
`ctest` run tests on QNX; for `ctest -j`, start the persistent VM, because one-shot runs can't share
the VM and a second one at the same time fails as busy. It is off unless you set it.

### Rust

`qnx-mac cargo` builds a Rust program for QNX 8.0 aarch64le, Rust's `aarch64-unknown-qnx` target,
and runs and tests it on QNX:

```sh
qnx-mac vm start                      # optional, but each test binary boots QNX without it
qnx-mac cargo build --release         # target/aarch64-unknown-qnx/release/<program>
qnx-mac cargo run -- one two          # runs it on QNX; exits with its status
qnx-mac cargo --env RUST_BACKTRACE=1 test   # unit tests, integration tests and doctests, on QNX
qnx-mac run target/aarch64-unknown-qnx/release/app   # the program is an ordinary QNX program
qnx-mac debug target/aarch64-unknown-qnx/debug/app   # and so is debugging it
```

The target is tier 3, so Rust ships no standard library for it: cargo builds `std` from the
toolchain's source (`-Z build-std`, both panic runtimes, so `panic = "abort"` works too), which
takes 10 to 15 seconds the first time. That needs the `rust-src` component
(`rustup component add rust-src`) and a toolchain whose target list has `aarch64-unknown-qnx`
(1.99.1 and nightly 1.101 have it). What `qnx-mac cargo` sets:

| Setting | Value |
| --- | --- |
| Toolchain | The one rustup picks for the directory, as cargo does (a `rust-toolchain.toml` is honoured); `qnx-mac cargo +<toolchain>` or `QNX_MAC_RUST_TOOLCHAIN` picks another. rustup is never let install anything. qnx-mac finds rustup on `PATH`, else where it installs itself, `$CARGO_HOME/bin`, else in `~/.cargo/bin` (where rustup stays when `CARGO_HOME` names another folder), and runs the `cargo` and `rustc` beside it, following a link to rustup's own folder (Homebrew's `rustup` formula links its `rustup` into `/opt/homebrew/bin`, and keeps its `cargo` and `rustc` in its keg), which it also puts first on cargo's `PATH` (for the `rustc`, `rustdoc` and build scripts cargo runs; `qnx-mac run`, which runs each program on QNX, gets your own `PATH` back, so that a program `cargo install` put there can't stand in for `docker` or `ssh`), and refuses (126) a `rustc` there that isn't the toolchain's (its `--print sysroot` isn't `rustup run <toolchain> rustc`'s): never the first `cargo` on your `PATH`, which may be Homebrew's (its `rust` formula, which qnx-mac's needs to build its MCP server, puts `cargo` and `rustc` in `/opt/homebrew/bin`). Without rustup, the first `cargo` and `rustc` on `PATH` run, which qnx-mac names on standard error, and choosing a toolchain is refused (126), since only rustup can switch one. |
| `RUSTC_BOOTSTRAP=1` | When the toolchain isn't a nightly, since `-Z build-std` is unstable; it says so once on standard error. It also lets the crate's own code use unstable features, which a nightly would too. |
| Target | `aarch64-unknown-qnx`; `--target` with any other is refused (126), and so is a `--config` of yours that sets `build.target` to another, in any form cargo reads (`KEY=VALUE` with the key quoted or escaped, or a file): qnx-mac asks `cargo config get build.target` with its own `--config` and yours. One cargo can't read or merge (a comment, or an array, which won't merge with qnx-mac's string) is left to cargo, which says why and exits 101. Only cargo's own arguments are looked at: not those after `--`, nor, for `run`, `rustc` and `rustdoc`, those from the first word that is neither an option nor an option's value (`cargo run --bin x prog --target y` gives the program `prog --target y`), which are the program's, rustc's or rustdoc's, as cargo has it. |
| Linker | `bin/qnx-clang`, with rustc's own list of libraries (`-nodefaultlibs`): programs need `libgcc_s.so.1` and `libc.so.6`. |
| C and C++ code (the `cc` crate) | `CC`, `CXX` and `AR` for the target are `qnx-clang`, `qnx-clang++` and `qnx-ar`. |
| Runner | `libexec/qnx-mac/cargo-runner`, which runs `qnx-mac run` with `--timeout`, `--env` and `--file` as given to `qnx-mac cargo`. Without a persistent VM, runs wait for each other rather than fail as busy, since rustdoc runs doctests several at once. |
| std's source paths | `--remap-path-prefix=<sysroot>/lib/rustlib/src/rust=/rustc/<commit-hash>` (from `rustc --print sysroot` and `rustc -vV`), as profile rustflags for `dev` and `release` (`[unstable] profile-rustflags`, which custom profiles inherit), so that std's debug information names `/rustc/<commit>/library`, as in the std rustc ships for other targets. With Rust 1.100 or later, QNX's GDB names no thread of a program whose std names its `rust-src` paths (it warns `Thread 8 (2) does not exist!`; 1.99.1 was fine), and `qnx-mac debug` maps `/rustc/<commit>` back to `rust-src`. Cargo adds profile rustflags to the rustflags of `RUSTFLAGS`, `CARGO_ENCODED_RUSTFLAGS` or a configuration's `[build]` or `[target]` table, whichever it uses, and joins them to a configuration's own profile rustflags (`.cargo/config.toml`, `CARGO_PROFILE_<NAME>_RUSTFLAGS`), so those stay. But they would replace the rustflags of your workspace's `Cargo.toml` in `[profile.dev]` or `[profile.release]` (with `cargo-features = ["profile-rustflags"]`), and so of the profiles that inherit them; so for a profile whose rustflags your `Cargo.toml` sets, `qnx-mac cargo` leaves the remapping out, your rustflags stay, and it warns that QNX's GDB may then not name your program's threads. To have both, move those rustflags to the same table in the project's `.cargo/config.toml`: cargo adds qnx-mac's remapping to them there, and the warning stops. Rustflags that your `Cargo.toml` sets in `[profile.test]`, `[profile.bench]` or a custom profile, or in a profile's `package."*"` table, which covers std, are applied after a configuration's, and replace the remapping for what they cover (in a `.cargo/config.toml` they would too); `qnx-mac cargo` warns about those as well. The warnings are only for the profiles the command builds: `--profile`'s, or `release` with `--release`, or `test`, `bench` or `dev` by the command, and all of them for a `cargo-<name>` program (`cargo nextest`) or an alias that `qnx-mac cargo` doesn't follow (below). Each warning gives the flag to add to those rustflags to keep the remapping, and stops once they hold it; but its path is your toolchain's on your Mac, which changes with `rustup update` and differs for anyone else, so it doesn't belong in a shared `Cargo.toml`. A profile's other `package` tables and `build-override` don't reach std. Cargo puts the remapping before your rustflags, and rustc applies the last remapping that matches, so a `--remap-path-prefix` of your own crate is yours, and one of a folder that holds `rust-src` (your home) wins for std too. `--print-config` can't know the toolchain, and says what to add. |

qnx-mac gives cargo these settings as `--config` options right after the cargo command
(`qnx-mac cargo build` runs `cargo build --config build.target=... ...`), and a `--config` of yours
after the command adds to them, as a second `--config` does, in each of cargo's forms (`--config
KEY=VALUE`, `--config=KEY=VALUE`, `--config <file>`). Yours come later, so for each key you set,
cargo keeps yours or joins it to qnx-mac's by the key:

- Arrays join, qnx-mac's first: `unstable.build-std` (and with `--coverage`
  `unstable.build-std-features`), and `profile.dev.rustflags` and `profile.release.rustflags`, so
  `--config 'profile.dev.rustflags=["--cfg", "mine"]'` keeps the remapping of std's sources beside
  your flags.
- Your value replaces qnx-mac's: every string and boolean (`target.aarch64-unknown-qnx.linker`, the
  `env` table's `CC_aarch64_unknown_qnx`, `CXX_...` and `AR_...`, `unstable.profile-rustflags`, with
  `--coverage` `build.rustc-workspace-wrapper` and `env.LLVM_PROFILER_RT_LIB`), and the runner,
  `target.aarch64-unknown-qnx.runner`, an array that cargo never joins: a runner of yours (an array)
  runs your programs in place of `qnx-mac run`, on the Mac unless it runs them on QNX itself. A
  runner given as a string won't merge with qnx-mac's array, and cargo says so.
- `build.target` is qnx-mac's alone: another is refused (above).

Cargo takes `--config` before the command too, but a
`--config` after the command replaces every one before it rather than adding to them, and the build
would be for the Mac. `cargo clippy` gets them the same way. An alias, yours (`[alias]`,
`CARGO_ALIAS_<NAME>`) or cargo's (`b`, `c`, `d`, `r`, `rm`, `t`), is followed as cargo follows it,
with `cargo config get alias.<name>` (a few tens of milliseconds each): yours before cargo's of the
same name, a string split at spaces, an alias of an alias, its words before the arguments you give. The command it stands for gets
qnx-mac's settings right after it, then the alias's words, then yours: with `[alias] lint = "clippy
-- -D warnings"`, `qnx-mac cargo lint` runs `cargo clippy --config ... -- -D warnings`. An alias that
ends at another `cargo-<name>` program, loops, or starts with an option is given to cargo as it is,
with qnx-mac's settings before it. Other `cargo-<name>` programs (`cargo nextest`, say) get none of
them, since cargo passes none to such a program: put `qnx-mac cargo --print-config`'s settings in the
project's `.cargo/config.toml` for those.
A command with a subcommand of its own (`cargo config get`, `cargo report future-incompatibilities`)
gets qnx-mac's settings after the first word, as cargo's own commands do, but a `--config` of yours
after the subcommand (`qnx-mac cargo config get --config ...`) replaces them rather than adding to them,
as a `--config` after a command does; put yours before the subcommand there (`qnx-mac cargo config
--config ... get`).

`qnx-mac cargo` exits with cargo's status: for `cargo run`, the program's, with `qnx-mac run`'s
124, 125 and 126; for `cargo test`, 101 when a test failed. It exits 126 itself, before cargo runs,
for no toolchain, no `rust-src`, a toolchain without the target, another `--target` (or `--config` of
`build.target`), or `cargo install` (which would put a QNX program in `~/.cargo/bin`).

With `--json` (for `build`, `check`, `run`, `test`, `bench`, `doc`, `rustc`, `rustdoc` and
`clippy`, or an alias of one), cargo's text goes into one result printed when it ends:

```json
{"ok":true,"exit_code":0,"seconds":13.8,"command":"build","toolchain":"stable","rustc":"1.99.1",
 "bootstrap":true,"artifacts":[{"path":"/proj/target/aarch64-unknown-qnx/debug/hello","kind":"bin",
 "name":"hello","machine":"AArch64","interpreter":"/usr/lib/ldqnx-64.so.2",
 "needed":["libgcc_s.so.1","libc.so.6"],"bytes":14972152}],"diagnostics":"..."}
```

| Field | Meaning |
| --- | --- |
| `ok`, `exit_code`, `seconds` | cargo's status, as `qnx-mac cargo` exits with it, and how long it took |
| `command`, `toolchain`, `rustc`, `bootstrap` | The cargo command, the toolchain's name and version, and whether `RUSTC_BOOTSTRAP=1` was set |
| `artifacts` | What cargo built for QNX, in order: `path`, `kind` (`bin`, `test` for a test binary, `example`, `cdylib`...), `name`, and from the ELF file `machine`, `interpreter`, `needed`, `bytes`. Build scripts and proc macros, which run on the Mac, are left out |
| `runs` | `run`, `test` and `bench`: each program cargo ran on QNX, as `program`, `args`, and `qnx-mac run --json`'s fields (`exit_code`, `stdout`, `stderr`, `vm`...); `--max-output` applies to each |
| `memcheck` | `run`, `test` and `bench` with `--memcheck`: `runs` (how many were checked), `error_count`, `leak_count` and `leaked_bytes` over all of them, and `programs_with_findings`; null without `--memcheck`. Each run's own is in its `memcheck` |
| `tests` | `test` and `bench`: per test binary `path`, `exit_code` and the harness's `passed`, `failed`, `ignored` and `measured` (null for a binary that crashed or timed out before its summary, with `error`), then per crate's doctests `doctests` (the crate) and the same counts |
| `output` | What else cargo printed on standard output: rustdoc's doctest report |
| `diagnostics` | cargo's standard error: its progress, warnings and errors, rendered |
| `error` | Only when `qnx-mac cargo` itself refused (`exit_code` 126) |

`qnx-mac cargo --print-config` prints the same settings as a `.cargo/config.toml`, for plain `cargo`;
with a release toolchain, set `RUSTC_BOOTSTRAP=1` yourself.

On QNX, threads, `Mutex`, `catch_unwind`, an uncaught panic (exit status 101), `panic = "abort"`
(SIGABRT, 134), C code from the `cc` crate and `cargo test`, doctests included, all work. What
doesn't yet:

- **Backtraces have no symbols.** `RUST_BACKTRACE=1` prints `stack backtrace:` with no frames: std
  unwinds the stack but can't name the frames, because its copy of backtrace-rs finds a program's
  loaded objects for `target_os = "nto"` (QNX 7) and not `"qnx"` (8.0). The fix belongs upstream.
  Until it reaches a toolchain, `qnx-mac debug` gives symbolised stacks (`bt`).
- Tests that read files by `CARGO_MANIFEST_DIR` fail: that is a path on the Mac. Install the file
  with `qnx-mac cargo --file <file> test` and open it next to the test binary
  (`std::env::current_exe()`'s directory) or from the working directory, which in a persistent VM is
  the binary's directory.
- Under CPU emulation a debug build of numerical tests is slow: use `--release`, and `--timeout`.
- `thread_local!` works, through the slower pthread-key path (`has-thread-local: false` in the
  target).

`qnx-mac debug` works on a Rust program as on a C one, with GDB's Rust support: breakpoints by
`file:line` in a thread's closure, `info threads` with thread names, `bt` through std. For a Rust
program (rustc names `gdb_load_rust_pretty_printers.py` in it), it also mounts, read-only, the
pretty-printers of the toolchain rustup picks for the program's directory, so `print v` shows
`Vec(size=3) = {10, 20, 30}` rather than raw fields, and std's sources, which `-Z build-std` compiled,
so that `list` in a std frame shows its lines: `qnx-mac cargo` records them at `/rustc/<commit>/library`
(above), and `qnx-mac debug` has GDB find that path in the `rust-src` of the toolchain it mounts, when
the toolchain's commit is the build's; so do a compiler cache such as kache and plain cargo with
`--remap-path-prefix`. GDB shows types, `Vec`s and full names such as
`rust_check::main::{closure#1}` only with full debug information (the dev profile's `debug = true`):
with `debug = "line-tables-only"`, a closure is `{closure#1}` and a `Vec` has no type. A compiler
cache that rewrites the paths of the program's own sources (kache records `/kache/workspace`) hides
them from GDB.

## Verification

- `tests/abi-check.sh` compares every predefined macro that decides the ABI (type sizes, alignments,
  `char` and `wchar_t` signedness, `long double` format, atomics, PIE, enum size, architecture
  features, the default language standard, QNX and language macros) with qcc's, for C and C++. All
  137 C and 142 C++ macros match. It also compares the position-independence and code-model macros
  for 16 combinations of `-shared`, `-fpic`, `-fPIC`, `-fpie`, `-fno-pic` and `-mcmodel`, and the
  macros that `<atomic.h>`, `<setjmp.h>` and `<csetjmp>` add.
- `tests/memcheck.sh` checks `run --memcheck`'s reading of librcheck's reports on events recorded
  from `tests/memerr.c`, symbolised against a program it builds; with `--target` (from
  `tests/target-tests.sh`) it runs `tests/memerr.c` and `tests/ubcheck.c` on QNX with `--memcheck` and
  UBSan, in both modes.
- `tests/coverage.sh` builds the profile runtime from the llvm-project checkout that
  `QNX_MAC_COVERAGE_SOURCES` names (those checks are skipped without it), checks the driver's link of
  it, the receiver of the profiles, `coverage report` and `clean`; with `--target` (from
  `tests/target-tests.sh`) it runs `tests/coverage/covspike.c` on QNX with `run --coverage` and checks
  every line's count against the `count:` comments in its source: a shared library, threads,
  `fork()`, 16 processes merging at once, a crash and a timeout with and without continuous mode.
  `tests/cargo.sh` runs `cargo --coverage` on `tests/coverage/rust`.
- `tests/log-host.sh` checks `qnx-mac log` and `run --log`'s choice of entries on the Mac, with a fake
  ssh and a fake reader serving what the real one printed in the VM, forged entries included: the
  parser, every filter, the escaping, the JSON, `--follow` and `--wait`. `tests/vm-tests.sh` and
  `tests/target-tests.sh` run `tests/log-probe.c` on QNX and compare the entries with `slog2info`'s.
- `tests/skill.sh` checks the skill's frontmatter against the Agent Skills specification and its
  links, and `qnx-mac skill install`, `uninstall`, `status` and `--zip` in scratch home directories.
  `tests/doc-links.sh` checks that every relative link and `#anchor` in the README, `AGENTS.md`,
  `docs/` and the skill leads somewhere.
- `tests/driver-args.sh` and `tests/cli.sh` check argument handling, `setup`, `build` and
  `container` on the Mac, without QNX; `tests/cli.sh` uses a fake `docker`, and checks `core list`,
  `show` (its reading of GDB/MI, from a stand-in), `rm` and `export` on a core store made by hand.
- `tests/cmake.sh` builds a project with an executable, a static library, a shared library and
  `find_library(socket)` with Makefiles and Ninja, and checks what it found and linked, including
  that `pkg-config` finds a target package and none of the Mac's. With `--target` (from
  `tests/target-tests.sh`), it also runs the program on QNX, and `try_run` and
  `check_c_source_runs` with `qnx-mac run` as the emulator.
- `tests/editor.sh` runs `qnx-mac editor` in temporary projects and checks with `clangd --check`
  that `tests/gonogo.c`, `tests/gonogo.cpp`, `examples/hello/hello.cpp`, a resource manager, a
  pulse program, static assertions on QNX's macros and type sizes, C and C++ headers, a file of
  every C++ extension, the SDP's headers and a CMake project have no errors, in paths with a `'`,
  and that clangd sees exactly the drivers' macros. It also checks `--print`, existing, linked and
  read-only files, the target files' `.clangd` left as it is (behind a link, also before a `..`, or
  another checkout's that still exists, also with `--force`) or written (this checkout's, a checkout
  that is gone, another's with `--force-target`),
  `qnx-mac new --json`'s `clangd_target`, and the note on Apple's clangd. It uses target files of
  its own; so do `tests/new.sh` and `tests/vscode-core.sh`.
- `tests/gonogo.cpp` and `tests/gonogo.c` exercise what a mismatched toolchain tends to break: static
  constructors, C++ exceptions, libc++ containers, threads, thread-local storage, floating point,
  math, QNX message passing (`MsgSend`, `MsgReceive`, `MsgReply`), FIFO scheduling and
  `ClockCycles`. `tests/gonogo-shared.c` and `tests/gonogo-shared.cpp` do the same for shared
  libraries: linked into a program and loaded with `dlopen`, with constructors, thread-local data,
  exceptions and RTTI across the boundary. `tests/gonogo-atomic.c` runs every `<atomic.h>` function
  on fixed inputs and from four threads; `tests/target-tests.sh` compares its results between the
  `qnx-clang` and `qcc` builds. `tests/target-tests.sh` builds all of them natively and runs them
  with `qnx-mac run`, with or without a persistent VM; all pass on QNX 8.0.0 aarch64le in QEMU's
  `virt` board, as does the qcc build of `gonogo.cpp`. `tests/sockets.c` checks TCP and UDP over
  loopback and that the network stays closed.
- `tests/new.sh` generates every `qnx-mac new` template into a path with a space and a `'`, checks
  the files and their placeholders, configures and builds each with only CMake on `PATH` and no
  warnings, and has clangd read every source with no errors; it also checks `--list`, `--json`, the
  name rules, the refusals, `--force`, a missing CMake and how `cmake/qnx-mac.cmake` finds the
  toolchain file. With `--target` (from `tests/target-tests.sh`) it runs every template's tests on
  QNX, then breaks each template's code in one place and checks that its test fails.
- `tests/run-host.sh` tests `qnx-mac run` and `qnx-mac vm` on the Mac with fake docker, QEMU, ssh and
  scp, including the lock, stale state and Ctrl-C, and cores: a crash's core kept in both kinds of
  run (the one-shot run script itself runs on the Mac, its console transfer decoded, cut short
  too), `--no-core`, retention, `core pull`, and the dumper restart script against stand-ins for
  QNX's tools, and `qnx-mac trace` with a fake `tracelogger` and `traceprinter`: its options, the
  refusals, the lock, a timeout's trace, and the `.kev` file removed however the trace ends.
  `tests/trace-json.sh` checks the trace converter on `traceprinter` output written by hand, and
  `tests/trace-tests.sh` traces `tests/trace-probe.c` on real QNX in a VM of its own: named threads,
  priority inheritance, message flows, user events, `--max-mb`, `--ring`, `--seconds`, fast events,
  a busy `tracelogger`, a hung program, a 15-second trace and Ctrl-C. `tests/vm-tests.sh` tests the persistent VM on
  real QNX: deploy, statuses, timeouts, concurrent runs, shared libraries, `vm shell` and recovery
  after `kill -9`.
- `tests/forward-host.sh` tests `qnx-mac vm forward` on the Mac with a fake ssh master
  (`tests/fake-ssh-master`) that really listens and relays for each forward, so that `curl` through a
  forward works with no QNX: add, list and rm with the VM running and stopped, the saved list (and a
  line in it on another address, never applied), a taken port and its holder (another user's on any
  address too), ports below 1024, warnings from QNX's `netstat`, the master's options, a master
  killed, dying in the middle of an add or not answering, ssh refusing a forward, netstat showing no
  sockets (a warning) or failing, lsof failing (`vm status --json` still one object), an `rm` whose
  port stays open, six adds at once, `vm status` polled while adds start masters and with the master
  stopped (it leaves it alone), Ctrl-C during an add (the master lives on), `vm start` with a taken
  port, a killed QEMU, a VM started by an older qnx-mac, and the control directory's mode.
  `tests/vm-tests.sh` serves HTTP from QNX and fetches it from the Mac: 32 connections opened at once, 16 at once in 5 rounds, a long-lived connection,
  servers on QNX's `127.0.0.1` and `10.0.2.15`, a killed master, `vm stop` and `vm start`, `rm`, and
  QNX still unable to reach the Mac; when interrupted, it removes the forwards it added.
- `tests/serial-host.sh` tests the serial ports, the bridge, recording and replay on the Mac with a
  fake QEMU that plays the guest and fake boards made of pseudo-terminals: the QEMU command line,
  locks, unplugging, overruns, stale files, a socket path over macOS's 104 bytes, the pcapng files
  (read back, by tcpdump, cut off, with unknown blocks), merging, and replay's timing, steps, stalls
  and captures. `tests/vm-tests.sh` reads and writes every port from QNX, through the bridge, and
  replays a recording into a QNX program. `tests/serial-board.sh` is opt-in, for a real ESP32-style
  board (`QNX_MAC_TEST_SERIAL_BOARD=/dev/cu.<board>`): `TIOCEXCL`, no reboot on attach and detach,
  exactly one normal boot for each reset, rates through `IOSSIOSPEED`, and, with
  `QNX_MAC_TEST_SERIAL_UNPLUG=1`, unplugging it by hand.
- `mcp/` has the MCP server's own tests (`cargo test`): its GDB/MI parser with property tests, its
  debug-session state machine without processes, its path and build-argument checks, and the built
  server driven with rmcp's client against a fake `qnx-mac`, in both protocol versions, including
  every cancellation, shutdown on end of input, `SIGTERM` and a killed process group, and Claude
  Desktop's launch. `tests/mcp-golden.sh` writes the JSON the real `qnx-mac` prints, which the
  server's types must parse; `tests/mcp-cli.sh` tests `qnx-mac mcp`. `cargo test --test e2e`, with
  `QNX_MAC_MCP_E2E=1`, runs the server against real QNX.
- `tests/cargo.sh` tests `qnx-mac cargo` with fake cargo, rustc and rustup (toolchain choice,
  `RUSTC_BOOTSTRAP`, what cargo is given and where a user's `--config` goes, the refusals, `--json`),
  then builds the project in `tests/rust` (std, named threads, panics, C through the `cc` crate, unit
  tests, an integration test, a doctest, a user's `--config` with `check` and `clippy`) with the real
  toolchain, a nightly, and `--print-config` with plain cargo, and checks the programs with
  `llvm-readelf`. With `--target` (from `tests/target-tests.sh`) it runs the program and `cargo test`
  on QNX.
- `tests/debug-host.sh` tests `qnx-mac debug` on the Mac with fake docker, ssh and QEMU: argument
  handling, the mounts, the protocol stream, exit statuses and cleanup, the build-ID check of a core
  against a stand-in `coreinfo`, and `qnx-gdb` opening a kept core by its id. Two copies can run at once.
  `tests/debug-tests.sh` tests it on real QNX: a two-thread C++ program, a shared library, attach, core
  files (kept by `run` in the persistent VM and in a one-shot run, `core show` and `core debug`, two
  crashes at once, a binary whose build ID differs), a path with a space, MI and DAP spoken as an editor speaks them, VS Code's own launch sequence
  replayed from its debugger's source, two sessions at once, that `pdebug` can't be reached from the
  Mac, `--env`, a Rust program's threads and pretty-printed `Vec`, and cleanup however a session ends.
  `tests/debug-restart.sh` tests the first session after `vm stop`, a pause of three minutes and
  `vm start`, with the program's directory removed and built again in the pause, and after a rebuild
  alone, on real QNX (about seven minutes). The fault it guards against was intermittent: without
  the copies, 5 of 9 such restarts failed, so a pass of the old code proves little; its header has
  the counts.
  `tests/vscode-core.sh` drives the Microsoft C/C++ extension's own debug adapter (`OpenDebugAD7`) with
  the "QNX: open a core file" configuration, as VS Code does, on a real crash: the session must stop,
  show `main` at the crash's line with its source and variables, and leave nothing behind. It is
  skipped when the extension isn't installed.

## Status

Working: setup, doctor, native compiling and linking of C and C++ executables and shared libraries
for QNX 8.0 aarch64le, running them on QNX in QEMU (one-shot or in a persistent VM with fast deploys
over SSH), source-level debugging with GDB, from a terminal and from VS Code or Zed, crashes' core
files kept with the binary that crashed (`qnx-mac core`), CMake projects with the toolchain file,
Rust programs with `qnx-mac cargo`, editor support through clangd, serial devices on the Mac bridged
into the VM, recorded and replayed, port forwards from the Mac to QNX programs (`qnx-mac vm
forward`), project templates (`qnx-mac new`), kernel event traces viewable in Perfetto (`qnx-mac
trace`), QNX's system log (`qnx-mac log`, `run --log`), heap checking with QNX's librcheck (`qnx-mac
run --memcheck`) and UBSan, code coverage for C, C++ and Rust (`run --coverage`, `qnx-mac
coverage`), an Agent Skill (`qnx-mac skill`) and an MCP server for coding agents, installing with
Homebrew from a tap, `--version`, and `qnx-mac uninstall`. Changes are in
[CHANGELOG.md](CHANGELOG.md).

Not yet:

- Homebrew bottles: the formula builds from source, with Rust, at install time.

- Static linking (`-static`), non-PIE executables (`-no-pie`) and LTO.
- AddressSanitizer, ThreadSanitizer and MemorySanitizer (see
  [Why there is no AddressSanitizer](#why-there-is-no-addresssanitizer)); `--memcheck` and UBSan work.
- Symbols in Rust's own backtraces on QNX 8.0 (see [Rust](#rust)); `qnx-mac debug` has them.
- x86-64 QNX targets.
- Traces of one-shot runs: `qnx-mac trace` needs the persistent VM.
- Continuous coverage for Rust (`cargo --coverage-continuous` is refused: rustc has no option for
  `-fprofile-continuous`).
- UDP port forwards, and connections from QNX programs to the Mac: `vm forward` is TCP from the Mac
  to QNX only.
- Debugging with LLDB, which can't talk to QNX's `pdebug`; debugging uses the SDP's GDB.
- Seeing a program's output, and pausing it, when debugging from Zed (see
  [Debugging from an editor](#debugging-from-an-editor)).
- QEMU with Apple's hardware virtualization (HVF); QEMU currently emulates the CPU.
- Finding a serial device by its USB serial number instead of its path, and knowing whether the Mac
  sleeping or a USB hub resetting looks like an unplug to the bridge (not tried).

## License

Apache License 2.0; see [LICENSE](LICENSE) and [NOTICE](NOTICE). QNX is a trademark of BlackBerry
Limited. This project is not affiliated with or endorsed by BlackBerry or QNX.
