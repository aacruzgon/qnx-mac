# Serial bridge: a Mac serial device as a serial port in the VM

Status: design, not implemented. Working name `qnx-mac vm serial`.

A QNX program in qnx-mac's persistent VM should be able to read and write a serial device that is
plugged into the Mac (`/dev/cu.*`, for example a USB-serial board), by opening a serial port in QNX,
`/dev/serN`, as it would on hardware. This document says how, what the spikes showed, and what is
still open.

Every claim is labelled:

- **[tested]**: run on this Mac on 2026-11-11, with the command or spike named;
- **[docs]**: from the documentation cited, not run;
- **[VM pending]**: needs the persistent VM, not run yet;
- **[hardware]**: needs a real USB-serial device, which the spikes never opened.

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
  UART (`devc-serpl011`) as `/dev/ser2`, and virtio consoles (`devc-virtio`) as `/dev/ser3` to
  `/dev/ser8`.
- `qnx-mac vm serial attach /dev/cu.X` starts a small Perl helper on the Mac that opens the device,
  sets its baud rate and raw mode, and copies bytes between the device and one of those sockets.
  Unplugging the device and plugging it back in doesn't disturb the guest: `/dev/serN` stays, goes
  quiet, and carries data again when the device comes back.
- The same helper records the traffic ([replay.md](replay.md)) and plays recordings back into a port.
- Seven ports: enough for six boards at once, plus one.
- Fallback if `devc-virtio` doesn't work with QEMU's virtio console: a pseudo-terminal in QNX
  carried over SSH, with no change to QEMU or the image.

## Sources and versions

| What | Version | How it was used |
| --- | --- | --- |
| QEMU | 11.1.3 (Homebrew, `brew info qemu`: installed 11.1.3, stable 11.1.3) | `-machine virt-8.2,dumpdtb=`, `info qtree`, socket chardevs with a bare-metal guest |
| QNX SDP 8.0 | the `qnx-mac-sdp` volume | `use devc-serpl011`, `use devc-virtio` (QNX's documented usage tool), `ntoaarch64-readelf -d` for each driver's libraries, the image's `startup.sh` and `ifs.build` that mkqnximage writes |
| macOS | 27.2.1 (26B131) | `tty(4)`, `connect(2)`, pseudo-terminals, Perl 5.34 (`/usr/bin/perl`) |
| Apple tcpdump | 4.99.1 (Apple version 161), libpcap 1.10.1 | reading the spike's recordings |
| QEMU documentation | qemu.org "Invocation", chardev backends, as of 2026-11 | `server=on,wait=off` semantics |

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
  | 1st `virtio-serial-device` | 28 | `0xa003800` | 76 | `/dev/ser3` |
  | 2nd `virtio-serial-device` | 27 | `0xa003600` | 75 | `/dev/ser4` |
  | ... `k`-th | `29 - k` | `0xa003a00 - 0x200·k` | `77 - k` | `/dev/ser(k+2)` |

  (`info qtree` in QEMU's monitor, with two `virtio-serial-device` each holding one `virtconsole`.)
  One `virtconsole` per `virtio-serial-device` keeps one port per transport, which is what a QNX
  driver instance takes.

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
- Whether `devc-virtio` works with QEMU's `virtio-serial-device` (its usage text's example is a QNX
  hypervisor `vdev virtio-console`) **[VM pending]**. This is the main thing the VM spike settles.

### What changes in qnx-mac

1. `vm_snippet system_files.custom` adds `[perms=755] bin/devc-virtio=sbin/devc-virtio`, next to
   `sshd-auth`.
2. `vm_snippet post_start.custom` starts the drivers, after `sshd`:

   ```sh
   devc-serpl011 -E -F -u2 0x9040000,40
   devc-virtio -E -F -u3 0xa003800,76
   devc-virtio -E -F -u4 0xa003600,75
   ...                                   # through -u8 0xa002e00,71
   ```

   Both change the image's fingerprint (`vm_fingerprint` hashes the snippets), so the first `vm start`
   after the change rebuilds the image once, as any snippet change does.
3. `vm_start_qemu` runs QEMU in `$VM_P` (`cd "$VM_P"` in its subshell) and adds, for port 2,
   `-chardev socket,id=qser2,path=serial/2.sock,server=on,wait=off -serial chardev:qser2`, and for
   ports 3 to 8,
   `-chardev socket,id=qserN,path=serial/N.sock,server=on,wait=off -device virtio-serial-device -device virtconsole,chardev=qserN`.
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

- `/dev/ser2` (a UART driver) and `/dev/ser3` to `/dev/ser8` (virtio consoles), all io-char devices
  in raw mode, without flow control. They exist whether or not anything is attached on the Mac.
- With nothing attached: reads block (no data arrives) and writes are thrown away by QEMU's socket
  chardev, so a program that writes doesn't hang **[docs: QEMU drops data written to an unconnected
  socket chardev; VM pending]**.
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
| `N.stats` | helper, once a second and at exit | `device_state` (`open`, `waiting`), `bytes_to_vm`, `bytes_to_device`, `dropped_to_vm`, `dropped_to_device`, `reopens`, `last_error` |
| `N.log` | helper | its messages |

