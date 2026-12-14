# AGENTS.md

Instructions for coding agents working on qnx-mac itself. To *use* qnx-mac to build and run a QNX
program, read [skills/qnx-mac/SKILL.md](skills/qnx-mac/SKILL.md) instead, and the reference in
[skills/qnx-mac/references/](skills/qnx-mac/references) that it names for the feature. [README.md](README.md)
is the reference for users.

## Project

qnx-mac builds QNX 8.0 aarch64le programs natively on Apple Silicon Macs. Stock Homebrew Clang and
lld compile and link against target files copied from the user's licensed SDP. The SDP's x86-64
host tools (Software Center, mkifs, mkqnximage, qcc) run in a `linux/amd64` container, and QEMU
runs QNX.

| Path | What it is |
| --- | --- |
| `bin/qnx-mac` | The CLI: `doctor`, `setup`, `build`, `run`, `trace`, `vm` (with `vm serial` and `vm forward`), `debug`, `core`, `cargo`, `editor`, `mcp`, `container`, `env` |
| `bin/qnx-gdb` | Symlink to `libexec/qnx-mac/qnx-gdb`, what an editor runs as GDB; it runs `qnx-mac debug --interpreter` |
| `bin/qnx-clang`, `bin/qnx-clang++` | Symlinks to `libexec/qnx-mac/qnx-clang`, the gcc-style compiler driver (mode from the name) |
| `bin/qnx-{ar,ranlib,strip,nm,objcopy,objdump,readelf}` | Symlinks to `libexec/qnx-mac/qnx-llvm-tool`, which runs the LLVM tool |
| `libexec/qnx-mac/config.sh` | Settings shared by every script, each one overridable from the environment |
| `libexec/qnx-mac/layout.sh` | Where qnx-mac's own files are, a checkout or an installation (Homebrew's): `QNX_MAC_STABLE_ROOT` from the package's `install.conf`, the container directory and the skill's folder; sourced by `config.sh` and, before it, by `bin/qnx-mac`; never read from the environment |
| `share/qnx-mac/VERSION`, `CHANGELOG.md` | The release (`qnx-mac --version`), and what each release changed ([Releases](#releases)) |
| `libexec/qnx-mac/watch-console.pl` | Follows QEMU's console log during `qnx-mac run` and prints the result |
| `share/qnx-mac/include/aarch64/atomic.h` | qnx-mac's replacement for the SDP's, whose inline assembly Clang rejects |
| `share/qnx-mac/include/setjmp.h` | Wraps the SDP's `<setjmp.h>` so that libc++'s `<csetjmp>` compiles with Clang; with `atomic.h`, the only files in that directory |
| `share/qnx-mac/qnx-mac.toolchain.cmake` | CMake toolchain file; `qnx-mac env` prints its path |
| `container/` | The tools image (`Dockerfile`), the SDP install (`install-sdp.sh`) and the target-file copy (`sync-target.sh`) |
| `libexec/qnx-mac/vm-run.pl` | Deploys into the persistent VM over SSH during `qnx-mac run` and prints the result |
| `libexec/qnx-mac/debug-sources.pl` | Chooses what to mount in the GDB container for a program's sources: in each root (the program's directory, the current one), the deepest directory that holds its sources and the program's directory's parent, never above the root, never a source's own directory; never as a root the home directory or above, a volume (the top of any disk), `/Users/Shared`, `/private` or `$TMPDIR`, by path, real path, or device and inode (`/System/Volumes/Data/...`); a source through a link out of the root as a file, or two or more through one link as the deepest folder that holds them, from its real path, when that may be a root; never a source in a dot-directory or `~/Library`, by path or real path; `..` in a path resolved in its text, only when that is the same file; with `HOME` empty, the user database's home directory; a file to copy, or a linked folder, as its real path, a tab and the path to mount it at |
| `libexec/qnx-mac/debug-input.pl` | Passes an editor's requests to GDB, interrupting it when it can't read them because the program is running (and, for the end of an MI session, only then: GDB's replies say so), and GDB's replies back, keeping GDB's last lines for a crash's message and making a GDB that crashed and stayed end, with a pause reported as SIGINT, a thread group's repeated start dropped, the program resumed after a lost thread or a late breakpoint trap, a lost interrupt sent again, `-thread-info` answered while the program runs (GDB answers only at the next stop, and VS Code then had no thread to pause), ended threads left out of GDB's thread lists (and told of again with `=thread-created` when QNX gives a new thread the id), and a program GDB started killed before the session ends (GDB would detach from it) |
| `container/gdb-session.sh` | Runs GDB in the container for `qnx-mac debug`, after finding the host name that reaches the Mac |
| `container/gdb-run.pl` | Runs GDB as its child under the container's init (never as PID 1, where a crash ends with 127 or hangs), and records the signal that ended it, for `qnx-mac debug`'s crash message |
| `container/gdb-hint.py` | GDB's Python at GDB's own prompt: after the program was resumed and GDB gave the prompt back with no stop, a `qnx-mac:` line on which thread to select when a thread ended; after a late breakpoint trap, a line that says to continue |
| `libexec/qnx-mac/cargo-runner` | The runner `qnx-mac cargo` gives cargo: runs each program with `qnx-mac run`, with the `PATH` `qnx-mac cargo` was started with (`QNX_MAC_USER_PATH`; cargo's has rustup's directory first), one boot at a time without a persistent VM, and records results for `--json` |
| `libexec/qnx-mac/cargo-summary.pl` | Builds `qnx-mac cargo --json`'s result from cargo's messages and the runner's results |
| `libexec/qnx-mac/profile-rustflags.pl` | Which of `[profile.dev]` and `[profile.release]` in the workspace's `Cargo.toml` set rustflags, which `qnx-mac cargo`'s remapping of std's sources would replace (it leaves the remapping out of those), and, for the profiles a command builds, which table's rustflags std gets in place of the remapping (for the warning); read as TOML 1.1, as cargo reads it, with a parser of its own that no comment, string or inline table fools, in time linear in the file's size |
| `tests/rust/` | The Rust project `tests/cargo.sh`, `target-tests.sh` and `debug-tests.sh` build with `qnx-mac cargo` |
| `libexec/qnx-mac/serial-bridge.pl` | `qnx-mac vm serial` and `qnx-mac serial`: the commands, and the helper that bridges a Mac serial device to a VM port, records, or replays; `SerialDevice.pm` opens a device (TIOCEXCL, termios, IOSSIOSPEED, the reset sequence), `Pcapng.pm` writes and reads recordings |
| `tests/fake-serial-qemu`, `tests/fake-serial-device`, `tests/fake-ssh-master` | For the serial and forward tests: a QEMU that serves the ports' sockets and plays the guest; a board made of a pseudo-terminal that can be unplugged; and an ssh connection master whose forwards really listen and relay TCP, and which can die, hang or refuse |
| `libexec/qnx-mac/vm-forward.pl` | `qnx-mac vm forward`: the saved list of forwards, the VM's ssh connection master that carries them (`ssh -O forward`/`cancel` of `-L 127.0.0.1:<port>:127.0.0.1:<guest port>`), the port checks on the Mac (`netstat -anv`, `lsof`, a bind) and the listener check on QNX (`netstat` over SSH); `vm start`, `vm stop` and `vm status` run its `apply`, `stop` and `status` |
| `libexec/qnx-mac/CoreStore.pm` | The core store (`QNX_MAC_CORE_STORE`, by default `$QNX_MAC_HOME/cores`): adding a crash's core with copies of its binaries and `info.json`, retention, ids and prefixes; shared by both `run` back ends and `core-store.pl` |
| `libexec/qnx-mac/core-store.pl` | `qnx-mac core`'s work: list, rm, export, pull's add, and show, which reads GDB/MI from `qnx-mac debug --interpreter mi2` |
| `libexec/qnx-mac/trace-json.pl` | `qnx-mac trace`'s converter: reads what `traceprinter` prints and writes the Chrome Trace Event Format (JSON) for ui.perfetto.dev, and the summary for `--json`; `tests/trace/traceprinter.txt` is its hand-written fixture |
| `libexec/qnx-mac/RunResult.pm` | Code shared by the two `run` back ends: JSON escaping, signal names, and the files that hold a program's output until the result is printed |
| `libexec/qnx-mac/Memcheck.pm` | `run --memcheck` for both back ends: reading librcheck's events (QNX's heap checker), symbolising their stacks with `llvm-symbolizer`, the `memcheck` JSON and text, the filter the run's script applies to the events on QNX, the exact-line filter for librcheck's lines on stderr, and UBSan's report lines (`ubsan`) |
| `share/qnx-mac/qnx/qnx-mac-slog.c` | qnx-mac's reader of QNX's system log, built with `qnx-clang` on first use (`slog_reader` in `bin/qnx-mac`) and run on QNX: each packet of the log on one line, with QNX's `libslog2parse`, the fields a program chooses in hexadecimal, so that no message can pass for another entry |
| `libexec/qnx-mac/Slog.pm` | QNX's system log for `qnx-mac log` and `run --log`: parsing what `qnx-mac-slog` prints, the filters, the text with control characters escaped, the JSON, and the capture of a run's entries (the reader's listing of the buffer sets before it, then the packets of the sets that weren't there) that both `run` back ends put in the run's script |
| `libexec/qnx-mac/VmKit.pm` | What the persistent VM keeps on its disk (UBSan's runtime, the log's reader), one directory per version: the QNX shell text that installs one, marks it used and removes the versions unused for 30 days, under a `mkdir` lock; shared by `vm-run.pl` and `log.pl`. Also `ssh_retry`, the test of an ssh call that failed before anything came back (255, with a transient error or nothing said), shared with `vm-forward.pl` (`vm_ssh_retry` in `bin/qnx-mac` is the same) |
| `libexec/qnx-mac/log.pl` | `qnx-mac log`: one SSH call to the persistent VM (`qnx-mac-slog`, installed there the first time), and for `--follow` and `--wait` `qnx-mac-slog -w`, which the remote shell kills when the connection's input ends; old entries that `-w` prints again are skipped |
| `libexec/qnx-mac/coverage-runtime` | Builds compiler-rt's profile runtime for QNX with qnx-clang (no CMake) from the llvm-project sources at the tag of Homebrew's Clang, a sparse, shallow clone fetched once per version (or `QNX_MAC_COVERAGE_SOURCES`), with `share/qnx-mac/coverage/qnx-profile-runtime.patch` unless the tag has it, into `$QNX_MAC_HOME/coverage/runtime/<version>` with compiler-rt's license; `QNX_MAC_COVERAGE_RUNTIME` names an archive to use instead. qnx-clang runs it at a link with `-fprofile-instr-generate`; `qnx-mac coverage runtime` and `cargo --coverage` too |
| `share/qnx-mac/coverage/qnx-profile-runtime.patch` | The C hunks, byte for byte, of the change to compiler-rt's profile runtime that the owner offers to LLVM (QNX as an ELF platform, its ELF headers and build-ID note, `posix_madvise()`); its CMake hunks are left out, and its header says why |
| `libexec/qnx-mac/Coverage.pm` | `run --coverage` for both back ends and `qnx-mac coverage`: what a binary holds of coverage (counters, mapping, runtime, a continuous build), the run's plan (`LLVM_PROFILE_FILE`, a user's that wins), the QNX shell text that sends the profiles back and the reader of it, the coverage directory (profiles, `binaries/<build ID>/`, the builds each program's path (its file's real path) had in `.qnx-coverage-builds`, each build's sources in `binaries/<build ID>/.sources`, what each profile is in `.qnx-coverage-profiles`, `coverage.profdata` of each program's latest build unless its file changed since it ran, the `.qnx-coverage` marker), the summary and report from Homebrew's `llvm-cov` |
| `libexec/qnx-mac/coverage.pl` | `qnx-mac coverage report` (text, functions, lcov, html, json, `--uncovered`) and `clean` |
| `libexec/qnx-mac/coverage-rustc` | The rustc wrapper `cargo --coverage` gives cargo as `build.rustc-workspace-wrapper`: `-C instrument-coverage` for the workspace's crates built for QNX |
| `tests/coverage/` | Code coverage's test programs: `covspike.c` and `covlib.c` (lines with `count:` comments: the count each must have), `check-counts.pl`, which compares llvm-cov's lcov with them, `with-build-id.pl`, which gives a macOS profile the build ID of the QNX binary it stands for, and `rust/`, a crate `tests/cargo.sh` tests with `--coverage` |
| `libexec/qnx-mac/memcheck.pl` | Prints `Memcheck.pm`'s result for an events file, for `tests/memcheck.sh` |
| `tests/log-host.sh`, `tests/log/`, `tests/log-probe.c`, `tests/log-compare.pl`, `tests/log-shim.c` | `qnx-mac log` with fake ssh and `qnx-mac-slog` on what the reader printed in the VM of QNX's services and `log-probe.c`, which writes slog2 entries at every severity, on several lines, with control characters, through `syslog()` and from a child, with `--daemon` children that leave its process group, `--flood` more than a one-shot run brings back, `--children` short-lived processes, `--names` buffer sets whose names hold newlines, tabs and dots, and `--forge` messages that try to pass for other processes' entries; `vm-tests.sh` and `target-tests.sh` run it on QNX, `log-compare.pl` checks the entries against `slog2info -n` there, and `log-shim.c`, preloaded into the reader there, stands in for libslog2parse with packets and failures that slogger2 can't be made to give |
| `tests/mcp-golden.sh`, `tests/mcp-cli.sh` | Write `mcp/tests/golden/` from the real `bin/qnx-mac` with fakes; test `qnx-mac mcp` with a fake cargo |
| `tests/` | Test scripts, the programs that run on QNX (`gonogo.c`, `gonogo.cpp`, `gonogo-shared.*`, `gonogo-atomic.c`, `sockets.c`, `vm-probe.c`, `trace-probe.c`, `forward-probe.c`, `memerr.c` and `ubcheck.c`, one memory bug or undefined behaviour per mode, `debug/`), `memcheck/`, librcheck's events recorded from `memerr.c`, with the program's addresses as placeholders `tests/memcheck.sh` fills in, `fake-docker`, `vscode-dap.pl`, the Debug Adapter Protocol client with which `vscode-core.sh` and `codelab-debugging.sh` drive VS Code's C/C++ extension, `debug-late-trap.py`, which `debug-tests.sh` runs for a breakpoint two threads reach at once, `debug-crash.py`, which sets off GDB's internal error for it, `debug-flake.py`, which tells it which crashes of GDB to run a session again for, and `debug-end.py`, which ends MI sessions in each way for its checks of qnx-mac's kill at the end of a session |
| `tests/editor/` | Programs that `tests/editor.sh` checks with clangd: a pulse, a resource manager, ABI checks |
| `tests/cmake/` | The project `tests/cmake.sh` builds with the toolchain file |
| `share/qnx-mac/templates/` | The `qnx-mac new` templates (0BSD, so generated projects take any license), and `common/`, the files every project gets; their `README.md` explains placeholders and manifests |
| `libexec/qnx-mac/new-project.pl` | `qnx-mac new`: checks the name, writes a template's files with its placeholders replaced, configures with CMake, runs `qnx-mac editor`, prints the result |
| `libexec/qnx-mac/skill-install.pl` | `qnx-mac skill install\|uninstall\|status`: links `skills/qnx-mac` into `~/.claude/skills` and `~/.agents/skills`, or zips it for Claude Desktop and claude.ai, with the zip's short description from `share/qnx-mac/skill-zip-description.txt`; `status` reads Claude Code's configuration (never runs `claude`) for a qnx-mac MCP server that serves the skill too |
| `examples/hello/` | A small program and Makefile |
| `skills/qnx-mac/` | The Agent Skill for using qnx-mac: `SKILL.md` (finding the CLI, the setup check, build, run and the JSON, exit statuses, a map of the references) and `references/<topic>.md`, one per feature; `.claude/skills/` and `.agents/skills/` link to it, and `qnx-mac skill install` links it into the user's skills folders or zips it |
| `tests/install.sh` | qnx-mac installed as the Homebrew formula installs it, in a scratch prefix shaped like Homebrew's (never with brew or in `/opt/homebrew`): the paths each writer puts in users' files, a version upgrade and cleanup, `--version`, doctor's update checks, `uninstall`; `tests/release.sh` checks that the version agrees everywhere |
| `tests/skill.sh` | The skill's frontmatter against the Agent Skills specification, and its links; `qnx-mac skill` in scratch home directories |
| `tests/doc-links.sh` | Every relative link and `#anchor` in README.md, AGENTS.md, CLAUDE.md, `docs/`, the skill and the templates' README leads to a file and a heading that exist |
| `mcp/` | The MCP server (`qnx-mac-mcp`), a Rust crate that `qnx-mac mcp` builds and runs (an installation comes with it built, as `libexec/qnx-mac/qnx-mac-mcp`), which also serves `skills/qnx-mac` over MCP's skills extension (`src/skills.rs`), and removes its client entries for `qnx-mac uninstall` (`src/uninstall.rs`); `mcp/tests/fake-qnx-mac` is the stand-in its tests drive it with, `mcp/tests/golden/` the JSON of the real `bin/qnx-mac` |
| `docs/mcp.md` | The MCP server's design: protocol, clients, tools, debug sessions, tests |
| `docs/rust-style.md` | The house style for Rust code, with the crate's lint table and checks |
| `docs/codelabs/message-passing.md`, `docs/codelabs/message-passing/` | The message-passing codelab (a server and a client with `name_attach()`, `MsgSend()`, `MsgReceive()`, `MsgReply()`, `MsgError()` and a pulse, then a trace), and its finished code, a CMake project as `qnx-mac new` lays one out, which `tests/codelab-message-passing.sh` builds and runs on QNX |
| `docs/codelabs/resource-manager.md`, `docs/codelabs/resource-manager/` | The resource manager codelab (`/dev/memo` with `resmgr_attach()`, the dispatch and iofunc layers, `read()` and `write()` handlers, used with `echo`, `cat` and a C program, and why attaching a path needs root), and its finished code, which `tests/codelab-resource-manager.sh` builds and runs on QNX |
| `docs/codelabs/debugging.md`, `docs/codelabs/debugging/`, `tests/codelab-debugging.sh` | The debugging codelab: a crash and its core, librcheck, GDB in VS Code and on the command line, a kernel trace, code coverage, on `tally` (`start/` holds its planted bugs, the folder the fixed project); the test follows it on QNX, checks each bug as the codelab shows it and gone after its fix, and that every C and CMake block of the codelab is in the code it runs |
| `docs/codelabs/rust.md`, `docs/codelabs/rust/`, `tests/codelab-rust.sh` | The Rust codelab, its finished code (a Cargo project: a client and a server thread that talk through QNX message passing), and the test that runs that code on QNX and checks the outputs the codelab shows |
| `docs/codelabs/ai-agents.md`, `docs/codelabs/ai-agents/` | The codelab on developing for QNX with an AI coding agent (the MCP server and skill in Claude Code and Claude Desktop), its starting project `start/` (a crash and a leak for the agent to find) and `finished/`, as its recorded sessions left it; `tests/codelab-ai-agents.sh` checks both on QNX |

