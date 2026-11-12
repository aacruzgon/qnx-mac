# Designs: sensor hardware and Rust in qnx-mac

Designs for three features that let a QNX program in qnx-mac's VM work with data from serial
devices plugged into the Mac, and be written in Rust. None is implemented yet.

| Document | Feature | Size |
| --- | --- | --- |
| [serial-bridge.md](serial-bridge.md) | `qnx-mac vm serial`: a Mac serial device (`/dev/cu.*`) as `/dev/serN` in the persistent VM, through QEMU socket chardevs and a Mac-side helper that survives unplugging | large |
| [replay.md](replay.md) | Recording a device's traffic as pcapng, and playing it back into a VM port in real time, faster, or a step at a time | medium |
| [rust.md](rust.md) | `qnx-mac cargo`: Rust's `aarch64-unknown-qnx` target built with `-Zbuild-std`, linked by `qnx-clang`, run and tested on QNX | medium |

Each claim in them is labelled **[tested]** (run on 2026-11-11, with the command), **[docs]**,
**[VM pending]** (needs the persistent VM, not yet run) or **[hardware]** (needs a real USB-serial
device, which was never opened).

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
4. **Recording merge window**: merge same-direction chunks within 1 ms (default), or keep every
   chunk? ([replay.md](replay.md#file-size))
5. **Rust toolchain**: use the project's own toolchain with `RUSTC_BOOTSTRAP=1` when it isn't a
   nightly (recommended), or require a pinned nightly? ([rust.md](rust.md#toolchain-nightly-or-a-stable-release))
6. **`qnx-mac run --env`**: add it (Rust programs want `RUST_BACKTRACE`), on `run` and `debug`?
   ([rust.md](rust.md#running-testing-and-debugging))

## Open questions

Needing the persistent VM (the next spike):

- Does `devc-virtio` drive QEMU's `virtio-serial-device` over MMIO? If not, the design falls back to
  one UART plus a pseudo-terminal over SSH. ([serial-bridge.md](serial-bridge.md#fallback-a-pseudo-terminal-in-qnx-over-ssh))
- Does a program's write to an unattached port return at once?
- Throughput and CPU with several ports busy under emulation.
- Rust on QNX: threads, panics and exit statuses, backtraces, `cargo test` through the runner,
  `qnx-mac debug` with Rust's pretty-printers.

Needing one real board (the owner's other project has the lock for them):

- `TIOCEXCL` on `/dev/cu.usbserial-*`; what another program sees.
- DTR and RTS on open and close, and whether the boards reset.
- `tcsetattr` at 921600 baud and above on the CP2104.
- What `read()` returns when the board is unplugged, and whether the device comes back under the
  same name.
- How the USB adapter groups bytes, which sets the timestamps' resolution in recordings.

Not tried:

- Doctests for the cross target (`-Zdoctest-xcompile`).
- Wireshark and `editcap` on the recordings (only tcpdump was available).