A device can be attached to one port only: the helper also `flock`s
`$QNX_MAC_HOME/serial/devices/<device basename>.lock`, so a second attach of the same device names the
port that has it.

### Opening the device

1. `sysopen(..., O_RDWR | O_NOCTTY | O_NONBLOCK)`: non-blocking so that a device that waits for
   carrier doesn't hang the open, and no controlling terminal.
2. `ioctl(TIOCEXCL)`: "No further opens are permitted except by root" (`tty(4)` on macOS 27.2)
   **[docs]**. Another program opening the same `/dev/cu.*` then fails with `EBUSY` while the bridge
   holds it **[hardware]**: macOS pseudo-terminals accept the ioctl but don't enforce it (a second open
   succeeded in Perl and in Python) **[tested]**, so the tests can't check this and a real device must.
3. termios, with `POSIX::Termios`: input, output and local flags cleared (raw), `CS8 | CREAD |
   CLOCAL`, speed set with `setispeed`/`setospeed` to `--baud` (default 115200). On a pseudo-terminal
   115200, 921600 and 3000000 all read back as set **[tested]**; a real CP2104 at speeds macOS doesn't
   list as standard may need the `IOSSIOSPEED` ioctl instead **[hardware]**.
4. `HUPCL`: kept or cleared per `--hangup`; see [termios and the control lines](#termios-and-the-control-lines).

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
  {"port": 3, "guest_device": "/dev/ser3", "kind": "virtio", "attached": true, "mode": "bridge",
   "device": "/dev/cu.usbserial-0001", "baud": 921600, "pid": 41235, "attached_at": "2026-11-11T22:50:03Z",
   "device_state": "open", "bytes_to_vm": 18342, "bytes_to_device": 96, "dropped_to_vm": 0,
   "dropped_to_device": 0, "reopens": 1, "record": "/Users/me/recordings/a0.pcapng"}],
 "devices": [{"path": "/dev/cu.usbserial-0001", "port": 3}, {"path": "/dev/cu.usbserial-0002", "port": null}]}
```

`devices` lists `/dev/cu.*` without opening any of them. `kind` is `uart` or `virtio`. A port whose
helper has died (killed outright) is shown as not attached, and its stale files are removed, using
the same process-id-and-start-time check as `qemu_is_alive`.

### `qnx-mac vm serial attach <device> [--port N] [--baud B] [--record FILE] [--hangup on|off] [--json]`

```json
{"ok": true, "port": 3, "guest_device": "/dev/ser3", "kind": "virtio", "device": "/dev/cu.usbserial-0001",
 "baud": 921600, "pid": 41235, "record": null, "device_state": "open"}
