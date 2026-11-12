# Designs: sensor hardware and Rust in qnx-mac

Designs for three features that let a QNX program in qnx-mac's VM work with data from serial
devices plugged into the Mac, and be written in Rust. None is implemented yet.

| Document | Feature | Size |
| --- | --- | --- |
| [serial-bridge.md](serial-bridge.md) | `qnx-mac vm serial`: a Mac serial device (`/dev/cu.*`) as `/dev/serN` in the persistent VM, through QEMU socket chardevs and a Mac-side helper that survives unplugging | large |
| [replay.md](replay.md) | Recording a device's traffic as pcapng, and playing it back into a VM port in real time, faster, or a step at a time | medium |
| [rust.md](rust.md) | `qnx-mac cargo`: Rust's `aarch64-unknown-qnx` target built with `-Zbuild-std`, linked by `qnx-clang`, run and tested on QNX | medium |

Each claim in them is labelled **[tested]** (run on 2026-11-11, with the command), **[docs]**,
**[board]** (run against one real ESP32 board with a CP2104, lent by the owner), **[VM pending]**
(needs the persistent VM, not yet run) or **[hardware]** (needs a real device and still untested).

The order to build them: the serial ports in the VM and the bridge, then recording and replay,
which reuse the bridge's helper; Rust is independent of both.

## Decisions for the owner

1. **Serial ports**: seven fixed ports (`/dev/ser2` a UART, `/dev/ser3` to `/dev/ser8` virtio
   consoles), or a `vm start --serial-ports N` option?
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

## Open questions

Needing the persistent VM (the next spike):

- Does `devc-virtio` drive QEMU's `virtio-serial-device` over MMIO? If not, the design falls back to
  one UART plus a pseudo-terminal over SSH. ([serial-bridge.md](serial-bridge.md#fallback-a-pseudo-terminal-in-qnx-over-ssh))
- Does a program's write to an unattached port return at once?
- Throughput and CPU with several ports busy under emulation.
- Rust on QNX: threads, panics and exit statuses, backtraces, `cargo test` through the runner,
  `qnx-mac debug` with Rust's pretty-printers.

Needing a real device, untested:

- Whether the Mac sleeping, or a USB hub resetting, looks like an unplug to the helper.

Answered by the board tests ([serial-bridge.md](serial-bridge.md#the-board)): opening and closing
don't reset it, and which line changes do; `TIOCEXCL` keeps others out with "Resource busy"; rates
above 921600 need `IOSSIOSPEED`; the firmware runs at 460800; an unplug gives `ENXIO`, and the
board comes back under the same name, rebooted (USB powers it); the Mac receives 64-byte USB packets
about 1 ms apart, and short messages in one read; macOS names a port after the USB serial number,
or after the USB location when the chip has none.

Not tried:

- Doctests for the cross target (`-Zdoctest-xcompile`).
- Wireshark and `editcap` on the recordings (only tcpdump was available).