For clangd in your editor while working on this repository, run `bin/qnx-mac editor` at its root
once. The `.clangd` it writes holds paths to your target files, so `.gitignore` keeps it out.

## Rules

- **Never run `qnx-mac setup`** unless the person asks, and then only with `--sync-only`. A full
  setup asks for the person's myQNX email and password. Never ask for, type or handle those
  credentials or a license key. If a task needs a fresh SDP install, tell the person to run it.
- **No QNX software goes in this repository**: no SDP headers, libraries or binaries, no target
  files from `~/.qnx-mac/qnx800`, no license serials or keys, and no setup logs. Don't look inside
  the license files in the `qnx-mac-sdp` volume (`/home/qnxdev/.qnx` in the container).
- **Don't disassemble, patch or decompile QNX binaries** (qcc, mkifs, the libraries). The QNX
  license forbids it. Match qcc's behaviour by comparing outputs (`qcc -v`, `qcc -dM -E`), as
  `tests/abi-check.sh` does.
- Scripts run under macOS's `/bin/bash` 3.2, not a newer Homebrew bash:
  - no associative arrays, `mapfile`, `${var,,}` or `|&`;
  - under `set -u`, expand an array that may be empty as `${arr[@]+"${arr[@]}"}`;
  - `source <(...)` doesn't work; write to a file or use `eval`;
  - quotes inside `${var//pattern/replacement}` behave differently from bash 4 and later, so test
    the result or use `sed`.