```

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

### Changes to existing commands

- `vm status --json` adds `serial_ports` (the number of ports, 7) and `serial_attached` (how many
  have a helper).
- `vm stop --json` adds `serial_detached` (how many helpers it stopped).
- The usage text, `README.md` and `skills/qnx-mac/SKILL.md` get the new command in the same change.

## Several boards, hot-plugging, termios, ownership

### Several boards

Each board is its own `attach`, its own helper and its own port: six boards fill ports 3 to 8 and
leave `/dev/ser2`. At 921600 baud a board can send about 92 KB/s, six about 550 KB/s. Whether the
emulated VM keeps up with that, and how much CPU the helpers take, is **[VM pending]**.

### Hot-plugging

On end of file, `EIO` or `ENXIO` from the device, the helper closes it, sets `device_state=waiting`,
records the event, and tries to open the same path every 200 ms with the same settings. The guest's
`/dev/serN` stays: the program sees silence, then data again. Writes in between are dropped and
counted. **[tested with a pseudo-terminal behind a symlink: the fake board unplugged itself halfway
through 40 frames, the helper reopened it, and all 40 frames came back through QEMU's second UART;
`reopens=1`.]** A pseudo-terminal whose other end closes reads as end of file; a real USB device that
is pulled out gives `ENXIO` or `EIO` **[hardware]**.

Reopening by path works when the path is stable across replugs. For CP2104 boards the path is
`/dev/cu.usbserial-<USB serial number>`, so it should be: macOS's built-in driver names the port
after the chip's serial number, as the owner's board inventory records it **[not verified here;
hardware]**. A device whose name includes a location instead could come back
under another name; `attach` takes the path the user gives, and the [open questions](#open-questions)
include matching by USB serial number instead.

### termios and the control lines

- The Mac side owns the line settings: baud, 8N1, raw, no flow control. A guest `tcsetattr` changes
  only QNX's line discipline (above). `--baud` sets the rate; changing it means detach and attach.
- Boards with an automatic reset circuit (an ESP32 DevKit's DTR and RTS lines driving EN and IO0) can
  reset when the port is opened or closed. macOS raises DTR and RTS on open and, with `HUPCL` set,
  lowers them on the last close. Whether that resets a board depends on its circuit, so the defaults
  (`--hangup on`: leave `HUPCL` as macOS sets it) need a real-board check, and `--dtr`/`--rts` options
  may be needed **[hardware]**.

### Who owns the device

While attached, the helper is the device's only user on the Mac: `TIOCEXCL` keeps other programs
(a terminal program, a flashing tool, another project's tools) from opening it, and they get "Resource
busy" **[docs; hardware]**. root can still open it (`tty(4)`). qnx-mac's own device lock stops a second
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
| `qnx_serial_attach` | `vm serial attach --json` | `device` (string matching `^/dev/cu\.[A-Za-z0-9._-]+$`), `port?` (2 to 8), `baud?` (50 to 4,000,000), `record_path?` (a path in a root, `.pcapng`) | false / false / false |
| `qnx_serial_detach` | `vm serial detach --json` | `port` (2 to 8) or `device`, or `all: true` | false / true / true |

The output is qnx-mac's JSON. A refusal if the VM isn't running ("start the VM with qnx_vm_start").
`qnx_status` adds `serial: [{port, guest_device, device?, device_state?}]`. `qnx_vm_stop`'s output adds
`serial_detached`.

The tools reach the user's real hardware, which no other qnx-mac tool does: whether they are listed by
default or only with a server option (`--allow-serial`, like `--allow-vm-shell`) is a decision for the
owner (see [README](README.md#decisions-for-the-owner)). `openWorldHint` stays false: nothing leaves
the Mac.

## Fallback: a pseudo-terminal in QNX over SSH

If `devc-virtio` can't drive QEMU's virtio console **[VM pending]**, `/dev/ser2` (the PL011) still
gives one real port. For more than one board, without changing QEMU or the image:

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
- **Real QNX** (`tests/vm-tests.sh`): `/dev/ser2` to `/dev/ser8` exist; a program reads frames sent
  from a fake device on each kind of port and writes back; with nothing attached a program's write
  returns; `vm stop` leaves no helper and no `serial/`.
- `TIOCEXCL` and real unplugging can't be tested without a device; they go in a manual checklist for
  one real board.

## Size and order of work

**Large.** Image and QEMU changes (small), the helper (medium: about 300 lines of Perl), three commands
with JSON and usage text (medium), the tests (medium), MCP tools (small).

1. Ports in QEMU and the image, with the VM spike's driver lines; `vm stop` and `vm start` cleanup.
2. The helper and `attach`, `detach`, `list`.
3. Recording ([replay.md](replay.md)), which hooks into the helper.
4. MCP tools.

## Open questions

1. Does `devc-virtio` drive QEMU's `virtio-serial-device` and `virtconsole` over MMIO? **[VM pending]**
   If not: one UART plus the SSH fallback.
2. Does a program's write to an unattached port return at once? **[VM pending]**
3. Throughput and CPU with six ports busy under TCG emulation. **[VM pending]**
4. DTR and RTS on open and close with the boards' reset circuit, and whether `--dtr`/`--rts` are
   needed. **[hardware]**
5. `TIOCEXCL` on a real `/dev/cu.usbserial-*`, and the error another program gets. **[hardware]**
6. Baud rates above 230400 on the CP2104 through `tcsetattr`, or whether `IOSSIOSPEED` is needed.
   **[hardware]**
7. Seven fixed ports, or a `vm start --serial-ports N` option (which changes the image fingerprint)?
8. Should `attach` accept a USB serial number instead of a path?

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
