# Designs: sensor hardware and Rust in qnx-mac

Designs for three features that let a QNX program in qnx-mac's VM work with data from serial
devices plugged into the Mac, and be written in Rust. None is implemented yet.

| Document | Feature | Size |
| --- | --- | --- |
| [serial-bridge.md](serial-bridge.md) | `qnx-mac vm serial`: a Mac serial device (`/dev/cu.*`) as a serial port (`/dev/ser2`, `/dev/vcon3` to `/dev/vcon8`) in the persistent VM, through QEMU socket chardevs and a Mac-side helper that survives unplugging | large |
| [replay.md](replay.md) | Recording a device's traffic as pcapng, and playing it back into a VM port in real time, faster, or a step at a time | medium |
| [rust.md](rust.md) | `qnx-mac cargo`: Rust's `aarch64-unknown-qnx` target built with `-Zbuild-std`, linked by `qnx-clang`, run and tested on QNX | medium |
| [rust-upstream.md](rust-upstream.md) | The draft upstream pull request and issue for Rust backtraces on QNX 8.0, not posted | one line, upstream |

Each claim in them is labelled **[tested]** (run on 2026-11-11, with the command), **[docs]**,
**[board]** (run against one real ESP32 board with a CP2104, lent by the owner), **[VM]** (run in a
persistent VM on 2026-11-12) or **[hardware]** (needs a real device and still untested).

The order to build them: the serial ports in the VM and the bridge, then recording and replay,
which reuse the bridge's helper; Rust is independent of both.

## Decisions for the owner

1. **Serial ports**: seven fixed ports (`/dev/ser2` a UART, `/dev/vcon3` to `/dev/vcon8` virtio
   consoles), or a `vm start --serial-ports N` option? And keep the virtio ports' own `/dev/vconN`
   names, or add `/dev/serN` links?
   ([serial-bridge.md](serial-bridge.md#open-questions))
2. **MCP and hardware**: list the serial tools by default, or only when the server is started with
   `--allow-serial`, like `--allow-vm-shell`? They are the only tools that touch the user's own
   devices. ([serial-bridge.md](serial-bridge.md#mcp-tools))
3. **Other tools' board locks**: qnx-mac takes `TIOCEXCL` and its own lock. A project with its own
   board lock takes it before `vm serial attach`; or should `attach` accept a `--lock <file>` to take
   one for it? ([serial-bridge.md](serial-bridge.md#who-owns-the-device))
4. **Recording merge window**: reads from the device are USB packets of up to 64 bytes, kept as
   they are; writes to the device, which QEMU passes a byte at a time, are merged within 1 ms. Keep
   that, or never merge? ([replay.md](replay.md#file-size))
5. **Board reset**: the bridge never touches DTR and RTS unless asked (`attach --reset`,
   `vm serial reset`), since opening and closing were measured not to reset the board. Is a reset
   on attach ever wanted by default? ([serial-bridge.md](serial-bridge.md#what-the-boards-dtr-and-rts-do))
6. **Rust toolchain**: use the project's own toolchain with `RUSTC_BOOTSTRAP=1` when it isn't a
   nightly (recommended), or require a pinned nightly? ([rust.md](rust.md#toolchain-nightly-or-a-stable-release))
7. **`qnx-mac run --env`**: add it (Rust programs want `RUST_BACKTRACE`), on `run` and `debug`?
   ([rust.md](rust.md#running-testing-and-debugging))
8. **Rust backtraces**: std doesn't symbolise backtraces on QNX 8.0 (`target_os = "qnx"` is missing
   from one list in backtrace-rs). The one-line fix is proven in the VM, and the upstream pull
   request is drafted, not posted. Post it? Note rust-lang/rust's LLM policy first.
   ([rust.md](rust.md#backtraces-on-qnx-80), [rust-upstream.md](rust-upstream.md))

## Open questions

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
  symbolised; with `target_os = "qnx"` added to backtrace-rs's `dl_iterate_phdr` list they are.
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