- macOS ships BSD tools: `sed -i ''` edits in place, and there's no GNU `timeout`. When bash isn't
  enough, use Perl, as the existing scripts do.
- Under `set -o pipefail`, don't pipe into `grep -q` (it exits early and the writer fails with
  SIGPIPE). Capture the output in a variable first.
- Every script passes `shellcheck` with the repository's `.shellcheckrc`.

## Checks

Run these before you finish a change. All take a few seconds except `target-tests.sh`.

```sh
shellcheck bin/qnx-mac libexec/qnx-mac/qnx-clang libexec/qnx-mac/qnx-llvm-tool libexec/qnx-mac/qnx-gdb \
  libexec/qnx-mac/cargo-runner libexec/qnx-mac/config.sh libexec/qnx-mac/layout.sh libexec/qnx-mac/coverage-runtime \
  libexec/qnx-mac/coverage-rustc container/*.sh tests/*.sh mcp/tests/clients/*.sh
perl -c libexec/qnx-mac/watch-console.pl
perl -c libexec/qnx-mac/vm-run.pl
perl -c libexec/qnx-mac/debug-sources.pl
perl -c libexec/qnx-mac/debug-input.pl
perl -c container/gdb-run.pl
perl -c libexec/qnx-mac/cargo-summary.pl
perl -c libexec/qnx-mac/profile-rustflags.pl
perl -Ilibexec/qnx-mac -c libexec/qnx-mac/memcheck.pl
perl -Ilibexec/qnx-mac -c libexec/qnx-mac/coverage.pl
perl -c tests/coverage/check-counts.pl
perl -c tests/coverage/with-build-id.pl
perl -Ilibexec/qnx-mac -c libexec/qnx-mac/trace-json.pl
perl -Ilibexec/qnx-mac -c libexec/qnx-mac/core-store.pl
perl -c libexec/qnx-mac/new-project.pl
perl -c libexec/qnx-mac/skill-install.pl
perl -Ilibexec/qnx-mac -c libexec/qnx-mac/serial-bridge.pl
perl -Ilibexec/qnx-mac -c libexec/qnx-mac/vm-forward.pl
perl -Ilibexec/qnx-mac -c libexec/qnx-mac/log.pl
perl -c tests/log-compare.pl
perl -c tests/fake-serial-qemu
perl -c tests/fake-serial-device
perl -c mcp/tests/fake-qnx-mac
perl -c mcp/tests/mi/record-qnx-mac
perl -c tests/vscode-dap.pl
/bin/bash tests/driver-args.sh   # driver argument handling; needs LLVM and the target files
/bin/bash tests/cli.sh           # setup, build, container with a fake docker
/bin/bash tests/trace-json.sh    # qnx-mac trace's converter on a hand-written traceprinter fixture
/bin/bash tests/log-host.sh      # qnx-mac log with fake ssh and qnx-mac-slog on recorded output; ten seconds
/bin/bash tests/memcheck.sh      # run --memcheck's reading of librcheck's events, recorded; needs LLVM and the target files
/bin/bash tests/coverage.sh      # the coverage runtime (with QNX_MAC_COVERAGE_SOURCES, an llvm-project checkout; skipped
                                 # without it), the driver's link of it (of a stand-in without it), the receiver, coverage
                                 # report and clean; needs LLVM and the target files
/bin/bash tests/run-host.sh      # qnx-mac run and vm with fake docker, QEMU, ssh and scp
/bin/bash tests/editor.sh        # qnx-mac editor: clangd --check finds no errors; needs the target files
/bin/bash tests/debug-host.sh    # qnx-mac debug with fake docker, QEMU and ssh; needs LLVM and the target files
/bin/bash tests/cmake.sh         # the CMake toolchain file; skipped if cmake isn't installed
/bin/bash tests/new.sh           # qnx-mac new: every template generated, built, read by clangd; needs the target files
/bin/bash tests/cargo.sh         # qnx-mac cargo, with fakes, then real std builds (a minute or two); skips those without rustup and rust-src
/bin/bash tests/mcp-cli.sh       # qnx-mac mcp build, serve and install, with a fake cargo
/bin/bash tests/mcp-golden.sh    # qnx-mac's JSON for the MCP server: fails if mcp/tests/golden changed; needs LLVM and the target files
/bin/bash tests/serial-host.sh   # vm serial, recording and replay with a fake QEMU and fake boards; a few minutes
/bin/bash tests/forward-host.sh  # vm forward with a fake ssh master that relays TCP; needs curl; a minute and a half
/bin/bash tests/skill.sh         # the skill's frontmatter and links, qnx-mac skill install, uninstall and status; a few seconds
/bin/bash tests/doc-links.sh     # every relative link and #anchor in the Markdown documents resolves; a second
/bin/bash tests/install.sh       # qnx-mac installed as the Homebrew formula does, in a scratch prefix: the paths it
                                 # writes, --version, doctor's update checks, uninstall; needs LLVM and the target files
/bin/bash tests/release.sh       # VERSION, mcp/Cargo.toml, CHANGELOG.md and --version agree; a second
```

