# Serial bridge: a Mac serial device as a serial port in the VM

Status: implemented as `qnx-mac vm serial` (2026-11-12); the README's "Serial devices" section is
the user's reference. This document keeps the design and its findings. Where the implementation
differs or settles an open question:

- `/dev/ser3` to `/dev/ser8` link to the virtio ports (`ln -sP`, tested in the VM): `guest_device` is
  `/dev/serN`, and `driver_device` the driver's `/dev/vconN` (open question 1).
- `attach` also takes a path to any other terminal device (a pseudo-terminal, as the host tests
  use); a `/dev/tty.*` name is refused with the `/dev/cu.*` one to use. The MCP tools take only
  `/dev/cu.*` names.
- With nobody reading a virtio port, QEMU took 8 KB before holding the writer back (vm-tests.sh),
  not the 272 KB measured in the spike; nothing is lost either way.
- The helper's control socket `N.ctl` serves `reset` (and `step` for replays); `list` reports a
  port's `last_error`, and the Mac's devices with `stable_name` (from the I/O Registry, opening
  nothing). `attach` returns `warnings` for a name that depends on the USB port.
- Still not measured: the real helper's CPU with six boards (question 2); `tcflush` on a virtio
  port (question 3); the Mac sleeping or a hub resetting (question 4).

A QNX program in qnx-mac's persistent VM should be able to read and write a serial device that is
plugged into the Mac (`/dev/cu.*`, for example a USB-serial board), by opening a serial port in QNX,
`/dev/serN`, as it would on hardware. This document says how, what the spikes showed, and what is
still open.

Every claim is labelled:

