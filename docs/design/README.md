# Designs

Designs for features not built yet. Each one says what was tested (with the command), what comes
from QNX's documentation, and what is still unverified.

## Decided

The owner chose the recommended option for every decision on 2026-11-12:

- **Serial ports:** seven fixed ports (`/dev/ser2` a UART, `/dev/vcon3` to `/dev/vcon8` virtio
  consoles), plus `/dev/serN` links to the virtio ports if they test well.
- **MCP and hardware:** the serial tools are listed only with `--allow-serial`.
- **Board locks:** qnx-mac takes `TIOCEXCL` and its own lock and knows nothing of other projects'
  locks; there is no `--lock` option.
- **Recordings:** reads from the device are never merged; writes to it are merged within 1 ms.
- **Board reset:** never by default; `attach --reset` and `vm serial reset` when asked.
- **Rust toolchain:** the project's own, with `RUSTC_BOOTSTRAP=1` when it isn't a nightly.
- **`--env`:** on `run` and `debug`.
- **Rust backtraces upstream:** the one-line fix is proven on QNX ([rust.md](rust.md#backtraces-on-qnx-80));
  the owner reports it to rust-lang/backtrace-rs.
- **Traces:** the persistent VM only at first; a 64 MB limit; kernel calls included.
- **Cores:** kept on every crash; carried back from one-shot runs over the console (capped at 16 MB
  gzipped); `dumper -H 128M`; a core whose binary doesn't match is an error unless `--force`.
- **Templates:** the five, plus a generic `sensor` template (a program that reads a serial port and
  serves the readings as a resource manager, with nothing specific to any one device). Code that
  `qnx-mac new` writes is under 0BSD, so it can be used under any license.

The owner chose the recommended option for each of the forwarding, install and memory-check
decisions on 2026-11-12 ([below](#decisions-for-the-owner)):

- **Forwarding:**
  - **Method:** QEMU's `hostfwd` through a QMP socket at first; **reversed by the owner on
    2026-11-14 for `ssh -L`** through the VM's own `sshd`, one ssh master per VM. An audit found
    `hostfwd`'s backlog of one breaking browser page loads: 20 headless Chrome loads of a page with
    13 assets lost 69 of 260 assets, and 16 parallel `curl`s lost 37 of 160 over 10 rounds, where
    `ssh -L` lost 0 of 260 and 0 of 300. Through `ssh -L` as built, 16 parallel `curl`s over 10 rounds
    and 20 Chrome loads lost nothing ([forward.md](forward.md#reversed-ssh--l-not-hostfwd-2026-11-14)).
  - **A QNX service bound to `127.0.0.1`:** reached, since `ssh -L` connects to `127.0.0.1` on QNX;
    one bound to `10.0.2.15` only isn't, and `add` warns about it.
  - **UDP:** left out. It needs `restrict=off`, which also opens the Mac and the internet to QNX programs.
  - **QNX reaching the Mac:** documented as closed.
  - **MCP forward tools:** listed by default, loopback only.
- **Installing:**
  - **Tap:** a separate `aacruzgon/homebrew-qnx-mac` tap.
  - **Updates:** no `qnx-mac update`; `doctor` says what an update needs.
  - **Builds:** from source first, bottles later.
  - **Removal:** a `qnx-mac uninstall` command.
  - **Version:** the first one is `0.1.0`.
- **Memory checks:**
  - **`--memcheck`:** reports everything and lets the program continue.
  - **Exit status:** stays the program's, with an opt-in `--memcheck-status <n>`.
  - **ASan:** not offered.
  - **UBSan:** defaults to runtime mode with the SDP's `libubsan`.

## Build order

1. `run`/`debug --env` and Rust (`qnx-mac cargo`).
2. The serial ports and bridge, then recording and replay, which reuse the bridge's helper.
3. `core`, then `new`, then `trace`.

## Sensor hardware and Rust

Designs for three features that let a QNX program in qnx-mac's VM work with data from serial
devices plugged into the Mac, and be written in Rust. All three are implemented: `qnx-mac vm serial`,
recording and replay, and `qnx-mac cargo`; the documents keep the designs and their findings.

| Document | Feature | Size |
| --- | --- | --- |
| [serial-bridge.md](serial-bridge.md) | `qnx-mac vm serial`: a Mac serial device (`/dev/cu.*`) as a serial port (`/dev/ser2`, `/dev/vcon3` to `/dev/vcon8`) in the persistent VM, through QEMU socket chardevs and a Mac-side helper that survives unplugging | large |
| [replay.md](replay.md) | Recording a device's traffic as pcapng, and playing it back into a VM port in real time, faster, or a step at a time | medium |
| [rust.md](rust.md) | `qnx-mac cargo`: Rust's `aarch64-unknown-qnx` target built with `-Zbuild-std`, linked by `qnx-clang`, run and tested on QNX | medium |

Each claim in them is labelled **[tested]** (run on 2026-11-11, with the command), **[docs]**,
**[board]** (run against one real ESP32 board with a CP2104, lent by the owner), **[VM]** (run in a
persistent VM on 2026-11-12) or **[hardware]** (needs a real device and still untested).

The order to build them: the serial ports in the VM and the bridge, then recording and replay,
which reuse the bridge's helper; Rust is independent of both.

### Open questions

Answered in the VM ([serial-bridge.md](serial-bridge.md#guest-side-the-serial-ports-in-qnx),
[rust.md](rust.md#what-works-and-what-doesnt)):

- `devc-virtio` drives QEMU's virtio consoles, as `/dev/vcon3` to `/dev/vcon8`, provided each
  console names its own bus and the driver keeps its flow control on (with `-F` a full buffer
  stops the port for good). The SSH fallback isn't needed.
- A write with nothing attached returns at once; QEMU throws the bytes away.
- Throughput: virtio ports lossless at 3 to 4.5 MB/s; the PL011 drops bytes above about 100 KB/s;
  six paced boards at once arrived complete, with QEMU at about 160 % of a core.
- Rust on QNX: threads, panics (101), `panic = "abort"` (134), `cargo test` and doctests through the
  runner, `qnx-mac debug` with pretty-printers once their scripts are mounted. Backtraces aren't
  symbolised.
- End to end with the real board: bridged into QNX, recorded, replayed at 1×, 4× and full speed,
  with the same 515 frames each time.

Still open, needing the VM:

- The real helper's CPU with six boards; `tcflush` on a virtio port.

Needing a real device, untested:

- Whether the Mac sleeping, or a USB hub resetting, looks like an unplug to the helper.

Answered by the board tests ([serial-bridge.md](serial-bridge.md#the-board)): opening and closing
don't reset it, and which line changes do; `TIOCEXCL` keeps others out with "Resource busy"; rates
above 921600 need `IOSSIOSPEED`; the firmware runs at 460800; an unplug gives `ENXIO`, and the
board comes back under the same name, rebooted (USB powers it); the Mac receives 64-byte USB packets
about 1 ms apart, and short messages in one read; macOS names a port after the USB serial number,
or after the USB location when the chip has none.

Not tried:

- Wireshark and `editcap` on the recordings (only tcpdump was available).

## Inspecting and starting QNX programs


Three features for working on a QNX program from the Mac: seeing what its threads did, opening its
crashes, and starting a new one. All three are implemented: `core` (`qnx-mac core`; README, "Crashes
and core files"), `new` (`qnx-mac new`; README, "Starting a project") and `trace` (`qnx-mac trace`;
README, "Tracing"). Spiked on 2026-11-12 against QNX 8.0.0 in the persistent VM; the
spikes' programs are in [spikes/](spikes/).

| Document | Feature | Size |
| --- | --- | --- |
| [trace.md](trace.md) | `qnx-mac trace`: a kernel event trace of a program (QNX's `tracelogger` in the VM, the SDP's `traceprinter` in the container), converted to a JSON file that ui.perfetto.dev and `chrome://tracing` open, with a summary for agents | medium |
| [core.md](core.md) | `qnx-mac core`: a crash in `run` keeps its core file with the binary that crashed, on the Mac; `core show` gives every thread's backtrace, `core debug` opens GDB; VS Code and MCP open them too | medium |
| [new.md](new.md) | `qnx-mac new`: project templates (resource manager, message-passing server and client, pulse timer, C and C++ apps) with CMake, clangd, VS Code and a test that `ctest` runs on QNX | medium |
| [log.md](log.md) | `qnx-mac log` and `run --log`: QNX's system log (slog2) read with `slog2info` over the persistent VM's SSH, filtered, escaped and as JSON; `--follow` and `--wait`; a run's own entries in both kinds of run; sshd's log kept out of slog2 so that finished programs' entries stay; `qnx_log` | small to medium |

The order to build them: `core` first (smallest change to existing commands, and every crash
benefits), then `new` (independent), then `trace`.

### What the spikes didn't settle

- Whether the trace JSON renders as intended in ui.perfetto.dev: its structure was checked, but no
  browser here could load it. Recording [the spike's trace](trace.md#the-spike) again (six
  commands) and dragging the JSON into the page settles it.
- VS Code opening a core and a generated project (the GDB/MI path was tested, not the editor).
- `dumper`'s `-H` and `-z`: documented, not run. `tracelogger`'s ring and time-based modes were
  settled by the implementation ([trace.md](trace.md#what-the-implementation-settled)).

## Networking, installing and memory checks

Three designs for what remains before the positioning system: reaching a QNX program's network
service from the Mac, installing and updating qnx-mac, and finding memory errors in QNX programs.
Spiked on 2026-11-12 against QNX 8.0.0 in a persistent VM and one-shot runs under a scratch
`QNX_MAC_HOME`; `vm forward` has since been implemented, with `ssh -L` after the owner reversed
the first mechanism and without `--address` (its document says why), and memory checks (`run
--memcheck`, UBSan) have been implemented; installing is not. The spikes' programs are in [spikes/](spikes/): `netserve.c`
and `machttp.pl` (forwarding), `rmem.rs` (memory checks; `memerr.c` and `ubcheck.c` moved to `tests/`), and the draft
formula `qnx-mac.rb`.

| Document | Feature | Size |
| --- | --- | --- |
| [forward.md](forward.md) | `qnx-mac vm forward add\|list\|rm`: a port on the Mac's `127.0.0.1` leading to a QNX program's TCP port, carried by the VM's SSH (one `ssh -L` master per VM; first built on QEMU's `hostfwd`, reversed 2026-11-14), kept across `vm stop` and `vm start`; MCP tools; the reverse direction (QNX to the Mac) tested and left closed by default | medium |
| [install.md](install.md) | A Homebrew tap and formula (LLVM, lld, QEMU; the MCP server built at install), the fixes an installed layout needs, `--version`, releases and a changelog, `doctor` checks instead of a `qnx-mac update`, and `qnx-mac uninstall` | medium |
| [memcheck.md](memcheck.md) | `run --memcheck`: QNX's librcheck preloaded, its findings parsed and symbolised on the Mac; UBSan in the drivers (trap mode, or the SDP's `libubsan`); why ASan isn't possible with Clang, with the evidence | medium |

Labels as above: **[tested]** (run on 2026-11-12, with the command), **[docs]**, **[code]** (read
from the repository), **[search]** (a web search's summary only) and **[untested]**.

What the spikes settled:

- **Forwarding**: SSH `-L` and QEMU's `hostfwd_add` (sent through QMP's `human-monitor-command`) both
  reached `netserve` from `curl` on the Mac; `hostfwd` has no process to supervise and dies with QEMU,
  but can't reach a service bound to QNX's `127.0.0.1`. UDP forwarding works only with
  `restrict=off`. QNX can't reach the Mac (`10.0.2.2` refuses under `restrict=on`); `restrict=off`,
  `guestfwd` and `ssh -R` (which needs `AllowTcpForwarding=yes` in qnx-mac's `sshd`) each open it.
- **Installing**: in a Homebrew-shaped prefix, building works, but `container/` and the MCP server
  must move, and `editor`, `env` and `mcp install` write the versioned Cellar path into users' files,
  which `brew cleanup` would break. Homebrew 7 refuses to load a formula outside a tap, so the draft is
  checked only for Ruby syntax.
- **Memory checks**: librcheck catches overruns through string functions, bad and double frees and
  leaks, in C and Rust, but not a use after free; with `MALLOC_ACTION=1` its first error leaves a core
  that `core show` gives in full. UBSan works in trap mode with no runtime and in runtime mode with
  the SDP's `libubsan`. The SDP's ASan runtime (GCC 12's) works for GCC-built programs in a 3 GB VM
  with ASLR off, but Clang's code uses a different shadow address and crashes in its first function;
  Homebrew's LLVM has no QNX runtime, and rustc refuses ASan for the target.

The order to build them: `vm forward` first (the positioning system's dashboard needs it), then
`run --memcheck` and UBSan, then the tap, closest to the submission, when the repository goes public.

### Decisions for the owner

Forwarding ([forward.md](forward.md#decisions-for-the-owner)):

1. QEMU `hostfwd` through a QMP socket (recommended), or SSH `-L` processes. *Chosen, then
   reversed on 2026-11-14 for `ssh -L`.*
2. A QNX service bound to `127.0.0.1`: explained when the forward is added (recommended), or also a
   `--via ssh` forward that reaches it. *Settled by the reversal to `ssh -L`: such a service is
   reached.*
3. UDP: left out (recommended), or a `vm start --open-network` that sets `restrict=off` and so also
   opens the Mac and the internet to QNX programs.
4. QNX to the Mac: documented as closed (recommended now); later `--reverse` through `ssh -R`.
5. MCP forward tools listed by default, loopback only (recommended), or behind an opt-in flag.

Installing ([install.md](install.md#decisions-for-the-owner)):

6. A separate `aacruzgon/homebrew-qnx-mac` tap (recommended), or `Formula/` in qnx-mac itself.
7. No `qnx-mac update`, with `doctor` saying what an update needs (recommended), or a checkout-only
   `update`.
8. Build from source at first (recommended), bottles later.
9. A `qnx-mac uninstall` command (recommended), or a README section only.
10. The first version: `0.1.0` (recommended) or `1.0.0`.

Memory checks ([memcheck.md](memcheck.md#decisions-for-the-owner)):

11. `--memcheck` reports everything and lets the program continue (recommended), or aborts at the
    first error with a core.
12. The exit status stays the program's, with an opt-in `--memcheck-status <n>` (recommended).
13. ASan: not offered (recommended); or running programs built by the SDP's GCC with ASan (a VM of
    3 GB or more, `on -ad`, two libraries); or an upstream LLVM change.
14. UBSan defaults to runtime mode with the SDP's `libubsan` (recommended), or to trap mode.

### What the spikes didn't settle

- Anything inside Homebrew: installing the formula, `brew audit`, `brew style`, `brew test`, a tap,
  `brew trust`, a private repository's Git download, `brew upgrade` and `cleanup`.
- Whether removing the `qnx-mac-sdp` volume uses up a license activation.
- A forward reached from another machine (`--address 0.0.0.0`, dropped) and IPv6 (forwards listen on
  `127.0.0.1` only). Many connections at once were settled by the implementation: they broke
  `hostfwd`, and `ssh -L` carries them.
- librcheck on stack and global bugs, threads and C++; UBSan with C++ and through Rust's `cc` crate;
  GCC-built ASan beyond the overflow and the use after free.

## The Agent Skill

Implemented on 2026-11-17: the skill split into a short `SKILL.md` and one reference per feature,
and `qnx-mac skill install` to link it for Claude Code and Codex or zip it for Claude Desktop.

| Document | Feature | Size |
| --- | --- | --- |
| [skill-install.md](skill-install.md) | `skills/qnx-mac/references/`, and `qnx-mac skill install\|uninstall\|status`: links in `~/.claude/skills` and `~/.agents/skills` (where Codex reads user skills) to this checkout, never replacing another skill; a zip with the skill's folder at its top for Claude's upload | small |

## Code coverage

Whether a QNX program built by qnx-mac can report which lines and functions its run reached, as
text, lcov and HTML on the Mac. Spiked on 2026-11-15 against QNX 8.0.0 in one-shot runs and a
persistent VM under a scratch `QNX_MAC_HOME`; built on 2026-11-19 (`run --coverage`, `qnx-mac coverage`,
`cargo --coverage`, a CMake preset, MCP; README, "Code coverage"), with the differences its last
section lists. The spike's script that reproduces its results (`reproduce.sh --vm --rust`) is in
[spikes/coverage/](spikes/coverage/); its programs moved to `tests/coverage/`.

| Document | Feature | Size |
| --- | --- | --- |
| [coverage.md](coverage.md) | Clang's source-based coverage on QNX: compiler-rt's profile runtime built on the Mac by `qnx-clang` from the llvm-project tag of Homebrew's Clang (three small changes, two seconds), `run --coverage` bringing the profiles back over SSH or the console, `qnx-mac coverage report` around `llvm-cov`, `cargo --coverage` with `profiler_builtins`, a CMake preset, MCP fields; what a crash, a timeout, threads and `fork()` lose | medium |

What the spike settled: the runtime works on QNX, and every checked count was right in C, in a
shared library and in Rust's `cargo test`; a crash or a timeout keeps the counts only in continuous
mode; threads need `-fprofile-update=atomic` for exact counts; `fork()` counts the lines before it
twice, or in continuous mode shows the parent's lines after it as not run; gcov-style coverage works
but is the weaker choice. Its seven decisions are in
[coverage.md](coverage.md#decisions-for-the-owner).
