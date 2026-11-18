# Serial devices: a board on the Mac as /dev/serN in QNX

The persistent VM has seven serial ports: `/dev/ser2` (a UART, which drops bytes above about 100 KB/s)
and `/dev/ser3` to `/dev/ser8` (lossless virtio ports, also named `/dev/vcon3` to `/dev/vcon8`).
A Mac serial device (`/dev/cu.*`, a board on USB) is bridged to one of them, and a program opens that
`/dev/serN` as on hardware:

```sh
qnx-mac vm serial list --json                         # ports, what is on each, and the Mac's /dev/cu.* devices
qnx-mac vm serial attach /dev/cu.X --baud 460800 [--port N] [--record FILE] [--reset] --json
qnx-mac vm serial detach <port|/dev/cu.X|--all> --json   # byte counts; closes the recording
qnx-mac vm serial reset <port> --json                 # reboot an ESP32-style board (DTR/RTS drive reset)
qnx-mac serial record /dev/cu.X --output F.pcapng --duration 30 --json   # no VM needed
qnx-mac serial info F.pcapng --json                   # interfaces, bytes each way, span, events
qnx-mac vm serial replay F.pcapng [--port N] [--speed X | --max | --step] [--capture C.pcapng] --json
qnx-mac vm serial step <port> [--packets N | --seconds S] --json
```

- Use the `/dev/cu.*` name, never `/dev/tty.*`. Only one bridge per device and per port; an attach
  to a taken one fails with `"ok": false` naming the holder. Another program holding the device gives
  "Resource busy": ask the user to close it (`lsof <device>` names it); don't kill it.
- The baud rate is set on the Mac (`--baud`); the program's own `tcsetattr` rate is ignored, but it
  must still set raw mode (`cfmakeraw`) on its port. DTR and RTS are never touched unless you ask
  (`--reset`, `vm serial reset`), so attaching doesn't reboot the board.
- Attach the board, then `qnx-mac run` the program with the port as an argument: bytes that arrive
  before it opens the port are kept for it (a few kilobytes). Unplugging is survived: the port goes
  quiet, `device_state` is `waiting`, and data flows again when it is back.
- To test without the board: record once (`--record` or `serial record`), then `vm serial replay` it
  into a port before each run. `--step` sends nothing until `vm serial step`, so you can check the
  program's reaction after each packet; a step that fails with "stalled" means the program isn't
  reading the port, so fix that rather than stepping again. A replay never drops bytes and ends after its last packet
  (with `--capture`, at `detach`). Recordings are the user's data: write them where the user says,
  never into the repository, and never overwrite one (qnx-mac refuses).
- A recording or capture that can't be written any more (a full disk) stops while the bridge or
  replay goes on: `list` and `detach` give the reason in `record_error`. Tell the user; the file
  keeps what was written before.
- `vm stop` detaches everything. One-shot runs have no serial ports.
