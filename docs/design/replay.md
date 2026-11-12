# Recording and replay of serial traffic

Status: implemented (2026-11-12) as `vm serial attach --record`, `serial record`, `serial info`,
`vm serial replay` and `vm serial step`; the README's "Recording and replay" is the user's
reference. Builds on [serial-bridge.md](serial-bridge.md). Where the implementation settles an open
question or adds to the design:

- Merging only towards the device, within 1 ms (question 1, as the owner decided).
- Replay into a live bridge's port isn't supported (question 2): the port is taken.
- No `serial record --reset` (question 3): `vm serial attach --reset --record` captures a board's
  start-up; adding the option later changes nothing else.
- With `--capture`, the replay records what was played as well as what the program wrote back, and
  keeps the port after its last packet until `detach`, so that the program's last answer is kept.
- A replay that ends on its own leaves its result in `N.last`, which `list` shows on the free port
  as `last_replay`; `detach` of a replay into several ports (`--map`) stops all of them.

Record a serial device's byte stream on the Mac with timestamps, and play it back later into a port
in the VM, through the same bridge, in real time, faster, or a step at a time. The recording knows
nothing about what the bytes mean: raw bytes, which direction they went, and when.

Labels as in [serial-bridge.md](serial-bridge.md): **[tested]** (run on 2026-11-11), **[docs]**,
**[board]** (run against the real board described in [serial-bridge.md](serial-bridge.md#the-board)),
**[VM]** (in a persistent VM, 2026-11-12), **[hardware]**.

## Contents

- [Summary](#summary)
- [File format: pcapng](#file-format-pcapng)
- [Recording](#recording)
- [Replay](#replay)
- [Commands and JSON](#commands-and-json)
- [MCP tools](#mcp-tools)
- [Where recordings live](#where-recordings-live)
- [Tests](#tests)
- [Size](#size)
- [Open questions](#open-questions)
- [Spikes](#spikes)

## Summary

- Format: **pcapng**, one interface per device, one packet per read or write, nanosecond timestamps,
  the direction in each packet's flags, the baud rate in the interface's `if_speed`. Standard tools
  read it (tcpdump does **[tested]**), a crash leaves a readable file, and several boards fit in one
  file on one clock.
- Recording is an option of the bridge (`vm serial attach --record`) and a command of its own that
  needs no VM (`qnx-mac serial record`).
- Replay is the bridge with a file instead of a device: `qnx-mac vm serial replay <file> --port N`
  with `--speed <factor>`, `--max` or `--step`, and `qnx-mac vm serial step` to advance a stepped
  replay.
- Real time keeps the recorded span to within a few milliseconds and never drifts **[tested]**.
- End to end: a recording of the real board, replayed into a QNX program at 1×, 4× and full speed,
  gave it the same 515 frames each time **[VM]**.

## File format: pcapng

### Layout

| pcapng block | Used for |
| --- | --- |
| Section Header Block | `shb_userappl` = `qnx-mac <version>`, `shb_hardware`/`shb_os` = the Mac, `opt_comment` = the command line that recorded it |
| Interface Description Block, one per device | link type `LINKTYPE_USER0` (147), snap length 262144, `if_name` = the device path, `if_description` = the user's label (`--label`), `if_tsresol` = 9 (nanoseconds), `if_speed` = the baud rate |
| Enhanced Packet Block, one per chunk | the bytes as read from or written to the device, the time, `epb_flags` direction: 1 inbound (from the device), 2 outbound (to the device) |
| Interface Statistics Block | an event on that interface: `opt_comment` = `device gone`, `device back`, `recording stopped`; `isb_ifdrop` = the packets dropped so far, as the specification defines it: chunks read from the device or the VM that the bridge couldn't pass on, in whole or in part (the bytes are in `vm serial list`'s counters) |

### Why pcapng

- **Timing and direction per chunk, in the format itself.** Nanosecond timestamps per packet,
  inbound and outbound flags, per-interface metadata (device, baud): exactly what a byte stream needs,
  without inventing fields.
- **Several devices, one clock.** Six boards recorded together are six interfaces in one file, so a
  replay keeps their relative timing.
- **Tools exist.** tcpdump reads it, with timestamps and hex **[tested: Apple tcpdump 4.99.1, libpcap
  1.10.1]**; Wireshark and its `editcap` (cut a time range) and `mergecap` (combine recordings) are
  the usual tools for it **[docs; not installed here]**. A user can write a Wireshark dissector for
  their own protocol on `USER0` without qnx-mac knowing it.
- **Crash-safe.** Blocks are self-delimiting and written whole, so a recording cut off mid-block reads
  up to the last complete block **[tested: the spike's 375-packet recording, cut at 9,000 bytes in the
  middle of a block, read back as its first 181 packets]**.
- **Simple to write and read in Perl** with `pack`/`unpack`: the spike's writer and reader are about
  60 lines **[tested]**.

Considered and rejected:

- **JSON lines with base64 data**: easy to read anywhere, but a third larger at least, no tools for
  timing or direction, and per-line parsing cost at high rates.
- **Raw bytes plus a separate timing index**: compact, but two files that must stay together, and no
  standard reader.
- **A qnx-mac binary format**: no tools, and a format to document and version.
- **The classic pcap format**: no per-interface metadata, no direction flags, and one link type per
  file.

### Two compatibility findings from the spike

- A snap length of 0 ("no limit" in the pcapng specification) made Apple's libpcap reject every
  packet ("invalid packet capture length 8, bigger than snaplen of 524288"); 262144 works **[tested]**.
- Zero-length packets, which the spike first used for "device gone" marks, are refused by tcpdump
  ("Invalid header: caplen==0"), so events are Interface Statistics Blocks, which it accepts and
  skips **[tested]**.

### What the timestamps mean

- The time the Mac's `read()` returned the bytes, not when the board sent them. The USB adapter
  collects bytes into packets, and the Mac receives them a packet at a time. Measured on the board's
  CP2104 at 460800 baud **[board]**:
  - In a continuous stream (500 replies of 200 bytes, 107,513 bytes at the line's full rate), every
    one of 1,680 reads returned exactly **64 bytes**, the CP2104's USB packet size (one was 57 bytes).
    Reads came 0.8 to 2.2 ms apart: median 1.02 ms, 90th percentile 2.04 ms. Those are whole 1 ms USB
    frames, while 64 bytes take 1.39 ms on the line.
  - Short messages: an exchange under 64 bytes (the firmware's acknowledgement and its reply, sent
    back to back) arrived in **one** read 20 times out of 20. 75 bytes arrived in two reads 19 times
    out of 20, 135 bytes in two, 335 bytes in six, the reads 64 bytes each but the last.
  - Round trip, from writing a 4-byte echo request to its reply: median 2.1 to 2.7 ms over several
    runs, worst 3.8 ms; for 1,000 bytes each way, 47 ms, close to the 43 ms of line time.
- So a timestamp says when a USB packet of up to 64 bytes reached the Mac. Bytes in one packet
  share a time, back-to-back messages can share one, and the clock's real resolution is about 1 ms.
  A replay reproduces the packets' timing, not the line's byte timing. That is enough for messages
  tens of milliseconds apart; it can't measure gaps inside a packet.
- Wall-clock time at the start of the recording plus a monotonic clock's offset since then, so that
  a clock change during a recording doesn't make time jump **[tested: `CLOCK_MONOTONIC` through
  `Time::HiRes`]**.

### File size

One block per chunk costs 32 bytes plus padding. From the device, chunks are USB packets of up to 64
bytes (above), so a board sending continuously at 460800 baud (46 KB/s) records at about 69 KB/s,
250 MB an hour; real sensor traffic is far less. Towards the device, QEMU hands the guest's writes to
the socket a byte at a time: the spike's echo guest wrote 351 bytes in 332 chunks **[tested]**.

Neither `serial info` nor a replay holds a recording in memory: `info` adds it up as it reads, and a
replay keeps a 22-byte index entry per packet (time, file offset, length, interface) and reads each
packet's bytes from the file as it plays it. Ten minutes at that rate (432,000 packets, 47 MB):
`serial info` peaks at 16 MB in 1.5 s, and the replay at 36 MB while it loads (2 s), its helper then
at 7 MB; reading the packets whole took 330 to 380 MB and 164 MB **[tested]**.

So the two directions are treated differently:

- **From the device**: every read is its own packet. Each one is a USB packet, the finest timing
  there is; merging would only blur it.
- **To the device**: consecutive chunks that arrive within 1 ms are merged into one packet stamped
  with its first byte's time (`--merge-us`, default 1000; 0 keeps every chunk). This costs at most
  1 ms of timing that the board couldn't see anyway, since its own USB adapter groups what it
  receives.

## Recording

### While bridging

`qnx-mac vm serial attach /dev/cu.X --record run1.pcapng`: the helper writes both directions as it
copies them, plus "device gone" and "device back" events. The file is closed properly on detach, on
`vm stop` and when the VM goes away, and is readable even if the helper is killed.

### Without the VM

`qnx-mac serial record <device>... --output <file> [--baud B] [--duration S] [--label NAME]...`
opens one or more devices with the same code as the helper (exclusive, raw, reopen on replug), records
what they send until Ctrl-C or `--duration`, and writes nothing to them. It needs no VM or container:
the way to capture data from boards for replay later.

```json
{"ok": true, "output": "/Users/me/recordings/bench.pcapng", "seconds": 61.2,
 "interfaces": [{"index": 0, "device": "/dev/cu.usbserial-0001", "label": "A0", "baud": 460800,
   "packets": 9120, "bytes": 551040, "reopens": 0}]}
```

## Replay

### What is played

The inbound packets (from the device) of one interface, or of several interfaces into several ports
at once (`--map 0=3 --map 1=4`), on one schedule. Outbound packets in the file (what the guest
or the Mac wrote to the device at recording time) are not played: they are what the program under
test is expected to produce, and `--capture` records what it actually produces now, for comparing.

### How

The replay process takes the port as a bridge does (same locks, `mode=replay` in `N.state`) and
writes into the port's socket.

- **Real time and speed factors** (`--speed 1`, the default, or `--speed 4`, `--speed 0.5`). Each
  packet's due time is computed from the start of the replay, not from the previous packet, so
  lateness never accumulates **[tested: 40 packets over a recorded 3.707 s replayed in 3.708 s to
  3.711 s]**. The process sleeps until 2 ms before a packet is due and then waits actively, which cut
  the median lateness from 3.9 ms to 1.6–1.9 ms at 1×, with a worst case of 3 to 8 ms **[tested on
  this Mac under normal load]**. That is enough for sensor streams at tens to hundreds of messages a
  second, not for timing-exact protocols.
- **As fast as the guest takes it** (`--max`): no waiting; the guest's reading paces it. 40 packets
  in 9 ms into the echo guest **[tested]**.
- **Stepped** (`--step`): nothing is sent until `qnx-mac vm serial step <port>` asks, for one packet,
  `--packets N`, or `--seconds S` of recorded time. The replay process listens on `serial/N.ctl` (a
  Unix socket, relative path for the 104-byte limit) for those requests. With `--map`, each port goes
  at its own pace: a step on a port sends only that port's next packets, its result counts that
  port's alone (`sent_packets`, `position_seconds`, `remaining_packets`, `done`), and the replay
  ends once every port is done. A step returns once its packets are in the port; if the replay
  stays stalled for 5 s (the program in QNX isn't reading), it fails saying so, and its packets stay
  queued until the program reads.
- `--from S` and `--to S` (seconds from the recording's start) choose a part; `--loop` repeats it.
  At `--speed`, a pass ends at `--to`, or one average packet interval after the part's last packet,
  so that the next pass's first packet doesn't go out with the last one; a part with no length (one
  packet, or all at one time) without `--to` is refused, since it would repeat as fast as QNX reads,
  which is what `--max` is for.
- Backpressure: unlike the live bridge, replay **never drops** bytes. If the guest stops reading,
  replay waits, and reports how late it fell (`late_ms_max`, `stalled_seconds`).

When the replay ends (the last packet, `--to`, or `detach`), the process writes its result to
`N.last`, frees the port and exits.

## Commands and JSON

### `qnx-mac vm serial replay <file> [--port N | --map I=N ...] [--interface I] [--speed X | --max | --step] [--from S] [--to S] [--loop] [--capture FILE] [--json]`

Starts the replay in the background and prints:

```json
{"ok": true, "ports": [{"port": 3, "guest_device": "/dev/ser3", "interface": 0,
  "device": "/dev/cu.usbserial-0001", "label": "A0", "packets": 9120, "bytes": 551040}],
 "mode": "speed", "speed": 1.0, "duration_seconds": 61.2, "pid": 41290, "capture": null}
```

`--interface` takes an index or an `if_name`/label; with one interface in the file it isn't needed.

### `qnx-mac vm serial step <port> [--packets N | --seconds S] [--json]`

```json
{"ok": true, "port": 3, "sent_packets": 1, "sent_bytes": 64, "position_seconds": 0.051,
 "remaining_packets": 9119, "done": false}
```

### `qnx-mac vm serial list`

A port in replay shows `"mode": "replay"`, `"file"`, `"position_seconds"`, `"remaining_packets"`,
`"state": "playing" | "waiting_for_step" | "stalled"`, `late_ms_max`.

### `qnx-mac vm serial detach <port>`

Stops a replay as it stops a bridge; its JSON gives the replay's result (`sent_packets`,
`late_ms_max`, `stalled_seconds`).

### `qnx-mac serial info <file> [--json]`

What a recording holds, without the VM: interfaces (device, label, baud), packets and bytes each way,
start time, span, events. Useful to pick `--interface` and `--from`.

## MCP tools

| Tool | Calls | Input | readOnly / destructive / idempotent |
| --- | --- | --- | --- |
| `qnx_serial_record` | `serial record --json --duration` as a [job](../mcp.md#jobs-waiting-within-45-seconds) | `devices` (1 to 8, `/dev/cu.*`), `output` (a path in a root), `baud?`, `duration_seconds` (1 to 3,600), `labels?`, `wait_seconds` | false / false / false |
| `qnx_serial_info` | `serial info --json` | `file` (a path in a root) | true / false / true |
| `qnx_serial_replay` | `vm serial replay --json` | `file`, `port?` or `map?`, `interface?`, `speed?` (0.01 to 1000) or `max?` or `step?`, `from_seconds?`, `to_seconds?`, `loop?`, `capture_path?` | false / false / false |
| `qnx_serial_step` | `vm serial step --json` | `port`, `packets?` (1 to 100,000) or `seconds?` | false / false / false |

Recording during a bridge is `qnx_serial_attach`'s `record_path`. Stopping a replay is
`qnx_serial_detach`. A typical agent loop for a test: `qnx_serial_replay` with `step`, then
`qnx_run` a program in the background, then `qnx_serial_step` and read the program's output after
each step.

## Where recordings live

- Recordings are the user's data. qnx-mac writes them only where the user says (`--record`,
  `--output`); the default when only a name is given is `$QNX_MAC_HOME/recordings/` (mode 700),
  outside any repository.
- Nothing in qnx-mac's repository is a real recording: the tests generate synthetic ones at run time
  in their scratch directory, and `.gitignore` gets `*.pcapng` so that one isn't committed by
  accident.
- The MCP tools take recording paths only inside the server's roots, like every other path
  ([mcp.md, Paths](../mcp.md#paths)).

## Tests

In `tests/serial-host.sh`, with the fake device and the echo guest or a Perl socket listener of
[serial-bridge.md](serial-bridge.md#tests):

- a recording's packets, directions, interface metadata and events read back; tcpdump reads it, when
  installed (it is on macOS);
- a recording cut mid-block reads up to the cut;
- `--speed 1` keeps the span within 50 ms over 5 s (a bound loose enough for a loaded CI machine);
  `--speed 4` is a quarter of it; `--max` waits for nothing;
- `--step` sends nothing until a step, then exactly the packets asked for;
- `--map` plays two interfaces into two ports with their relative timing;
- the guest not reading: replay stalls and reports it, drops nothing;
- merging: a burst of one-byte writes towards the device becomes one packet; `--merge-us 0` keeps them
  apart; reads from the device are never merged;
- `serial info` on a file from another tool (a pcapng with an unknown block) skips what it doesn't
  know.

On real QNX (`tests/vm-tests.sh`): a recording replayed into `/dev/ser3` is read by a program, byte
for byte, and `--capture` holds what the program wrote back.

## Size

**Medium.** The pcapng writer and reader (small), recording in the helper and `serial record`
(small), the replay process with its schedule, step control and `--map` (medium), `serial info`
(small), tests (medium), MCP tools (small).

## Open questions

1. Merging only towards the device, within 1 ms (above), or no merging at all?
2. Replay into a live bridge's port (mixing a recording with a live device) is not supported. Is it
   needed?
3. `serial record --reset`, to capture a board's start-up from the beginning, with the same reset
   sequence as `attach --reset` (opening alone doesn't reset the board **[board]**)?

## Spikes

- **Recording**: the prototype bridge of [serial-bridge.md](serial-bridge.md#spikes-and-how-to-repeat-them)
  wrote 375 packets (40 inbound, 332 outbound, 3 events) over 4.47 s. After the two fixes above,
  `tcpdump -r t.pcapng -nn -tttt -X` printed the packets with their times and bytes.
- **Replay**: a Perl player read the recording and wrote its inbound packets into the echo guest's
  socket, waiting for each echo.

  | Mode | Time for the recorded 3.707 s | Lateness, median / worst | Echo through QEMU, median |
  | --- | --- | --- | --- |
  | `--speed 1`, sleep only | 3.711 s | 3.86 ms / 8.64 ms | 0.24 ms |
  | `--speed 1`, sleep then wait actively | 3.708 to 3.710 s | 1.59 to 1.85 ms / 3.45 to 8.04 ms | 0.24 ms |
  | `--speed 4`, sleep then wait actively | 0.927 s | 0.44 ms / 0.88 ms | 0.31 ms |
  | `--max` | 0.009 s | n/a | 0.23 ms |
  | `--step`, 40 steps | n/a | n/a | 0.23 ms |
- **Into QNX, from the real board** **[VM]**. The bridge recorded A2 while it booted and answered a
  500 × 200 burst that a QNX program asked for through `/dev/vcon3` (see
  [serial-bridge.md](serial-bridge.md#spikes-and-how-to-repeat-them)). The recording: 3,133 packets,
  111,958 bytes from the board and 80 bytes (four commands) to it, the same as the bridge's own
  counters; the burst in 1,692 packets of exactly 64 bytes, the 115200-baud boot text in packets of
  1 or 2 bytes; 253 KB on disk for 112 KB of data; read by tcpdump. A player then wrote the first 6 s
  of packets from the board (3,125 packets, 111,863 bytes) into `/dev/vcon3` while the QNX program
  read frames:

  | Speed | Played in | Player lateness, median / 99th percentile / worst | QNX read | The 500 replies spanned |
  | --- | --- | --- | --- | --- |
  | live | | | 515 frames | 2.338 s from the command |
  | 1× | 5.466 s for 5.466 s recorded | 0.00 / 4.34 / 15.98 ms | 515 frames | 2.314 s |
  | 4× | 1.367 s | 0.00 / 0.07 / 8.02 ms | 515 frames | 0.574 s |
  | as fast as the guest takes it | 0.002 s (into the socket) | | 515 frames | 0.212 s |

  The same 515 frames (14 start-up, 1 acknowledgement, 500 replies) every time, in order, with the
  replies' timing scaled by the speed. The stepped mode was tested only into the echo guest.
