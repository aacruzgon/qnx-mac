# Changelog

All notable changes to qnx-mac are recorded in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and qnx-mac
follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html): while the version is 0.x, a
minor version changes behaviour, and `--json` output and the MCP server's tools only gain fields.
Every pull request with a change users can see adds a line under Unreleased (commits typed `feat` or
`fix`), and the release turns that section into the version's.

## [Unreleased]

## [0.1.1] - 2026-12-14

### Fixed

- `qnx-mac cargo` runs rustup's `cargo` and `rustc`, found on `PATH`, in `$CARGO_HOME/bin` or in
  `~/.cargo/bin`, even when Homebrew's come first on `PATH` and when `rustup` is Homebrew's link to its
  `rustup` formula's keg, and refuses a `rustc` beside rustup that isn't the toolchain's: it named
  rustup's toolchain but built with Homebrew's, from Homebrew's `rust-src`, and ignored `+<toolchain>`.
  `qnx-mac run`, for the programs cargo runs on QNX, keeps your own `PATH`. `qnx-mac debug` finds the
  toolchain's pretty-printers the same way. Without rustup, `qnx-mac cargo` names the cargo it runs,
  refuses `+<toolchain>` and `QNX_MAC_RUST_TOOLCHAIN` with the reason, and for a Rust without `rust-src`
  says to install rustup and its `rust-src` component.

## [0.1.0] - 2026-12-13

The first release.

### Added

- Install with Homebrew from the `aacruzgon/qnx-mac` tap (`brew install qnx-mac`), which builds the
  MCP server with it; `qnx-mac --version` and `qnx-mac version --json`, and the version as `doctor`'s
  first line; `qnx-mac uninstall`, which lists what qnx-mac left on the Mac (the target files, the
  VM images, the cores, the tools image, the SDP's volume, the MCP clients' entries, the skill's
  links) and removes what you agree to, never a folder that holds files of yours (the tools image
  and the SDP's volume, which every qnx-mac home shares, only for `~/.qnx-mac` or a home that holds
  qnx-mac's folders), and
  `qnx-mac-mcp uninstall --client <name>`.
- `qnx-mac doctor` says what else an update needs: `setup` labels the tools image with its
  Dockerfile's hash, and `doctor` warns when the image, the running persistent VM or the current
  directory's `.clangd` is out of date, with the command that fixes it.
- `qnx-mac setup`: installs QNX SDP 8.0 under your own myQNX license in a `linux/amd64` container,
  and copies its target files to `~/.qnx-mac/qnx800`; `qnx-mac doctor` checks everything is in place.
- Compiler drivers `qnx-clang` and `qnx-clang++`, which build C and C++ for QNX 8.0 aarch64le
  natively with Homebrew's Clang and lld, with the predefined macros and link line of qcc; `qnx-ar`
  and the other LLVM tools; `qnx-mac build [--json]`; the CMake toolchain file; `qnx-mac env`.
- `qnx-mac run`: boots QNX 8.0 in QEMU with the program, or deploys it into the persistent VM over
  SSH, and exits with its status (124 timeout, 125 QEMU stopped, 126 not run); `--file`, `--env`,
  `--timeout`, `--console`, `--json` and `--max-output`.
- The persistent VM (`qnx-mac vm start|stop|status|shell`), in which a run takes under a second.
- `qnx-mac vm forward`: a port on the Mac's `127.0.0.1` that leads to a TCP port on QNX.
- `qnx-mac vm serial` and `qnx-mac serial`: a serial device plugged into the Mac bridged to a port
  in the VM, recordings as pcapng, and their replay.
- `qnx-mac debug`: the SDP's GDB on a program running on QNX, attached, or on a core file, with
  `--interpreter mi2|dap` for editors; `qnx-gdb` for VS Code's and Zed's debug configurations.
- Crashes and core files: a crash's core kept on the Mac with the binary that crashed, and
  `qnx-mac core list|show|debug|pull|rm|export`.
- `qnx-mac run --memcheck`: QNX's heap checker, librcheck, with its findings at source lines; UBSan
  (`-fsanitize=undefined`) with its runtime installed on QNX.
- Code coverage: `run --coverage` brings back the profiles of Clang's source-based coverage, and
  `qnx-mac coverage report|clean|runtime` reports on them with Homebrew's `llvm-cov`.
- `qnx-mac trace`: kernel event traces for ui.perfetto.dev.
- `qnx-mac log` and `run --log`: QNX's system log (slog2).
- `qnx-mac cargo`: Rust for `aarch64-unknown-qnx`, std built from `rust-src`, `cargo run`, `test`
  and `bench` running on QNX.
- `qnx-mac editor`: `.clangd` files for clangd-based editors, and VS Code's and Zed's settings.
- `qnx-mac new`: QNX projects from templates (C, C++, message passing, a resource manager, a sensor,
  a timer), with CMake presets and tests that run on QNX.
- The Agent Skill (`qnx-mac skill install|uninstall|status`, or a zip for Claude Desktop) and the
  MCP server (`qnx-mac mcp build|serve|install`) for coding agents.

[unreleased]: https://github.com/aacruzgon/qnx-mac/compare/v0.1.1...HEAD
[0.1.1]: https://github.com/aacruzgon/qnx-mac/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/aacruzgon/qnx-mac/releases/tag/v0.1.0