- **[tested]**: run on this Mac on 2026-11-11, with the command or spike named;
- **[docs]**: from the documentation cited, not run;
- **[VM]**: run in a persistent VM on 2026-11-12, with the spike's patched copy of qnx-mac;
- **[board]**: run on 2026-11-11 against one real board (see [The board](#the-board));
- **[hardware]**: needs a real device and still untested (only the Mac sleeping or a hub resetting is left).

## Contents

- [Summary](#summary)
- [Sources and versions](#sources-and-versions)
- [How it fits together](#how-it-fits-together)
- [Guest side: the serial ports in QNX](#guest-side-the-serial-ports-in-qnx)
- [Mac side: the bridge helper](#mac-side-the-bridge-helper)
- [Commands and JSON](#commands-and-json)
- [Several boards, hot-plugging, termios, ownership](#several-boards-hot-plugging-termios-ownership)
- [What vm stop and a crash leave behind](#what-vm-stop-and-a-crash-leave-behind)
- [MCP tools](#mcp-tools)
- [Fallback: a pseudo-terminal in QNX over SSH](#fallback-a-pseudo-terminal-in-qnx-over-ssh)
- [Alternatives rejected](#alternatives-rejected)
- [Tests](#tests)
- [Size and order of work](#size-and-order-of-work)
- [Open questions](#open-questions)
- [Spikes and how to repeat them](#spikes-and-how-to-repeat-them)

## Summary

- At `qnx-mac vm start`, QEMU gets a fixed set of serial ports, each backed by a Unix socket in
  `$QNX_MAC_HOME/vm/persistent/serial/`. QNX drives them with the SDP's own drivers: the second PL011
  UART (`devc-serpl011`) as `/dev/ser2`, and virtio consoles (`devc-virtio`) as `/dev/vcon3` to
  `/dev/vcon8`. Both work in the VM; the virtio ports are lossless and fast, the UART drops bytes
  above about 100 KB/s.
- `qnx-mac vm serial attach /dev/cu.X` starts a small Perl helper on the Mac that opens the device,
  sets its baud rate and raw mode, and copies bytes between the device and one of those sockets.
  Unplugging the device and plugging it back in doesn't disturb the guest: `/dev/serN` stays, goes
  quiet, and carries data again when the device comes back.
- The same helper records the traffic ([replay.md](replay.md)) and plays recordings back into a port.
- Seven ports: enough for six boards at once, plus one.
- On the real board: opening and closing the port never reset it (30 cycles), so the helper leaves
  DTR and RTS as macOS sets them; `--reset` reboots the board on purpose with a sequence that was
  tested. `TIOCEXCL` keeps every other program out ("Resource busy"). The firmware's stream runs at
  460800 baud and reaches the Mac in 64-byte USB packets 1 to 2 ms apart.
- End to end with the real board: its start-up and a 500-reply burst it sent on a QNX program's
  command reached that program through the bridge and `/dev/vcon3`, complete; the recording,
  replayed, gave the program the same 515 frames at 1×, 4× and full speed ([replay.md](replay.md)).
- A fallback for when the virtio consoles can't be used, a pseudo-terminal in QNX carried over SSH,
  is described but wasn't needed.

## Sources and versions

| What | Version | How it was used |
| --- | --- | --- |
| QEMU | 11.1.3 (Homebrew, `brew info qemu`: installed 11.1.3, stable 11.1.3) | `-machine virt-8.2,dumpdtb=`, `info qtree`, socket chardevs with a bare-metal guest |
| QNX SDP 8.0 | the `qnx-mac-sdp` volume | `use devc-serpl011`, `use devc-virtio` (QNX's documented usage tool), `ntoaarch64-readelf -d` for each driver's libraries, the image's `startup.sh` and `ifs.build` that mkqnximage writes |
| macOS | 27.2.1 (26B131) | `tty(4)`, `connect(2)`, pseudo-terminals, Perl 5.34 (`/usr/bin/perl`) |
| Apple tcpdump | 4.99.1 (Apple version 161), libpcap 1.10.1 | reading the spike's recordings |
| QEMU documentation | qemu.org "Invocation", chardev backends, as of 2026-11 | `server=on,wait=off` semantics |
| The board | see [The board](#the-board) | open, close, modem lines, `TIOCEXCL`, speeds, timing |

### The board

One ESP32 sensor board with an automatic-reset circuit on DTR and RTS, the kind ESP32 DevKits use,
lent by the owner for these tests:

- USB: Silicon Labs "CP2104 USB to UART Bridge Controller", macOS driver `AppleUSBSLCOM`, device
  `/dev/cu.usbserial-01AB23CD`, where `01AB23CD` is the chip's USB serial number (`ioreg`).
- ESP32 chip revision v3.1, 16 MB flash; the ROM prints its boot messages at 115200 baud, then an
  ESP-IDF v6.1 second-stage bootloader, then the owner's firmware, which frames its messages with
  COBS and a CRC-32 at **460800 baud**. That rate isn't written in the parts of the firmware's
  project that could be read, so it was measured: after a reset, a capture at each standard rate from
  230400 to 921600, decoded, gave CRC-valid frames only at 460800 **[board]**.
- The firmware answers a link-test command (an echo, or a burst of numbered replies) without touching
  its radio. The tests below used it to see whether the board was running, had rebooted, or answered.
  qnx-mac's design depends on none of this: its bridge only moves bytes.

## How it fits together

```text
Mac     /dev/cu.X (USB serial)
          │  opened with TIOCEXCL, termios set, reopened after a replug
          ▼
        serial-bridge.pl, one per port  ──►  recording (pcapng)
          │  $VM_P/serial/N.sock, a Unix socket
          ▼
QEMU    chardev qserN (server, wait=off)  ──►  second PL011, or a virtio console
          │
          ▼
QNX     devc-serpl011 or devc-virtio  ──►  /dev/serN  ──►  the program
```

The guest's ports exist for the life of the VM, whether or not anything is attached. What changes
at run time is only the Mac side: which helper, if any, is connected to each port's socket.

## Guest side: the serial ports in QNX

### What QEMU's `virt` machine offers

- **Two non-secure PL011 UARTs** **[tested]**. With two `-serial` options, `virt-8.2` (the machine
  type qnx-mac uses) has a second PL011 at `0x09040000`, interrupt SPI 8 (GIC interrupt 40), listed
  as `serial1` in the device tree. That was true of `virt-8.2`, `virt-10.0` and `virt-11.1` alike.
  A third `-serial` is ignored without an error: there are only two.
  (`qemu-system-aarch64 -machine virt-8.2,dumpdtb=f.dtb -serial null -serial null`, then
  `dtc -I dtb -O dts f.dtb`.)
- **virtio consoles, as many as there are virtio-mmio slots** **[tested]**. `virt` has 32
  virtio-mmio transports at `0x0a000000 + 0x200·n`, interrupt `48 + n`, and QEMU fills them from slot
  31 downwards in command-line order. With the persistent VM's devices that gives:

  | Device (command-line order) | Slot | Address | Interrupt | Who uses it |
  | --- | --- | --- | --- | --- |
  | `virtio-blk-device` | 31 | `0xa003e00` | 79 | `devb-virtio` (matches the image's `smem=0xa003e00,irq=79`) |
  | `virtio-net-device` | 30 | `0xa003c00` | 78 | the network |
  | `virtio-rng-device` | 29 | `0xa003a00` | 77 | `random` (matches `devr-virtio.so:mem=0xa003a00`) |
  | 1st `virtio-serial-device` | 28 | `0xa003800` | 76 | `/dev/vcon3` |
  | 2nd `virtio-serial-device` | 27 | `0xa003600` | 75 | `/dev/vcon4` |
  | ... `k`-th | `29 - k` | `0xa003a00 - 0x200·k` | `77 - k` | `/dev/vcon(k+2)` |

  (`info qtree` in QEMU's monitor, with two `virtio-serial-device` each holding one `virtconsole`.)
  One `virtconsole` per `virtio-serial-device` keeps one port per transport, which is what a QNX
  driver instance takes.
- **Each `virtconsole` must name its bus** **[tested]**. Without `bus=`, QEMU puts every
  `virtconsole` on the *first* `virtio-serial-device`, as its ports 0, 1, 2 and so on, and leaves the
  others empty (`info qtree`). In the VM that made `/dev/vcon3` work and `/dev/vcon4` to `/dev/vcon8`
  silent. So each device gets an id and its console names it:
  `-device virtio-serial-device,id=vsN -device virtconsole,chardev=qserN,bus=vsN.0`.

The addresses depend on the order of `-device` options, so the implementation keeps the existing
three first and appends the serial devices after them, and a test checks the order (see
[Tests](#tests)).

### What QNX can drive

- `devc-serpl011` **[tested: in the SDP, in the image]**. "Serial driver for PL011 UARTs":
  `devc-serpl011 [options] [port[,irq]]`, with the io-char options `-u unit` (the N of `/dev/serN`),
  `-E` raw mode (the default), `-F` no hardware flow control, `-b` baud rate (`use devc-serpl011`).
  The image already starts it for the console as `devc-serpl011 -e -F 0x9000000,33` (`/dev/ser1`),
  and it is in the boot image (`ifs.build`). Libraries: `libsecpol.so.1`, `libc.so.6`,
  `libgcc_s.so.1`, all in the image.
- `devc-virtio` **[tested: in the SDP; not in the image]**. "Serial driver for Virtio Console
  virtual devices": `devc-virtio [options] [port,irq]`, where `port,irq` selects an MMIO device
  instead of PCI; it takes `-u`, `-E`, `-F`, but not `-b`, `-o` or `-c` (`use devc-virtio`).
  Libraries: `libsecpol.so.1`, `libpci.so.3.0`, `libc.so.6`, `libgcc_s.so.1`, all already in the
  image's IFS. The binary itself must be added to the image.
- **Both work in the VM** **[tested]**. `devc-serpl011 -u2` gives `/dev/ser2`. Each `devc-virtio`
  found its device ("Found MMIO device, version 0.9.5 at location 0xa003800", in `slog2info`), but it
  names its device **`/dev/vconN`**, not `/dev/serN`: `/dev/vcon3` to `/dev/vcon8`. A program takes the
  path as an argument anyway; links named `/dev/serN` are possible (`ln -sP`) but weren't tried.
- **`devc-virtio` must run with its flow control on**, the default, so not with `-F` **[tested]**.
  With `-F`, once its input buffer (`-I`, 2,048 bytes by default) filled, the port stopped for good:
  a reader got the first 2,048 bytes (or 65,408 with `-I 65536`) and then nothing, and the port
  stayed dead until the driver was restarted. With flow control on, the same tests passed. With nobody
  reading, QEMU stopped taking data after 272 KB, so the bridge sees the backpressure. A reader started
  later got every byte, and the port went on working.
- `devc-serpl011` behaves like a real UART without flow control, with `-F` or without **[tested]**.
  QEMU's PL011 doesn't pass the driver's flow control on, so the socket keeps taking data and the
  guest drops what it can't take: nothing is ever stuck, but bytes are lost under overload (below).

### What changes in qnx-mac

1. `vm_snippet system_files.custom` adds `[perms=755] bin/devc-virtio=sbin/devc-virtio`, next to
   `sshd-auth`.
2. `vm_snippet post_start.custom` starts the drivers, after `sshd`:

   ```sh
   devc-serpl011 -E -F -u2 0x9040000,40
   devc-virtio -E -u3 0xa003800,76       # no -F: see above
   devc-virtio -E -u4 0xa003600,75
   ...                                   # through -u8 0xa002e00,71
   ```

   **[tested: all seven started at boot from `post_start.custom` and showed in `pidin`]**

   Both change the image's fingerprint (`vm_fingerprint` hashes the snippets), so the first `vm start`
   after the change rebuilds the image once, as any snippet change does.
3. `vm_start_qemu` runs QEMU in `$VM_P` (`cd "$VM_P"` in its subshell) and adds, for port 2,
   `-chardev socket,id=qser2,path=serial/2.sock,server=on,wait=off -serial chardev:qser2`, and for
   ports 3 to 8,
   `-chardev socket,id=qserN,path=serial/N.sock,server=on,wait=off -device virtio-serial-device,id=vsN -device virtconsole,chardev=qserN,bus=vsN.0`.
   With those, `vm start` (image build included) took 16.5 s, and the seven sockets appeared
   **[tested]**.
   - The path is **relative** because macOS limits a Unix socket's path to 104 bytes **[tested]**:
     QEMU refused `path=<138-byte absolute path>` ("UNIX socket path ... is too long. Path must be
     less than 104 bytes"), and so did Perl's `connect` on the client side. `QNX_MAC_HOME` can be
     long (the tests use scratch directories), so both QEMU and the helper use `serial/N.sock` from
     `$VM_P`.
   - `serial/` is created with mode 700: `$VM_P` is 755 **[tested]**, and on macOS a process needs
     write permission on a socket to connect to it (`connect(2)`: "Write access to the named socket
     is denied") **[docs]**.
   - `wait=off`: QEMU doesn't wait for a client at start **[tested]**.
4. One-shot runs (`qnx-mac run` without a persistent VM) don't get the ports: serial is a
   persistent-VM feature, because something on the Mac has to be attached before the program runs.
   A run in the persistent VM sees them like any other program there.

### What a program sees

- `/dev/ser2` (a UART driver) and `/dev/vcon3` to `/dev/vcon8` (virtio consoles), all io-char devices
  in raw mode. They exist whether or not anything is attached on the Mac.
- With nothing attached, writes return at once and QEMU throws the bytes away. A program wrote
  200,000 bytes to `/dev/ser2` in 0.17 s and to `/dev/vcon3` in 0.05 s, and a Mac reader attached
  afterwards received none of them **[tested]**. Reads wait.
- Bytes sent while no program reads are kept for the next reader, up to a limit: the driver's input
  buffer (2 KB) on `/dev/ser2`, about 272 KB (QEMU's queue) on a virtio port **[tested]**. A program
  that wants only fresh data flushes its input when it opens the port (`tcflush(fd, TCIFLUSH)`) **[not
  tried]**.
- Throughput **[tested, in the VM under emulation, Rust `read`/`write` loops in QNX, a Perl writer or
  reader on the Mac side of the socket]**:

  | Direction | `/dev/ser2` (PL011) | `/dev/vconN` (virtio) |
  | --- | --- | --- |
  | Mac to QNX, paced at 46,080 bytes/s (a 460800-baud board) | 400,000 of 400,000 bytes, 46,090 bytes/s | 400,000 of 400,000 bytes, 45,000 bytes/s |
  | Mac to QNX, as fast as possible | about 103 KB/s; 0.8 to 2.5 % lost to overruns | 2 MB at 3 to 4.5 MB/s, nothing lost |
  | QNX to Mac, as fast as possible | 2 MB at 795 KB/s, nothing lost | 2 MB at 4 MB/s, nothing lost |

  So the virtio ports are the ones for boards; `/dev/ser2` keeps up with one 460800-baud board but
  drops bytes beyond about 100 KB/s, and is for a program that needs a real UART driver.
- `tcsetattr()` succeeds and changes the QNX driver's line discipline (raw, canonical, echo), but the
  baud rate, parity and stop bits a program sets **do not reach the Mac device**: a socket has no
  line settings. The Mac side sets them (`attach --baud`). The program must still set raw mode, as on
  hardware, because the line discipline is QNX's.

## Mac side: the bridge helper

`libexec/qnx-mac/serial-bridge.pl`, Perl like `vm-run.pl` and `watch-console.pl`, using only modules
in macOS's Perl (`POSIX`, `IO::Socket::UNIX`, `IO::Select`, `Time::HiRes`, `Fcntl`) **[tested: the
spike uses only these]**. One process per port.

### Lifecycle

- `vm serial attach` checks the VM is running (`vm_usable`), picks the port, takes the locks below,
  writes the port's state, and starts the helper in a session of its own (`POSIX::setsid`, as QEMU
  is started) so that it outlives the terminal and Ctrl-C there. It waits up to 5 seconds for the
  helper to report `open` (device opened, socket connected) or an error, then prints the result.
- The helper's standard output and error go to `serial/N.log`.
- It runs until `vm serial detach`, `vm stop`, the VM going away (socket end of file), or a fatal
  error (the device can't be configured). It never exits because the device went away.

### Files per port, in `$VM_P/serial/` (mode 700)

| File | Written by | Contents |
| --- | --- | --- |
| `N.sock` | QEMU | the chardev's socket |
| `N.lock` | helper | `flock`ed for the helper's lifetime: a second attach to port N fails at once. QEMU itself would accept the second client only after the first leaves, so without this a second attach would hang silently **[tested: a second client's bytes were echoed only after the first disconnected]** |
| `N.state` | attach, then helper | `key=value` lines, written atomically like `vm/persistent/state`: `mode` (`bridge` or `replay`), `device`, `baud`, `pid`, `started` (C-locale `ps -o lstart=`, as `started_at` records), `record`, `attached_at` |
| `N.stats` | helper, once a second and at exit | `device_state` (`open`, `waiting`), `bytes_to_vm`, `bytes_to_device`, `dropped_to_vm`, `dropped_to_device`, `reopens`, `last_error`, `record_error` (why the recording stopped being written, such as a full disk) |
| `N.log` | helper | its messages |

A device can be attached to one port only: the helper also `flock`s
`$QNX_MAC_HOME/serial/devices/<device basename>.lock`, so a second attach of the same device names the
port that has it.

### Opening the device

1. `sysopen(..., O_RDWR | O_NOCTTY | O_NONBLOCK)`: non-blocking so that a device that waits for
   carrier doesn't hang the open, and no controlling terminal.
2. `ioctl(TIOCEXCL)`: "No further opens are permitted except by root" (`tty(4)` on macOS 27.2)
   **[docs]**. On the board, with it set, every other open failed with `EBUSY` ("Resource busy"): in
   the same process, from another process, a blocking open, a read-only open. After the holder
   closed, an open succeeded. Without it, a second open succeeded, so two programs could read the
   same stream and each get part of it **[board]**. macOS pseudo-terminals accept the ioctl but don't
   enforce it (a second open succeeded in Perl and in Python) **[tested]**, so the host tests can't
   check it.
3. termios, with `POSIX::Termios`: input, output and local flags cleared (raw), `CS8 | CREAD |
   CLOCAL`, `setispeed`/`setospeed` to `--baud` (default 115200). On the CP2104, `tcsetattr` takes the
   standard rates up to 921600, and refuses any other rate (250000, 500000, 1000000 to 3000000) with
   `EINVAL`. The `IOSSIOSPEED` ioctl (`_IOW('T', 2, speed_t)`, `0x80085402`) takes all of those, and
   the speed then reads back as set **[board]**. So the helper uses `tcsetattr` with the standard rate
   nearest below, then `IOSSIOSPEED` with the exact rate. Accepting a rate doesn't prove the chip runs
   at it: `IOSSIOSPEED` took 3000000, above the CP2104's 2 Mbaud.
4. DTR and RTS: left as macOS sets them on open (both on), and `HUPCL` left on (macOS's default), unless
   `--reset` asks for a reset; see [termios and the control lines](#termios-and-the-control-lines).

### Copying

A `select` loop on the device and the socket, with non-blocking writes on both sides:

- **Device to VM.** Read up to 4 KiB, record it, write it to the socket. If the guest isn't reading,
  the PL011 or virtio queue fills, QEMU stops reading the socket, and the socket's buffer fills. The
  helper then keeps up to 256 KiB of its own, and past that drops new bytes and counts them in
  `dropped_to_vm`, as a UART overruns. It never stops reading the device, whose own buffer would
  overflow anyway.
- **VM to device.** Read from the socket, record it, write it to the device. While the device is
  away, the bytes are dropped and counted in `dropped_to_device`.
- **Socket end of file**: the VM has gone (stopped, crashed). The helper closes the device, writes
  its final stats and exits 0 **[tested: a spike bridge exited at once when its QEMU was killed with
  SIGKILL]**.
- **Device end of file, `EIO` or `ENXIO`**: the device has gone; see [Hot-plugging](#hot-plugging).
- SIGTERM, SIGINT, SIGHUP: close, final stats, remove `N.state`, exit 0.

## Commands and JSON

All under `qnx-mac vm serial`, with `--json` as everywhere else. Errors exit 1 with
`{"ok": false, "error": "..."}`, like the other `vm` commands.

### `qnx-mac vm serial list [--json]`

The ports, what is attached to each, and the Mac's serial devices. Doesn't need the VM to be
running: with it stopped, `ports` is empty and `vm` says so.

```json
{"ok": true, "vm": "running",
 "ports": [
  {"port": 2, "guest_device": "/dev/ser2", "kind": "uart", "attached": false},
  {"port": 3, "guest_device": "/dev/vcon3", "kind": "virtio", "attached": true, "mode": "bridge",
   "device": "/dev/cu.usbserial-0001", "baud": 921600, "pid": 41235, "attached_at": "2026-11-11T22:50:03Z",
   "device_state": "open", "bytes_to_vm": 18342, "bytes_to_device": 96, "dropped_to_vm": 0,
   "dropped_to_device": 0, "reopens": 1, "record": "/Users/me/recordings/a0.pcapng"}],
 "devices": [{"path": "/dev/cu.usbserial-0001", "port": 3}, {"path": "/dev/cu.usbserial-0002", "port": null}]}
```

`devices` lists `/dev/cu.*` without opening any of them. `kind` is `uart` or `virtio`. A port whose
helper has died (killed outright) is shown as not attached, and its stale files are removed, using
the same process-id-and-start-time check as `qemu_is_alive`.

### `qnx-mac vm serial attach <device> [--port N] [--baud B] [--record FILE] [--reset] [--json]`

```json
{"ok": true, "port": 3, "guest_device": "/dev/vcon3", "kind": "virtio", "device": "/dev/cu.usbserial-0001",
 "baud": 460800, "pid": 41235, "record": null, "reset": false, "device_state": "open"}
```

- `--reset` reboots the board once after opening it, with the sequence in
  [termios and the control lines](#termios-and-the-control-lines), so that a program in QNX (and a
  recording) sees the board's start-up from the beginning. Without it the lines aren't touched.

- `<device>` must be `/dev/cu.*`; a `/dev/tty.*` name gets an error saying to use the `cu` name,
  since opening `tty.*` waits for carrier on macOS.
- `--port` defaults to the lowest free port, trying the virtio ports first and `/dev/ser2` last, so
  that the UART is free for a program that needs a real UART driver; `--port 2` asks for it.
- Errors: the VM isn't running; the port or the device is taken (naming the holder's port and pid);
  the device doesn't exist or can't be opened (with `errno`'s message, for example "Resource busy"
  when another program has it); an invalid baud rate.

### `qnx-mac vm serial detach <port|device|--all> [--json]`

```json
{"ok": true, "detached": [{"port": 3, "device": "/dev/cu.usbserial-0001", "bytes_to_vm": 18342,
  "bytes_to_device": 96, "dropped_to_vm": 0, "dropped_to_device": 0, "reopens": 1}]}
```

Detaching a port with nothing attached succeeds with an empty list.

### `qnx-mac vm serial reset <port|device> [--json]`

Reboots the board attached to a port, without detaching it: the same sequence as `attach --reset`.

```json
{"ok": true, "port": 3, "device": "/dev/cu.usbserial-0001", "reset": true}
```

The helper does it (it holds the device), on a request through `serial/N.ctl`, the control socket
that [replay](replay.md#how) uses for steps.

### Changes to existing commands

- `vm status --json` adds `serial_ports` (the number of ports, 7) and `serial_attached` (how many
  are attached: a replay into several ports counts each).
- `vm stop --json` adds `serial_detached` (how many helpers it stopped).
- The usage text, `README.md` and `skills/qnx-mac/SKILL.md` get the new command in the same change.

## Several boards, hot-plugging, termios, ownership

### Several boards

Each board is its own `attach`, its own helper and its own port: six boards fill ports 3 to 8 and
leave `/dev/ser2`. At 460800 baud the board sent a 500-reply burst at the line's full rate, 46,139
bytes/s for 107,513 bytes, with no reply missing **[board]**; six such boards would be about 280 KB/s.
In the VM, six paced streams of 46,080 bytes/s into `/dev/vcon3` to `/dev/vcon8` at once, read by six
QNX programs, all arrived complete: 368,640 bytes each in 8.0 s. QEMU used about 160 % of a Mac core
meanwhile, against 1.5 % idle **[tested]**. The helpers' own CPU wasn't measured: the spike's Mac side
was six Perl writers, not bridges.

### Hot-plugging

On end of file, `EIO` or `ENXIO` from the device, the helper closes it, sets `device_state=waiting`,
records the event, and tries to open the same path every 200 ms with the same settings. The guest's
`/dev/serN` stays: the program sees silence, then data again. Writes in between are dropped and
counted. **[tested with a pseudo-terminal behind a symlink: the fake board unplugged itself halfway
through 40 frames, the helper reopened it, and all 40 frames came back through QEMU's second UART;
`reopens=1`.]** A pseudo-terminal whose other end closes reads as end of file; the real board, pulled
out, gave `ENXIO` ("Device not configured") **[board]**, below.

Reopening by path works when the path is stable across replugs. macOS names a USB serial port in
one of two ways **[tested: `ioreg -r -c IOSerialBSDClient` and the USB tree above each one]**:

- after the chip's **USB serial number**, when it has one: the CP2104 (`AppleUSBSLCOM`) with serial
  `01AB23CD` is `/dev/cu.usbserial-01AB23CD`. That name follows the board to any USB port.
- after its **USB location**, when it has none: a CH340 adapter (`1a86:7523`, `AppleUSBCHCOM`, no
  serial number) at location `0x01121200` was `/dev/cu.usbserial-112120`. Moved to another port or
  hub, it would come back under another name.

So for a chip without a serial number, `attach` warns that the name depends on the USB port, and the
helper's reopen-by-path only works if the device comes back where it was. Matching by USB serial
number or by vendor, product and location (from `ioreg`) instead of by path is an
[open question](#open-questions).

What a real unplug looks like, with the owner pulling the board's cable while a monitor held the port
(`TIOCEXCL`, 460800), pinged the firmware every 200 ms, and watched for the device to return
**[board]**:

- **Unplug**: the pending `read()` failed with `ENXIO` ("Device not configured", errno 6), and the
  device node `/dev/cu.usbserial-01AB23CD` was already gone at that moment. No write had failed before
  the read did. So the helper treats `ENXIO`, `EIO` and end of file alike as "gone", closes, and polls
  for the node.
- **Replug**: the node came back under the **same name** (the chip's serial number), 12.6 s after it
  went (most of that the owner waiting), and the first open on seeing it succeeded, with `TIOCEXCL` and
  the termios settings applied again.
- **The board rebooted**: USB powers it, so a replug is a power cycle. Its start-up message arrived
  0.1 s after the reopen, and it answered pings 1.1 s after it. A program in QNX therefore sees the
  board's start-up output after every replug, as after a reset, and must expect it. The helper records
  `device back` in the recording, and `reopens` counts it.

### termios and the control lines

- The Mac side owns the line settings: baud, 8N1, raw, no flow control. A guest `tcsetattr` changes
  only QNX's line discipline (above). `--baud` sets the rate; changing it means detach and attach.
- A guest can't change DTR or RTS: a socket chardev carries no modem lines. So a QNX program can't
  reset the board or put it into its bootloader by accident; only the Mac side can.

#### What the board's DTR and RTS do

On ESP32 boards like this one, DTR and RTS drive the chip's EN (reset) and IO0 (boot mode) pins
through two transistors. With "on" meaning asserted (`TIOCMBIS`), measured on the board by changing
one line at a time on an open port, then checking whether the firmware answered and whether it had
rebooted **[board]**:

| DTR | RTS | The board |
| --- | --- | --- |
| on | on | runs. This is what macOS sets on open (`TIOCMGET` right after `open()`: DTR and RTS on) |
| off | on | **held in reset** (EN low): no answer until a line changes; it boots when released |
| on | off | runs; IO0 is low, so the *next* reset starts the ROM bootloader instead of the firmware |
| off | off | runs |

- **Open and close are safe.** 30 cycles of open, check, close: with `HUPCL` on (macOS's default,
  which drops both lines together on close) and off, with 10 ms or 1.5 s between close and the next
  open. The firmware answered in every cycle and never rebooted **[board]**. A plain open, with the
  port at 115200 so that the ROM's boot message would show, received nothing **[board]**.
- **The danger is DTR off while RTS is on.** A program that drops DTR alone (some serial libraries'
  "DTR off" setting) holds the board in reset. Dropping both, one after the other, rebooted it when
  DTR went first, and not when RTS went first. Restoring them RTS first held it in reset again
  **[board]**. So the helper never changes one line on its own, except in the sequence below.
- **Reset sequence** (`attach --reset`, `vm serial reset`): DTR off (the board is held in reset), wait
  100 ms, RTS off (both off: the board boots normally, since IO0 is high at that moment), then DTR on,
  then RTS on, back to what open set. Tested twice in a row: exactly one boot each time, and the
  firmware answered afterwards **[board]**.
- **Bootloader** (what flashing tools do, not offered by qnx-mac): DTR off and RTS on for 100 ms, then
  DTR on and RTS off for 50 ms, then DTR off. The ROM printed `boot:0x7 (DOWNLOAD_BOOT ...)` and
  `waiting for download`, and the firmware stopped answering. One reset brought it back **[board]**.
- The boot messages of the ROM and second-stage bootloader are at 115200, the firmware at 460800, so
  after a reset a port at 460800 first receives about 1.8 KB that isn't valid at that rate. A frame
  decoder in the program skips it.
- Other boards may wire the lines differently. The defaults (lines untouched) are safe for any board
  that doesn't reset on a plain open; `--reset` is for this circuit, and the usage text says so.

### Who owns the device

While attached, the helper is the device's only user on the Mac: `TIOCEXCL` keeps other programs
(a terminal program, a flashing tool, another project's tools) from opening it, and they get "Resource
busy" **[board]**. root can still open it (`tty(4)`). `lsof <device>` names the helper as the holder
**[board]**, which `attach`'s error message suggests running when the device is busy. qnx-mac's own device lock stops a second
attach. qnx-mac doesn't know other tools' lock conventions: a project with its own board lock should
take that lock before calling `vm serial attach` and release it after `detach` (see the
[open questions](#open-questions)).

## What vm stop and a crash leave behind

| What happens | What is left | What cleans it |
| --- | --- | --- |
| `vm serial detach` | nothing: the helper closes the device and removes `N.state` | |
| `vm stop` | nothing | `vm stop` sends SIGTERM to every helper, waits up to 2 s, then SIGKILL, before stopping QEMU, and removes `serial/` once QEMU is gone. A QEMU stopped by SIGTERM removes its socket files itself **[tested]** |
| QEMU crashes or is killed (`kill -9`) | the socket files **[tested]**; the helpers exit by themselves on end of file **[tested]** | `vm start` removes `serial/*` before starting QEMU; QEMU also starts over a leftover socket file **[tested]** |
| A helper is killed (`kill -9`) | `N.state`, `N.stats`; the device is closed by the kernel, so it is free at once **[docs: a process's descriptors close when it exits]** | `vm serial list` and `attach` find the dead helper (process id and start time) and remove its files; QEMU accepts the next client **[tested: reconnecting after a client left]** |
| The Mac sleeps, or the USB hub resets | the device may disappear and come back | the helper's reopen loop **[hardware]** |
| `qnx-mac` is killed during `attach` | a helper that started, or a state file without one | the helper's own lock is the truth: `list` reports what the locks and process ids say |

## MCP tools

Following [mcp.md](../mcp.md#tool-conventions): names `qnx_serial_<verb>`, every field described,
refusals as text, failed operations with qnx-mac's JSON.

| Tool | Calls | Input | readOnly / destructive / idempotent |
| --- | --- | --- | --- |
| `qnx_serial_list` | `vm serial list --json` | none | true / false / true |
| `qnx_serial_attach` | `vm serial attach --json` | `device` (string matching `^/dev/cu\.[A-Za-z0-9._-]+$`), `port?` (2 to 8), `baud?` (50 to 4,000,000), `record_path?` (a path in a root, `.pcapng`), `reset?` (bool, default false) | false / false / false |
| `qnx_serial_detach` | `vm serial detach --json` | `port` (2 to 8) or `device`, or `all: true` | false / true / true |
| `qnx_serial_reset` | `vm serial reset --json` | `port` (2 to 8) or `device` | false / true / false |

The output is qnx-mac's JSON. A refusal if the VM isn't running ("start the VM with qnx_vm_start").
`qnx_status` adds `serial: [{port, guest_device, device?, device_state?}]`. `qnx_vm_stop`'s output adds
`serial_detached`.

The tools reach the user's real hardware, which no other qnx-mac tool does: whether they are listed by
default or only with a server option (`--allow-serial`, like `--allow-vm-shell`) is a decision for the
owner (see [README](README.md#decisions-for-the-owner)). `openWorldHint` stays false: nothing leaves
the Mac.

## Fallback: a pseudo-terminal in QNX over SSH

Not needed: `devc-virtio` drives QEMU's virtio consoles **[VM]**. Kept for a QNX image without
`devc-virtio`, or a guest where the virtio ports can't be added: `/dev/ser2` (the PL011) still gives
one real port. For more than one board, without changing QEMU or the image:

- qnx-mac builds a small relay for QNX with its own `qnx-clang`, `libexec`-side source, deployed into
  the VM like a run's program. On QNX it opens a pseudo-terminal pair (`devc-pty` is in the image:
  `startup.sh` starts `devc-pty -U 37:37`), makes a link `/dev/qnx-mac/serN` to the slave side, and
  copies between the master side and its standard input and output.
- The Mac helper runs it with `vm_ssh` (`ssh -T`), so the bytes travel over the SSH connection the VM
  already has. `restrict=on` stays, and no port is opened on the Mac.
- `vm_forward_port` (unused so far) is the other way in: a relay listening on a guest TCP port, with
  the Mac connecting through an `ssh -L`. That makes the program's end a socket, not a terminal, so the
  pseudo-terminal relay is preferred; the forward is kept for a program that wants TCP anyway.
- Costs: SSH's encryption under emulation, a few milliseconds more latency, a pseudo-terminal instead
  of a `/dev/ser` (termios works on it, the device name differs), and a relay process per port on QNX.

## Alternatives rejected

- **QEMU opening the Mac device directly** (`-chardev serial,path=/dev/cu.X`). The device would have
  to exist when the VM starts, and QEMU can't reopen it after it is unplugged; changing it means
  restarting the VM or QEMU's monitor (`chardev-change`, which qnx-mac runs without: `-monitor none`).
  QEMU doesn't take `TIOCEXCL`, there is nowhere to record, and replay would need a second mechanism.
- **QEMU as the client** (`reconnect-ms=`, connecting to a socket the helper listens on). It works,
  but QEMU then polls for every idle port, and the helper must exist before QEMU connects; with QEMU
  as the server, an attach is just a connect.
- **TCP sockets for the chardevs**: any local process could connect; a mode-700 directory of Unix
  sockets limits the ports to the user.
- **Hot-plugging guest devices**: virtio-mmio has no hot-plug, and a PL011 can't be added at run
  time. Fixed ports with a changing Mac side give the same result.

## Tests

In a new `tests/serial-host.sh` (fake QEMU, no QNX) and in `tests/vm-tests.sh` (real QNX):

- **Host, with a fake device**: the tests make a pseudo-terminal pair in pure Perl (`/dev/ptmx`, then
  the `TIOCPTYGRANT`, `TIOCPTYUNLK` and `TIOCPTYGNAME` ioctls) **[tested]**, with a symlink as the
  device path, so that unplugging is "close the master, remove the link" and plugging back in is a new
  pair and link **[tested]**. QEMU's side is a real QEMU running a bare-metal echo guest on the second
  PL011 (a 30-line C file built with Homebrew Clang for `aarch64-none-elf`) **[tested]**, which needs no
  SDP; or, faster, a Perl listener on the socket.
  - attach, data both ways, detach; counters match;
  - unplug and replug: data resumes, `reopens` counts, bytes to the device while it was away are
    dropped and counted;
  - a second attach of a port or of a device fails at once, naming the holder;
  - the guest not reading: `dropped_to_vm` grows past the buffer and the helper keeps reading;
  - QEMU killed: the helper exits, `list` shows nothing attached, `vm start` cleans `serial/`;
  - helper killed with SIGKILL: `list` cleans up, a new attach works;
  - a long `QNX_MAC_HOME` (over 104 bytes) works, because the paths are relative;
  - `serial/` is mode 700;
  - the QEMU command line has the serial devices after blk, net and rng (the slot order).
- **Real QNX** (`tests/vm-tests.sh`): `/dev/ser2` and `/dev/vcon3` to `/dev/vcon8` exist; a program
  reads data sent from a fake device on **every** port, so that a console on the wrong bus is caught;
  a program writes back; with nothing attached a program's write returns; a virtio port filled with
  nobody reading still works for the next reader (the flow-control case); `vm stop` leaves no helper
  and no `serial/`.
- **With a real board, opt-in** (`QNX_MAC_TEST_SERIAL_BOARD=/dev/cu.X /bin/bash tests/serial-board.sh`,
  skipped otherwise; never run in CI): `TIOCEXCL` refuses a second open; attach without `--reset`
  doesn't reboot an ESP32-style board (its ROM's `rst:` line at 115200 doesn't appear); `--reset`
  reboots it once; detach and attach again ten times without a reboot; `IOSSIOSPEED` rates read back.
  It needs only the ESP32 ROM's boot line, not any firmware's protocol. Unplugging stays a manual step
  in it ("unplug the board now"), with a time limit.

## Size and order of work

**Large.** Image and QEMU changes (small), the helper (medium: about 300 lines of Perl), three commands
with JSON and usage text (medium), the tests (medium), MCP tools (small).

1. Ports in QEMU and the image, with the VM spike's driver lines; `vm stop` and `vm start` cleanup.
2. The helper and `attach`, `detach`, `list`.
3. Recording ([replay.md](replay.md)), which hooks into the helper.
4. MCP tools.

## Open questions

1. Name the virtio ports `/dev/vconN`, as the driver does, or add `/dev/serN` links? (Not tried.)
2. The helpers' own CPU with six boards attached, measured with the real helper.
3. `tcflush` on a virtio port, to drop what was kept while nobody read.
4. Does the Mac sleeping, or a USB hub resetting, look like an unplug? **[hardware]**
5. Do the other five boards behave like this one? Same model, so probably; the opt-in board test
   checks each.
6. Seven fixed ports, or a `vm start --serial-ports N` option (which changes the image fingerprint)?
7. Should `attach` accept a USB serial number (or vendor, product and location for chips without one)
   instead of a path?

Answered in the VM: `devc-virtio` drives QEMU's virtio consoles (as `/dev/vconN`, with flow control on, each
console on its own bus); a write with nothing attached returns; throughput and CPU with six ports.

Answered by the board tests: open and close don't reset the board, and which line changes do;
`TIOCEXCL` works and gives "Resource busy"; rates above 921600 and non-standard rates need
`IOSSIOSPEED`; the firmware's rate is 460800; an unplug gives `ENXIO` and the board comes back under the
same name, rebooted; how USB groups the bytes ([replay.md](replay.md#what-the-timestamps-mean)).

## Spikes and how to repeat them

The spike files live outside the repository (the scratch directory of the design session); the
commands below are enough to repeat them.

- **UARTs in the device tree**: `qemu-system-aarch64 -machine virt-8.2,dumpdtb=f.dtb -cpu cortex-a710
  -m 1G -display none -serial null -serial null`, then `dtc -I dtb -O dts f.dtb | grep -A6 pl011@`.
- **virtio slots**: `printf 'info qtree\nquit\n' | qemu-system-aarch64 -machine virt-8.2 ... -monitor
  stdio -S <the persistent VM's devices> -chardev null,id=c1 -device virtio-serial-device -device
  virtconsole,chardev=c1 ...`, then look for `mmio 000000000a00...` above each `dev: virtio-*-device`.
- **Drivers**: `qnx-mac container bash -c 'use $QNX_TARGET/aarch64le/sbin/devc-virtio'`, and
  `ntoaarch64-readelf -d` for their libraries.
- **Echo guest**: a bare-metal C program that copies bytes from the PL011 at `0x09040000` back to it,
  upper-cased, built with `clang --target=aarch64-none-elf -ffreestanding -nostdlib -fuse-ld=lld
  -Wl,-Ttext=0x40080000`, run with `-chardev socket,id=ser2,path=s2.sock,server=on,wait=off -serial
  file:console.log -serial chardev:ser2 -kernel echo.elf`. Results: connect and echo; reconnect and
  echo; a second client waits until the first leaves; a leftover socket file doesn't stop QEMU; the
  helper exits when QEMU is killed.
- **Bridge**: a fake board on a pseudo-terminal sending 40 lines 50 ms apart, unplugging for a second
  halfway; the prototype helper at 921600 baud. Result: "sent 40, got 40 echoes back", `reopens=1`,
  351 bytes each way.
- **The board** (`/dev/cu.usbserial-01AB23CD`; `lsof` first showed nobody had it open). Perl
  scripts with the modem-line ioctls (`TIOCMGET` `0x4004746a`, `TIOCMBIS` `0x8004746c`, `TIOCMBIC`
  `0x8004746b`), a frame codec checked against the framing crate's own decoder (10 of 10 frames), and the
  firmware's link test:
  - open, `TIOCMGET`, listen at 115200 for 3 s: DTR and RTS on, `HUPCL` on, nothing received;
  - DTR off, RTS on 100 ms, RTS off, listen at 115200: `rst:0x1 (POWERON_RESET),boot:0x17
    (SPI_FAST_FLASH_BOOT)` and the bootloader's log, then noise: the firmware's rate is another;
  - the same reset, listening at 230400, 460800 and 921600, decoding frames: CRC-valid frames only at
    460800 (one start-up message and 13 log messages);
  - 30 cycles of open, wait 0.9 s for a start-up message, send an echo, close, in three variants: no
    start-up message, an answer every time;
  - one line at a time, and the reset and bootloader sequences, as in the table above;
  - `TIOCEXCL`, then opens of every kind from this and another process;
  - every rate from 9600 to 3000000 with `tcsetattr`, then `IOSSIOSPEED`;
  - timing: see [replay.md](replay.md#what-the-timestamps-mean).
  - an unplug monitor: it held the device, pinged the firmware every 200 ms, and logged the error,
    the node, the delay, the name and the reboot while the owner pulled the cable and plugged it back:
    `17.067 read error: Device not configured (errno 6); node exists: no`, then `29.698 back after
    12.6s under the same name`, `29.813 READY: the board booted`, `30.810 firmware answering again`.

The board was left running its firmware (it answered an echo after the last test), with no process
holding the port.
- **The VM** (2026-11-12): a second persistent VM in a scratch `QNX_MAC_HOME`, from a scratch copy of
  `bin/qnx-mac` with the snippets and QEMU options of [What changes in qnx-mac](#what-changes-in-qnx-mac),
  stopped afterwards. In QNX, a Rust program (`read` decodes frames; `drain` and `blast` count bytes;
  `burst` sends the board's link-test command and counts the replies) run with `qnx-mac run`; on the
  Mac, the prototype bridge and fake board, or Perl readers and writers on the sockets:
  - `ls /dev`, `pidin`, `slog2info`: the drivers, `/dev/ser2`, `/dev/vcon3` to `/dev/vcon8`;
  - 200 frames from the fake board through the bridge into `/dev/ser2` and `/dev/vcon3`: all 200;
  - 1,000 bytes into each virtio socket: only `/dev/vcon3` at first (the consoles on one bus), all six
    after adding `bus=`;
  - each driver restarted by hand with other options for the flow-control tests (started with its
    output redirected: one started over `vm shell` without that kept the SSH session open);
  - the throughput table above, and six ports at once;
  - **the board end to end**: the bridge attached A2 to port 3 with the reset sequence and recorded
    it; the QNX program read the board's 14 start-up frames (and skipped 661 segments of its
    115200-baud boot text), then sent a 500 × 200 burst command, which came back complete: 500
    replies, no gaps, 107,513 bytes at 45,985 bytes/s, the first 11.9 ms after the program wrote the
    command (2 to 3 ms for an echo straight from the Mac);
  - `vm stop` with the bridge attached to A2: the bridge saw the socket close and exited, A2 was free
    (`lsof`), `serial/` was empty, no QEMU left.