These need the installed SDP (`bin/qnx-mac doctor` shows all `ok`). Run them when you change the
drivers, `qnx-mac run`, the container or the image:

```sh
/bin/bash tests/abi-check.sh     # every ABI macro matches qcc's, for C and C++
/bin/bash tests/target-tests.sh  # the gonogo programs, sockets, run --log, --memcheck and UBSan (tests/memcheck.sh --target),
                                 # run --coverage's counts (tests/coverage.sh --target, with QNX_MAC_COVERAGE_SOURCES) pass on
                                 # QNX in QEMU, with or without a persistent VM: run coverage.sh --target in both kinds
/bin/bash tests/vm-tests.sh      # the persistent VM on real QNX: deploys, timeouts, vm shell, qnx-mac log, serial ports; a few minutes
/bin/bash tests/trace-tests.sh   # qnx-mac trace on real QNX, in a VM of its own: threads, priorities, --max-mb, --ring, --seconds; a few minutes
/bin/bash tests/debug-tests.sh   # qnx-mac debug on real QNX: GDB, attach, core, MI and DAP, cleanup; a few minutes
/bin/bash tests/debug-restart.sh # qnx-mac debug after vm stop, a pause and vm start, and after a rebuild, on real QNX; about seven minutes
/bin/bash tests/debug-stress.sh  # optional, with a VM up: how often the SDP's GDB crashes in concurrent MI sessions under load
/bin/bash tests/vscode-core.sh   # VS Code's core and debug configurations, Pause, a breakpoint added while running and one in a short-lived thread (tests/debug/spin.c), through the C/C++ extension's adapter; skipped without it
/bin/bash tests/codelab-message-passing.sh  # the message-passing codelab's finished code, its ctest and the outputs it shows, on QNX in a VM of
                                 # its own; also when you change the codelab; needs CMake; about two minutes
/bin/bash tests/codelab-resource-manager.sh  # the resource manager codelab's finished code, its ctest and the outputs it shows, on QNX in a
                                 # VM of its own; also when you change the codelab; needs CMake; about a minute
/bin/bash tests/codelab-debugging.sh # the debugging codelab on QNX, in a VM of its own: each bug as it shows it, then gone; VS Code's
                                 # steps skipped without the C/C++ extension, coverage's without QNX_MAC_COVERAGE_SOURCES; four minutes
/bin/bash tests/codelab-rust.sh  # the Rust codelab's finished code on QNX, in a VM of its own: run, test, a panic, GDB, and with
                                 # QNX_MAC_COVERAGE_SOURCES coverage; two minutes
/bin/bash tests/codelab-ai-agents.sh  # the AI-agent codelab's projects on QNX, in a VM of its own: the crash and its core, the leaks, the finished tests, coverage (with QNX_MAC_COVERAGE_SOURCES); two minutes
make -C examples/hello && bin/qnx-mac run examples/hello/hello
```

With an ESP32-style board plugged in, and only when the person says which device is theirs, the
serial bridge's opt-in hardware test (no VM needed; never open any other `/dev/cu.*` device):

```sh
QNX_MAC_TEST_SERIAL_BOARD=/dev/cu.<their board> /bin/bash tests/serial-board.sh
```

