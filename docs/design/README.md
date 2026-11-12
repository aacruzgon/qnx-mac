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
crashes, and starting a new one. `core` is implemented (`qnx-mac core`; README, "Crashes and core
files"). Spiked on 2026-11-12 against QNX 8.0.0 in the persistent VM; the
spikes' programs are in [spikes/](spikes/).

| Document | Feature | Size |
| --- | --- | --- |
| [trace.md](trace.md) | `qnx-mac trace`: a kernel event trace of a program (QNX's `tracelogger` in the VM, the SDP's `traceprinter` in the container), converted to a JSON file that ui.perfetto.dev and `chrome://tracing` open, with a summary for agents | medium |
| [core.md](core.md) | `qnx-mac core`: a crash in `run` keeps its core file with the binary that crashed, on the Mac; `core show` gives every thread's backtrace, `core debug` opens GDB; VS Code and MCP open them too | medium |
| [new.md](new.md) | `qnx-mac new`: project templates (resource manager, message-passing server and client, pulse timer, C and C++ apps) with CMake, clangd, VS Code and a test that `ctest` runs on QNX | medium |

The order to build them: `core` first (smallest change to existing commands, and every crash
benefits), then `new` (independent), then `trace`.

### What the spikes didn't settle

- Whether the trace JSON renders as intended in ui.perfetto.dev: its structure was checked, but no
  browser here could load it. Recording [the spike's trace](trace.md#the-spike) again (six
  commands) and dragging the JSON into the page settles it.
- VS Code opening a core and a generated project (the GDB/MI path was tested, not the editor).
- `tracelogger`'s ring and time-based modes, and `dumper`'s `-H` and `-z`: documented, not run.