For the Rust code in `mcp/`, run these in `mcp/` whenever you change it; the
reasons are in [docs/rust-style.md](docs/rust-style.md#checks). None of them needs
QNX.

```sh
cargo fmt --check
cargo clippy --all-targets --all-features --locked -- -D warnings
cargo test --locked                          # unit tests, fake qnx-mac, MCP client test
RUSTDOCFLAGS="-D warnings" cargo doc --no-deps --locked
cargo +1.92 check --all-targets --locked     # the oldest supported Rust; skip if not installed
```

With the installed SDP, when you change `mcp/` or anything it calls (`run`, `vm`, `debug`):

```sh
QNX_MAC_MCP_E2E=1 cargo test --locked --test e2e -- --test-threads=1   # in mcp/; a few minutes, one VM
```

Only one QNX virtual machine runs at a time, per `QNX_MAC_HOME`. If `qnx-mac run` says the VM is
busy, wait for the other run to finish; don't kill its QEMU. `tests/vm-tests.sh` and
`tests/debug-tests.sh` start and stop their own persistent VM and refuse to run if one is already up;
`tests/trace-tests.sh` starts and stops one in a `QNX_MAC_HOME` of its own, under `build/tests/trace`.

When a test fails, fix the code, not the test, unless the test is wrong. A new behaviour or a fixed
bug gets a case in the matching test script. Check that the case fails without the change.

## Changing behaviour

- qnx-mac runs from a checkout and from an installation. The Homebrew formula (the tap
  [aacruzgon/homebrew-qnx-mac](https://github.com/aacruzgon/homebrew-qnx-mac)) installs `bin/`,
  `libexec/qnx-mac/` and `share/qnx-mac/` side by side in a version's Cellar folder, with
  `container/` as `libexec/qnx-mac/container`, `skills/` and `examples/` in `share/qnx-mac/`, the MCP
  server built as `libexec/qnx-mac/qnx-mac-mcp`, and `libexec/qnx-mac/install.conf`; nothing else
  (no `tests/`, `docs/` or `mcp/` sources). Find those through `layout.sh`'s variables, never as
  `$root/container` or `$root/skills`. A path that qnx-mac writes into a user's file, or prints for
  one (`editor`, `env`, `mcp install`, `new`, `skill install`, `cargo --print-config`, the drivers'
  `-isystem`), or gives a process that may outlive an upgrade (`mcp serve`'s `--qnx-mac`, and the
  skill's folder the server reads), names `QNX_MAC_STABLE_ROOT`, never `$root`: in Homebrew's
  installation `$root` is the Cellar folder, which `brew cleanup` deletes after an upgrade, and the
  stable root is the opt prefix. A command's own run may use `$root` (`cargo`'s configuration for the
  cargo it starts). A new writer gets a case in `tests/install.sh`, and a change to the installed
  layout goes into the formula and `make_prefix` there together.
- `qnx-mac uninstall` removes only what it found and listed in the same run, and only folders that
  hold nothing but what qnx-mac writes there, by the allow-lists of names in `UNINSTALL_OURS` in
  `bin/qnx-mac` (a new file or folder that qnx-mac writes in its home goes into them, or uninstall
  leaves the folder as `manual`); a core store entry is a folder with its `info.json`. A folder that
  holds anything else, or another item's folder (a core store set inside `vm`), stays whole, named
  with what is in the way. `QNX_MAC_HOME` itself goes only when it is named `.qnx-mac` and nothing
  else is left in it; an image or volume that `QNX_MAC_IMAGE` or `QNX_MAC_VOLUME` names only when it
  has the default name or setup's label (`qnx-mac.context`, `qnx-mac.sdp`). The SDP's volume holds
  the person's license activation and is asked about separately. Never run it, or `qnx-mac-mcp
  uninstall`, without a scratch `HOME`, a scratch `QNX_MAC_HOME`, fake docker first on `PATH` and no
  real `claude` or `codex` on it, as `tests/install.sh` does.

- When you change a command, option, exit status or JSON field, update the usage text in
  `bin/qnx-mac`, the tables in `README.md`, and the skill in the same change: `skills/qnx-mac/SKILL.md`
  for building, running and the run result, and the feature's `skills/qnx-mac/references/<topic>.md`
  (with its row in SKILL.md's map of the references when what it covers changes). The skill's
  frontmatter stays within the Agent Skills specification (a description of at most 1024 characters,
  valid YAML), which `tests/skill.sh` checks.
- Every command takes `-h` and `--help` (also with `--json`): its part of the usage on standard
  output, exit 0, and nothing run, written or started (`tests/cli.sh` checks each with fakes that
  fail when called). `command_usage` in `bin/qnx-mac` cuts that part from `usage` by its entries'
  first words, so a new command or subcommand needs an entry there; a command whose arguments are
  all its own goes in the `command_help` list before the dispatch, and one that takes a program or
  passes arguments on handles `-h` in its own parser, before the program, so that one after it stays
  the program's. An option's value is its value, `-h` included (`command_help` skips the values of
  the options the usage shows with `<value>` or a choice such as `mi2|dap`): `log --program -h` is a
  name, as the MCP server may pass it. So a command checks each value before its first step (a
  container, a build, a login, a directory or file written): `setup --package -h` and `mcp install
  --client -h` are refused with nothing run, which `tests/cli.sh` checks.
- `--json` output is an interface for scripts and agents: add fields rather than renaming or
  removing them. It must stay valid JSON for any program output, including invalid UTF-8 and
  control characters.
- `qnx-mac run` exits with the program's status, or 124 (timeout), 125 (QEMU stopped) or 126
  (qnx-mac couldn't run the program), in a one-shot boot and in a persistent VM alike. Keep those
  three meanings. A program that a stop signal stops (SIGSTOP, SIGTSTP, SIGTTIN, SIGTTOU) is ended
  with its group as soon as it stops, even if something (a child of its own) would continue it later,
  and reported as killed by that signal: 128 + QNX's number, `signal_source` `stop`, and a line on
  standard error. QNX's ksh returns 0 from
  `wait` for a stopped job and names the signal only in `jobs -l` (pdksh's messages), which
  `stop_status_script` in `bin/qnx-mac` reads, in both kinds of run. SIGINT, SIGTERM and SIGHUP
  give 130, 143 and 129, after the program has been stopped (on QNX too), with exactly one JSON
  result. A standard output whose reader is gone gives
  141, as SIGPIPE would: at the first write that fails without `--json` (the program is stopped),
  or when the result can't be printed with it. The helpers run in the background so that
  the traps run at once (`run_wait`); don't put redirections on a function call whose command may
  outlive it, since bash 3.2 lets the command inherit the descriptors they replace.
- An ssh call to the VM that failed before anything came back may be tried again only if running
  it twice is safe: QEMU's user network resets connections opened at the same instant (a backlog of
  one), and ssh at `LogLevel=ERROR` prints nothing for a reset, before or after its command started
  (`Connection reset by` and `Connection closed by` are INFO). A run's own command never runs twice:
  each attempt starts with `mkdir` of a claim beside the run's directory (`<remote dir>.claim.run.<n>`,
  never in it: the program works there), and a failed one is tried again only when a new connection
  can make that claim itself (`claim_attempt` in `vm-run.pl`); the copies back after the program
  (core, librcheck's events, the log, the profiles) are claimed the same way
  (`<remote dir>.claim.<step>.<n>`). No step removes its claim, since a check would then take a
  finished step for one that never started: the run's last ssh call removes them. The run's own
  command removes its claims as it ends, but after the run's directory: without it no attempt can
  start the program (`cd` fails), and a check that finds neither takes the attempt for one that
  started. The command can end between the check's tests, so a claim the check made counts only if
  the run's directory is still there after it, and one that was there (`mkdir`: File exists) is
  never "unclaimed". So a run that ends well, with no step after it, makes no connection after its own.
  A claim that can't be made (a full or read-only `/tmp`) ends the attempt with `mkdir`'s reason
  (`<token> unclaimed ...`), which the run reports.
  A run is never started twice, unless the program itself removes qnx-mac's claim directories beside
  its run directory (`<remote dir>.claim.run.*`).
  `debug`'s start of `pdebug` is claimed with its mark (`/tmp/qnx-mac-<hex>.pdebug`, a directory), so
  that a start that QNX's sshd took up late is never left running as root: the attempt writes its own
  pid in the mark and only then starts `pdebug` (`exec`), unless the mark holds `stop`, which a kill
  that finds the mark but no pid makes first (`debug_kill_marked`).
  One case stays open, in README: an attempt that sshd starts only after every check and cleanup
  connection failed (about ten seconds) runs once, after the run's 126, whose error then ends with
  "it may still start in the VM: run qnx-mac vm stop before running it again".
  An interactive `vm shell` and its `--` command are never tried again.
- The persistent VM's state is `$QNX_MAC_HOME/vm/persistent/state`, one `key=value` per line (`state`:
  `starting`, `running` or `stopping`; `pid`, `started`, `owner` and `owner_started` while starting,
  `ssh_port`, `ssh_user`, `ssh_key`, `known_hosts`, `image`, `console`). A `starting` state whose
  owner is gone is stale. `vm_start_program` in `bin/qnx-mac` starts a program in the VM, for a
  later `qnx-mac debug`. Sourcing `bin/qnx-mac` defines its functions without running a command, which
  the tests use.
- `qnx-mac debug` exits with GDB's status, or 126 if the session couldn't start. A crash of GDB, which
  `container/gdb-run.pl` records, gives 128 + the signal's number (134, 139) and a `qnx-mac: GDB crashed`
  message on standard error, and with MI on standard output too, as console records (`~`), which VS Code
  shows: GDB runs under `docker run --init` with `TINI_KILL_PROCESS_GROUP=1`, never as the container's
  PID 1. With MI, a GDB that reported a fatal error gets a line of input and, if it is still there 3
  seconds later, the end of its input, so that the session ends by itself. A SIGINT that reaches GDB as it ends the session crashes it:
  `debug-input.pl` sends one only while the program runs and no interrupt is on its way (and again
  every 3 seconds while an interrupt hasn't stopped the program: GDB loses one now and then; never two
  within 3 seconds before a stop, whoever asked, since two at once make GDB give up the program, so the
  reply side sends every SIGINT of an MI session), and never
  after GDB's reply to the `kill` it sends before the end of a session for a program GDB started (the
  SDP's GDB detaches from one at `-gdb-exit` or the end of its input): one that the editor's last
  command to start or attach started (`-exec-run`, `run`, `start`, `starti`), never one attached to
  (`--attach`, `-target-attach`, `attach`) or detached from. It must leave
  nothing behind however it ends: the program and `pdebug` on QNX, the container and its ssh, while the VM stays up. Under `--interpreter`, standard output belongs to the protocol: no progress on it.
  `pdebug` gives the first client root on QNX, so its port is never opened on the Mac: GDB reaches it
  with `target qnx | ssh -W` from its own container, with a copy of the VM's key mounted read-only.
  No file is bind-mounted by itself, in `debug` or `setup`: after a rebuild, an editor's save or `vm
  start` (a new `known_hosts`) has replaced a file, a container runtime (OrbStack) can give the next
  container the file as it was: the removed one, shown as deleted inside (`ls`: `-?????????`; ssh:
  "No ED25519 host key is known"), or none, and docker refuses the mount ("bind source path does
  not exist"). Mount a copy in a directory new to the runtime (`debug_mount_copy`, the session's
  directory, removed with it), or a directory that is never replaced itself: qnx-mac's `container/`,
  the target files, the Rust toolchain's, one-shot `run`'s `$QNX_MAC_HOME/vm` (its `payload` and
  `image-files` inside are made anew for each run), `qnx-mac container`'s `$PWD`, and `debug`'s
  project directory (never a source's own directory, which `rm -rf build` and a build replace). What
  was replaced (a new file) inside a mounted directory was always seen as it is now after a pause: 0
  of 12 one-shot runs with a rebuilt program, 0 of 7 containers, after pauses of up to four
  minutes; and with the program's directory removed and built again in a 180 s pause between `vm
  stop` and `vm start`, the first session failed 3 of 3 with that directory mounted and passed 8 of
  8 with the folder above it
  (`tests/debug-restart.sh`). A source written in place (the same inode, as some editors save) was
  seen as it is in 30 of 30 sessions (GDB's `list`, on `/Volumes/P7` and the internal disk); under
  `$TMPDIR` an audit saw files written in place stay stale for minutes in new containers. The image
  builds read files the Mac wrote a moment before, and in loops of one-shot runs under `$TMPDIR` a
  container now and then saw them as they were: mkqnximage built the last run's snippets into the
  image, and QNX booted the last run's script (6 of 80 runs in an audit, 1 of 248 in a second set).
  A snippet rewritten in place showed its earlier modification time (mkqnximage, which copies a
  snippet only when its copy is older, kept its copy; the clocks were 0.07 s apart), and one in a
  directory made anew its earlier bytes (1 of 80, a second after the Mac wrote it). So an image
  build gets the SHA-256 of each file qnx-mac wrote for it on its standard input (`image_manifest`;
  never a file, and never an argument, which Linux caps at 128 KiB, about 800 `--file` files with long
  names) and waits until it sees them as written (`VM_BUILD_SCRIPT`), and the watcher stops a
  one-shot run whose console shows another run's start marker (126) rather than waiting for its
  timeout. Since then 0 of 240 runs failed, and in 17 of their builds the first check found a file
  as it was before and the next, 0.2 s later, as written: where the log named it, the run's script
  in the payload in 7 of 8, which mkqnximage reads seconds later, so that it was mostly current by
  then. Give any other container that reads files qnx-mac has just written the same check.
- The MCP server's tool names, parameters and output fields are an interface, like `--json`: add
  rather than rename or remove, and update [docs/mcp.md](docs/mcp.md) in the same change. The server
  reads `bin/qnx-mac`'s `--json` output, so a change to that output updates the golden files in
  `mcp/tests/golden/` too.
- The MCP server serves `skills/qnx-mac` as `skill://qnx-mac/SKILL.md` and its references (SEP-2640,
  `mcp/src/skills.rs`), so the skill's text reaches agents through the server too: keep its links
  relative and inside the skill, no symbolic link in its folder (the server then serves none of
  it), and each file under 100 KB and the whole under 400 KB, which `tests/skill.sh` checks: Claude
  Code's documented limits for the skills Anthropic scans (some connectors'), which a server added
  with `claude mcp add` isn't held to but which the skill keeps within anyway. The server serves
  only `SKILL.md` and `references/*.md`, as the zip holds; anything else in the folder is ignored,
  but a link or unreadable file anywhere in it still stops the skill from being served.
- `qnx-mac vm serial`'s ports are fixed: port N is `/dev/serN` on QNX, its QEMU socket
  `serial/N.sock` relative to `$QNX_MAC_HOME/vm/persistent` (macOS limits socket paths to 104 bytes),
  and the virtio devices come after the disk, network and RNG, whose slots the image's driver lines
  name. A port's helper holds `N.lock` (flock) for its life; that lock, not the state file, says
  whether the port is taken. A bridge never touches DTR or RTS unless `--reset` or `vm serial reset`
  asks. Recordings are the user's data: never overwrite one, never commit one (`*.pcapng` is ignored).
- `qnx-mac vm forward`'s saved list is `$QNX_MAC_HOME/vm/persistent/forwards`, one forward per line
  of `key=value` words (`proto=tcp address=127.0.0.1 host_port=N guest_port=N created=<epoch>`),
  replaced atomically under `forwards.lock`; it outlives the VM, and `vm start` applies it after SSH
  answers; a line that isn't one qnx-mac writes (another address, say) is ignored, never applied.
  The VM's sshd carries the forwards (the owner chose `ssh -L` over QEMU's `hostfwd`, whose backlog
  of one broke browser page loads; docs/design/forward.md): one ssh master per VM, with
  `vm_ssh_options` (never the user's `~/.ssh/config`), its control socket `control/fwd.sock` relative
  to `$QNX_MAC_HOME/vm/persistent` like the serial sockets, in a `control/` directory of mode 700
  that each `vm start` makes anew and `vm stop` removes: the socket gives root on QNX. A forward
  always binds `127.0.0.1` on the Mac, given explicitly (never an empty or `*` address, and
  `GatewayPorts=no`): that bind is the safeguard, and there is no option to open one to the network.
  Every ssh call has a time limit, and every path of `vm forward --json` ends in one JSON object; a
  forward is `active` only when `lsof -p` shows the master listening on its port (macOS gives netstat
  no sockets at all in a process forked from an ad-hoc-signed program, such as the locally built MCP
  server, so a netstat with no rows means "unknown", with a warning, never "no listeners"), and `rm`
  checks that the port closed. `vm status` only reports: no lock, and it never starts, ends or
  signals a master or removes its files; `vm forward list` restores forwards, so it isn't read-only.
  There is no QMP socket. `-monitor none` and `restrict=on` stay (UDP forwarding and a way from QNX
  to the Mac would need `restrict=off`, which the owner declined).
  `vm forward` exits 0, 1 when it couldn't, 2 for a usage error; its `--json`, and `forwards` in `vm
  start` and `vm status`, are interfaces like `run --json`.
- A crash's core file is the user's data, and holds the process's memory: it goes only to the store,
  `QNX_MAC_CORE_STORE` (`$QNX_MAC_HOME/cores`; mode 700, outside every project), never into a
  repository, a log or a test's output. Tests never write to the user's core store: each one that can
  crash a program sets `QNX_MAC_CORE_STORE` to a store of its own and checks that the user's is
  unchanged at its end. Both images restart `dumper` from
  `/system/etc/qnx-mac/dumper.sh` (`vm_dumper_script`), keeping the running dumper's options and adding
  `-I -H 128M`; the script is part of the persistent image's fingerprint. `run --json`'s `core` and
  `signal_source`, and `core`'s JSON, are interfaces like the rest. `qnx-mac core` exits 0, 1 for an
  id that names no kept core or several, or 126; `core debug` with GDB's status. `qnx-mac debug --core`
  refuses a program whose build ID isn't the core's (126) unless `--force`.
- `run --memcheck` runs the program with QNX's librcheck preloaded and reports what it found:
  `memcheck` and `ubsan` in `run --json` (and `cargo --json`'s `memcheck`) are interfaces like the
  rest, built in `libexec/qnx-mac/Memcheck.pm`. The exit status stays the program's; only
  `--memcheck-status <n>` (1 to 123, never one of qnx-mac's own) replaces a 0 that came with
  findings. The variables are the program's alone (assignments before the command in the persistent
  VM, `/system/bin/env` as it becomes the program in a one-shot boot); a user's `LD_PRELOAD` goes after
  `librcheck.so`, and their `--env MALLOC_...` wins. Set `MALLOC_ACTION` only for `--memcheck=abort`:
  librcheck drops its stacks whenever it is set; stacks are 20 frames deep (`MALLOC_EVENTBTDEPTH`,
  `MALLOC_TRACEBTDEPTH`), and `--memcheck=leaks` turns `MALLOC_CKACCESS` and `MALLOC_CKALLOC` off. A
  crash's signal that librcheck caught (code 15) is the run's status, not the `SIGABRT` its handler
  ends the program with (`signal_source` `memcheck`); errors whose stack reaches libunwind or libubsan
  before the program's code are librcheck's own, left out and counted (`internal_error_count`).
  UBSan's reports are read only for a program or `--file` file that needs `libubsan.so.1`. The events file comes back after the program, without
  the per-call events, over SSH (at most 16 MB) or over the console (at most 1 MB); a missing or cut
  file is reported in `memcheck.error`, never fatal. Like a core, the file may hold the program's data
  (addresses, sizes): it is removed from QNX however the run ends and never kept on the Mac. The
  stderr filter removes only the exact lines librcheck's settings produce. UBSan's runtime
  (`libubsan.so.1`, `libstdc++.so.6`) is installed from the target files when the program needs it,
  in the persistent VM once, under `/data/qnx-mac/lib/<checksum>` (`VmKit.pm`: a version is removed
  only once it has gone unused for 30 days, as the reader's are); it never goes into the repository.
  The parser's fixtures hold only librcheck's event text recorded from `tests/memerr.c`: addresses,
  sizes and QNX library paths.
- `run --coverage` brings back the profiles of Clang's source-based coverage (`Coverage.pm`):
  `coverage` in `run --json` and `cargo --json`, and `qnx-mac coverage report --format json`, are
  interfaces like the rest. The exit status stays the program's. The program alone gets
  `LLVM_PROFILE_FILE`, in a directory of the run's own on QNX (`%m`, or `%c%m` for
  `--coverage-continuous`, which a binary built without `-fprofile-continuous` doesn't get: QNX's
  runtime would write nothing), removed however the run ends, though a process the program left
  running (`setsid()`) can write it again later: the next run in the persistent VM removes the
  profile directories of runs that are gone (the live ones' tokens are in their `run.*/token` on the
  Mac), and `vm start` all of them; a user's `--env LLVM_PROFILE_FILE` wins. The profiles come back after the program in both kinds of run (and after a timeout in the
  persistent VM), checked (magic number, the raw format's version, the transport's sizes, names, no
  links, a cap), into the person's coverage directory, never overwriting one. A profile that
  `llvm-profdata` can't read (another LLVM's format, damaged) is left out of the merge, named in
  `warning` with why, and makes the run that brought it not `complete`; a profile's own sizes are
  checked only by `llvm-profdata`. A program is its file's real path. Each merge (a run's, `coverage
  report`) leaves out, and names, the profiles of an earlier build of a program, and of a program
  whose file changed since it last ran: another build ID (rebuilt, not run again) or older than one of
  its build's sources (an edited source, not built and run again); a program whose file is gone keeps
  its latest build. Old and new counts never add up. The runtime and the profiles never go in the repository:
  the runtime is built from the target files into `$QNX_MAC_HOME/coverage`, and profiles hold
  counts, build IDs and function names (`qnx-coverage/`, `*.profraw` and `*.profdata` are ignored).
  Tests build their runtime in a home of their own from `QNX_MAC_COVERAGE_SOURCES` (no network),
  never in the person's. `qnx-clang` refuses gcov-style coverage (`--coverage`, `-fprofile-arcs`,
  `-ftest-coverage`), as the owner decided. `cargo --coverage` refuses a toolchain whose LLVM major
  version isn't Homebrew's. `qnx-mac coverage` exits 0, 1 (nothing to report, a directory qnx-mac
  didn't write), 2 (usage) or 126 (no runtime could be built).
- `qnx-clang` takes UBSan's checks and refuses the sanitizers QNX has no runtime for, each with its
  reason; `-fsanitize=undefined` leaves out `function`, which GCC 12's `libubsan` can't serve. A check
  is accepted only once it has been run on QNX in both modes. The MCP server lists `memcheck` in part
  (`limits::MEMCHECK_LISTED_MAX`, `MEMCHECK_FRAMES_MAX`), saying what it left out.
- `qnx-mac cargo` exits with cargo's status (for `cargo run`, the program's, with `run`'s meanings),
  or 126 when it refused before cargo ran. It never installs a toolchain or component, and sets
  `RUSTUP_AUTO_INSTALL=0` so that rustup doesn't either. Its `--json` result is an interface like
  `run --json`'s, built in `libexec/qnx-mac/cargo-summary.pl`.
- `qnx-mac log` and `run --log` read the system log with qnx-mac's own reader,
  `share/qnx-mac/qnx/qnx-mac-slog.c`, never by parsing `slog2info`'s text, whose multi-line messages
  let a program forge other processes' entries: one packet is one entry, its pid and names come from
  the packet. Only its source is in the repository; `bin/qnx-mac` builds it with `qnx-clang` into
  `$QNX_MAC_HOME/tools/qnx-mac-slog-<key>` (a checksum of what decides its binary; a build unused
  for 30 days is removed, never sooner, since checkouts sharing a home may each need theirs),
  installs it once in the persistent VM's `/data/qnx-mac/slog/<key>` (as UBSan's runtime is
  installed, and kept on the same rule, there under a `mkdir` lock: `VmKit.pm`), and puts it in a one-shot image as `/system/qnx-mac/.qnx-mac-slog`. A reader that is missing or fails is an error
  (`log.error` for `run --log`), never a fallback to `slog2info`. The reader only reads, and so
  does qnx-mac (no `slog2info -c` or `-V`); `log` exits 0 (no match is an empty list), 1 when it
  couldn't read the log, 2 for a usage error, or as an interrupt gives (a `--follow` ends with 130, and
  so does a `--wait` that Ctrl-C cuts short).
  Log text is data from QNX: text output escapes control characters, backslashes and bytes that
  aren't UTF-8 (`Slog.pm`'s `text_escape`), and newlines in every field but the message
  (`name_escape`: slogger2 keeps them in set and buffer names). A `--follow` or `--wait` leaves no reader on QNX: the
  remote shell kills it when the connection's input ends, since the live reader outlives a closed
  connection; it also ends one, with exit 1 and its reason, when slogger2 restarts (its pid, checked
  once a second on QNX), the VM stops or the connection is lost. slogger2 keeps only the last 16
  exited processes' buffer sets, so `run --log` captures in the run's own script, after the script has
  said the program's status (`<token> ended`: the capture counts neither against `--timeout` nor in
  `run_seconds`, and has its own time on QNX, `QNX_MAC_LOG_CAPTURE_SECONDS`, 30 by default, whose end
  goes to `log.error`, never the exit status), before the program's process group is killed (both
  back ends run the program in a group of its own, `set -m`), and keeps the new sets of every process that wasn't running when the run started (`ls
  /proc` before the program), daemons included; the capture holds at most 1 MB of the reader's text
  in a one-shot run and 16 MB in the persistent VM, the whole entries within it, the rest counted in
  `size_omitted`. The persistent image's `sshd` logs to `/dev/null` (`-E`), not to slog2, where each
  connection left four sets; README says how to see its reasons when it refuses connections. `log --json`, `run --json`'s `log` and the MCP's
  `qnx_log` are interfaces like the rest; the test fixtures hold only what QNX's own services and
  `tests/log-probe.c` wrote, as the reader printed it.
- `qnx-mac trace` runs in the persistent VM only and exits as `run` does; whatever could keep the
  trace from being made (no VM, no container runtime, `$QNX_MAC_HOME/vm/trace.lock` taken, a
  `tracelogger` already running) gives 126 before the program starts. Its `.kev` file lives in QNX's
  `/dev/shmem` (RAM) and is removed however the run ends; a timeout still writes the trace, Ctrl-C
  doesn't. Its `--json` `trace` object is an interface like `run --json`'s, built by
  `libexec/qnx-mac/trace-json.pl`, which reads only `traceprinter`'s text and counts what it doesn't
  understand in `unparsed_lines`; its test fixture is written by hand, never saved SDP output.
  `qnx_trace_query` reads the trace file a line at a time, so keep one event per line.
  Whether tracelogger stopped by itself before the program ended (`--max-mb`, `--seconds`, a full
  `/dev/shmem`) is the trace's to say: the program's end (its `PROCDESTROY`) isn't in it
  (`trace-json.pl --cut-if-unended`; not after a timeout, which stops tracelogger before it kills the
  program). Never ask QNX whether tracelogger still runs: one that has stopped recording can stay a
  process without threads that `kill -0` finds, or keep threads that `pidin` lists (`MUTEX?`,
  `REPLY`) for seconds under load, past the program's end, and the trace would not be called cut
  short. The stop step only sends SIGINT when `kill -0` finds it; `tracelogger_runs` (a thread in
  `pidin`) is used only for its "ended", after the file's header.
- `qnx-mac skill install` links the user's skills folders (`~/.claude/skills/qnx-mac`,
  `~/.agents/skills/qnx-mac`) to this checkout's `skills/qnx-mac`: it makes a link only where nothing
  is, replaces a link that leads elsewhere only with `--force`, and never removes or replaces a
  directory or file; `uninstall` removes only a link that leads to this checkout's skill. `--zip`
  writes only `SKILL.md` and `references/*.md`, refuses a symbolic link in the skill's folder and a
  path inside it, replaces without `--force` only a zip of the skill with the same entries, and puts
  in the zipped `SKILL.md` the description of `share/qnx-mac/skill-zip-description.txt` (at most 200
  characters, for Claude's upload; kept outside the skill's folder, so the links keep the full one,
  at most 1024). `skill` runs before `config.sh`, so that it reports a missing `HOME` itself. Its
  tests run with a scratch `HOME`, never the person's.
- `qnx-mac editor` takes the compile flags from `qnx-clang --print-compile-flags`, so a flag added to
  the driver reaches editors without other changes; users run `qnx-mac editor --force` again to
  pick it up. Keep that mode printing every flag the driver compiles with. It writes the target
  files' `.clangd` through no symbolic link on their path that isn't root's (`user_link_on_path`),
  except the person's own `~/.qnx-mac/qnx800` (`own_sysroot`, `~` from the user database) when that
  folder is the only link: on 2026-11-15 a scratch home whose `qnx800` was a link to the person's
  rewrote their `.clangd` with a worktree's paths. The path is checked as given too, since `cd`
  hides a link before a `..`. Nor does it replace, without `--force-target`, a qnx-mac `.clangd` that
  names another checkout's `share/qnx-mac/include` that still exists: a worktree's paths would break
  the person's editors once it is removed. `--force` is the project's `.clangd`'s alone (the refusal
  of an existing one advises it, and on 2026-11-21 it replaced the person's file from a worktree).
  Every file it leaves is a `qnx-mac: warning:` line, exit 0, and `new --json`'s
  `editor.clangd_target` false with `clangd_target_warning`. A scratch home gets a real `qnx800`
  folder with links inside it, as `tests/editor.sh`, `new.sh` and `vscode-core.sh` make one;
  no test runs `qnx-mac editor` against the default home.

## Releases

The version is in `share/qnx-mac/VERSION` (semantic versioning; while it is 0.x, a minor version for
anything that changes behaviour), and `mcp/Cargo.toml`'s `version` equals it, which the MCP server
reports. Every pull request with a change users can see (commit types `feat` and `fix`) adds a line
to `CHANGELOG.md`'s `## [Unreleased]` section, in the README's words (Added, Changed, Fixed, Removed).
`tests/release.sh` checks that they agree. A release:

1. A pull request `chore(release): X.Y.Z` that sets `share/qnx-mac/VERSION` and `mcp/Cargo.toml`'s
   version, runs `cargo update --workspace --offline` in `mcp/` for `Cargo.lock`, turns `## [Unreleased]`
   into `## [X.Y.Z] - YYYY-MM-DD` under a new, empty `## [Unreleased]`, and adds the links at the end
   (`[unreleased]: https://github.com/aacruzgon/qnx-mac/compare/vX.Y.Z...HEAD`, and `[X.Y.Z]:` the
   tag's release page, or `compare/v<previous>...vX.Y.Z` after the first). `tests/release.sh` passes.
   Merged as usual.
2. A signed tag on the merge commit: `git tag -s vX.Y.Z -m "qnx-mac X.Y.Z"`, then `git push origin
   vX.Y.Z`.
3. A GitHub release from the tag, with the changelog's section as its notes (`gh release create vX.Y.Z
   --title "qnx-mac X.Y.Z" --notes-file <the section>`).
4. In the tap, [aacruzgon/homebrew-qnx-mac](https://github.com/aacruzgon/homebrew-qnx-mac):
   `Formula/qnx-mac.rb`'s `url` to the tag's archive and its `sha256` (`curl -fsSL <url> | shasum -a
   256`), through a pull request whose CI (`brew style`, `brew audit`, `brew install
   --build-from-source`, `brew test`) passes.

## Commits and pull requests

- `main` takes changes only through pull requests, merged with a merge commit. Every commit must be
  signed.
- Commit subjects use a type and an optional scope: `feat(run): ...`, `fix(driver): ...`,
  `test: ...`, `docs: ...`. Say why in the body.
- Don't add AI attribution: no `Co-Authored-By` trailer for an agent, no "Generated with" footer.
