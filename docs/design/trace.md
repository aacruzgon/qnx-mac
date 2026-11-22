# `qnx-mac trace`: kernel event traces viewable on a Mac

Status: **implemented** (`qnx-mac trace`, `libexec/qnx-mac/trace-json.pl`, the MCP tools `qnx_trace`
and `qnx_trace_query`), as this design describes, with the changes listed in [What the
implementation settled](#what-the-implementation-settled). The rest of the document is the design as
it was written before, with its spike. Size: **medium**.

`qnx-mac trace` runs a program in the persistent VM while QNX's `tracelogger` records kernel events,
copies the `.kev` file back to the Mac, decodes it with the SDP's own `traceprinter` in the
container, and converts what `traceprinter` prints into the Chrome Trace Event Format (JSON), which
[ui.perfetto.dev](https://ui.perfetto.dev) and `chrome://tracing` open. With `--json` it also
prints a summary that a coding agent can read without a viewer: time per thread state, priorities
seen, messages, pulses and user events.

## Contents

- [Sources and labels](#sources-and-labels)
- [What QNX provides](#what-qnx-provides)
- [The pipeline](#the-pipeline)
- [The spike](#the-spike)
- [What QEMU's timing means for a trace](#what-qemus-timing-means-for-a-trace)
- [Command line](#command-line)
- [JSON output](#json-output)
- [MCP tools](#mcp-tools)
- [Implementation](#implementation)
- [Tests](#tests)
- [Risks and limits](#risks-and-limits)
- [Decisions for the owner](#decisions-for-the-owner)
- [What the implementation settled](#what-the-implementation-settled)
- [Not verified](#not-verified)

## Sources and labels

Every claim is labelled:

- **[tested]**: run on 2026-11-12 on this Mac (macOS 27.2.1, QEMU 11.1.3, Homebrew LLVM 23.1.5), in a
  persistent VM booted from SDP 8.0.0 (`uname`: `QNX qnx-mac 8.0.0 2026/06/05-16:21:14EDT QEMU_virt
  aarch64le`), with qnx-mac at `78e899d`. The command is given.
- **[docs]**: QNX's documentation as the SDP installs it, in
  `$QNX_TARGET/usr/help/eclipse/plugins` (bundles `com.qnx.doc.sat`, `com.qnx.doc.neutrino.utilities`
  and `com.qnx.doc.neutrino.lib_ref`, all `Bundle-Version: 8.0.0.20241204`). The same pages are at
  qnx.com/developers/docs/8.0. Page names are given, for example *SAT: Timestamps* or *Utilities:
  tracelogger*. `use tracelogger` on the VM prints the binary's own usage, which is newer than the
  pages in two places, noted below.
- **[untested]**: designed but not run.

The spike's files are in [spikes/](spikes/): [tracedemo.c](spikes/tracedemo.c), the traced program,
and [kev2json.pl](spikes/kev2json.pl), the converter.

## What QNX provides

**Recording** (*Utilities: tracelogger*, *SAT: Capturing Trace Data*) [docs]:

- The kernel (`procnto-smp-instr`, the only kind QNX ships) logs events into per-CPU ring buffers of
  16 KB (1024 slots of 16 bytes; `-k`, default 8 per CPU). `tracelogger` empties them into a file.
  Only one process can be the trace logger at a time, and it must be root (`PROCMGR_AID_TRACE`).
- Modes: iterations (default, `-n 32` buffers then exit), continuous (`-c`, until a signal),
  time-based (`-s <seconds>`, fractions allowed per `use tracelogger`), ring (`-r`: keeps the newest
  buffers in memory and writes them only on `SIGINT` or `TraceEvent(_NTO_TRACE_STOP)`, a flight
  recorder), and daemon (`-d1`: the program itself configures and starts tracing with
  `TraceEvent()`; `-E` enables every event anyway).
- `-w` logs **wide** events: thread state events then carry the thread's priority and policy, and
  kernel calls carry all their arguments; the default **fast** mode logs one slot per event, with
  pid and tid only (*SAT: Current Trace Events and Data*). `-F <n>` turns a class off: 1 kernel calls,
  2 interrupts, 3 process, 4 thread, 6 communication, 7 system (8 hypervisor, per `use tracelogger`).
- `-f <file>` names the output; `-f -` streams it to standard output. `-A name=value` adds an
  attribute to the header. `-D <seconds>` flushes the kernel's buffers periodically.
- Run only one `tracelogger` at a time. [tested: a second one exits 255 with `tracelogger:
  tracelog_acquire: Resource busy`.]

**User events** (*SAT: Inserting trace events*, *Library: trace_logf*) [docs]: a program inserts
its own events with `trace_logf(code, fmt, ...)` (a string), `trace_logi(code, a, b)` (two
integers) and `trace_logb()` (a buffer), codes 0 to 1023. They need no special right, and are
dropped when nobody is tracing. `traceprinter` labels them `USREVENT` and the IDE "User Event".

**Decoding** (*Utilities: traceprinter*, *SAT: Interpreting Trace Data*) [docs]:

- `traceprinter` "runs on QNX OS, Linux, Microsoft Windows": the SDP has it at
  `$QNX_HOST/usr/bin/traceprinter` (x86-64 Linux, so it runs in qnx-mac's container) and in
  `$QNX_TARGET/aarch64le/usr/bin`. [tested: both exist; the image doesn't include the target one.]
- It prints a header (`TRACE_CYCLES_PER_SEC`, `TRACE_CPU_NUM`, `TRACE_SYS_RELEASE`, ...), then one
  event per line: time, CPU, class, event, parameters. `-p fmt` chooses the leading fields (`%c`
  the 64-bit cycle count, `%C` the CPU, `%Z` the class, `%z` the event, `%t` microseconds), and `-n`
  keeps a multi-line event on one line.
- The `traceparser` library (`traceparser_init()`, `traceparser_cs()`, ...) parses `.kev` files with
  callbacks. The SDP has it only for QNX targets (`aarch64le`, `x86_64` under `$QNX_TARGET`), not for
  Linux. [tested: `find` in the container.] A decoder built on it would run on QNX, in the VM,
  under emulation. Not needed: `traceprinter`'s output carries everything the viewer shows.
- The IDE's System Profiler (Momentics, which qnx-mac doesn't install) opens `.kev` files directly.

qnx-mac reads only `traceprinter`'s documented output. It never parses the `.kev` file itself.

## The pipeline

```text
Mac                                     QNX (persistent VM)
qnx-mac trace app args
  deploy app (as run does) ─── ssh ──▶  tracelogger -w -c -f /dev/shmem/qnx-mac-<id>.kev &
                                        wait for its header (file size > 0), then run the program
                                        program exits → kill -INT tracelogger, wait for it
  ◀── ssh cat ────────────────────────  /dev/shmem/qnx-mac-<id>.kev, then rm
docker: traceprinter -n -p 'E %c %C %Z|%z|' -f <id>.kev
perl libexec/qnx-mac/trace-json.pl  →  <out>.json  (+ the summary for --json)
```

- **Where the trace is written**: `/dev/shmem`, which is RAM. Streaming over SSH (`-f -`) also works
  [tested], but the trace then records the stream itself: `sshd-session`, `pipe` and `io-sock` were
  8%, 7% and 8% of the RUNNING events in a streamed trace of the spike program, against 0.4%, 1.9%
  and 6.0% when `tracelogger` wrote to a file on QNX (the spike used `/tmp`, on the VM's disk)
  [tested]. Copying afterwards keeps the program's trace about the program. `/dev/shmem` rather than
  `/tmp` keeps disk writes out of it as well [untested].
- **Readiness**: `tracelogger` writes the file's header within 100 ms (250 bytes in the spike), and
  `-v` prints `Enabling events` [tested]. The remote script waits for a non-empty file, up to
  5 seconds, before it starts the program, so the program's first events are in the trace.
- **Stopping**: `SIGINT` after the program ends; `tracelogger` flushes and exits 0, printing `logged
  <n> bytes` with `-v` [tested]. A trace is also stopped by the run's timeout and by Ctrl-C, as
  `run` stops its program, and the file in `/dev/shmem` is removed in every case (it is RAM).
- **Decoding**: in the container. [tested: 0.55 s for a 520 KB trace, 13,481 events.]
- **Converting**: Perl on the Mac, like the other helpers. [tested: 0.3 s for those 13,481 events,
  1.7 MB of JSON.]

### Why the Chrome Trace Event Format

Perfetto's UI and `chrome://tracing` both open it, it is a documented JSON format (Google's "Trace
Event Format" document), and it maps QNX's concepts without loss: a process per QNX process, a track
per thread named with `pthread_setname_np()`'s name, slices for thread states (with QNX's own state
names: `RUNNING`, `READY`, `MUTEX`, `REPLY`, `RECEIVE`, `SEND`, ...), flow arrows for messages, and
instants for pulses and user events.

Two alternatives were set aside. Perfetto's own protobuf format would show a native CPU scheduling
view, but needs a protobuf encoder and Perfetto's schema. The Linux ftrace text format, which Perfetto
also imports, would give that view for free, but squeezes QNX's twenty-odd thread states into
Linux's few (`R`, `S`, `D`), losing exactly what a QNX trace is for: whether a thread is blocked on a
mutex, a reply or a receive. The JSON gets a CPU view of its own: a "CPUs" process with one track per
CPU showing which thread ran.

### What the converter writes

[tested, with [kev2json.pl](spikes/kev2json.pl) on the spike's trace]:

| QNX event (`traceprinter` label) | In the JSON | Count in the spike |
| --- | --- | --- |
| `THREAD` state changes (`THRUNNING`, `THREADY`, `THMUTEX`, `THREPLY`, ...) | `X` slices on the thread's track, named `<STATE> <priority>`, with `cpu` and `priority` arguments | 5,688 |
| `THRUNNING`, per CPU | `X` slices on the CPU's track, named `process/thread` | 2,198 |
| `PROCCREATE_NAME`, `PROCTHREAD_NAME` | `process_name`, `thread_name` metadata | 114 |
| `COMM` `SND_MESSAGE` → `REC_MESSAGE` → `REPLY_MESSAGE` | flow arrows sender → receiver and back, matched by the receiving process and `rcvid` (an rcvid is unique only within its server) and by the replied-to thread; a send whose receive the trace doesn't hold gets no arrow | 736 flows |
| other `COMM` (`SND_PULSE*`, `REC_PULSE`, `SIGNAL`, `MSG_ERROR`) | instants on the running thread | 1,437 instants |
| `USREVENT` | instants named `user <code>: <string>` | 17 |
| `INTERRUPT` `INT_DELIVER` | instants on the CPU's track | 168 |
| `KER_CALL` | instants named after the call, with its arguments (`--no-kernel-calls` drops them) | 2,362 |

An event that has no pid and tid (a kernel call, a pulse sent) belongs to the thread that last
started `RUNNING` on its CPU, as the SAT guide says to infer it (*SAT: Using traceprinter*).

## The spike

[tested] [tracedemo.c](spikes/tracedemo.c): `main` at FIFO priority 40; `low` (10) takes a mutex
with priority inheritance and computes for 200 ms; `high` (30) wants it 50 ms later; `medium` (20)
computes for 100 ms meanwhile; `server` (25) receives messages and 10 ms timer pulses on a channel;
`client` (15) sends it ten messages. Every phase is marked with `trace_logf()`.

```sh
eval "$(bin/qnx-mac env)"                  # with a scratch QNX_MAC_HOME, as tests/vm-tests.sh uses
qnx-clang -g -O1 docs/design/spikes/tracedemo.c -o tracedemo
qnx-mac vm start
qnx-mac vm shell -- /bin/sh -c 'mkdir -p /tmp/spike && cat > /tmp/spike/tracedemo && chmod 755 /tmp/spike/tracedemo' < tracedemo
qnx-mac vm shell -- /bin/sh -c 'cd /tmp/spike; tracelogger -w -c -f /tmp/spike/t.kev & tl=$!; sleep 1; ./tracedemo; sleep 0.2; kill -INT $tl; wait $tl'
qnx-mac vm shell -- /bin/sh -c 'cat /tmp/spike/t.kev' > t.kev          # 520,820 bytes for 1.8 s
qnx-mac container traceprinter -n -p 'E %c %C %Z|%z|' -f t.kev -o t.txt
perl docs/design/spikes/kev2json.pl < t.txt > t.json
```

What shows up:

- **Thread states and priorities, including inheritance.** `high` (tid 4) is `MUTEX 30` for 126.7 ms.
  Meanwhile `low` (tid 3) runs as `RUNNING 30`, not 10: it inherited `high`'s priority while it held
  the mutex, and returns to 10 the moment it releases it (`user 2: low: releasing the mutex`, then
  `RUNNING 10`, `MUON_MUTEX 10`). `medium` (20) ran on the other CPU throughout.
- **Message passing.** `client` goes `SEND 15` → `REPLY 15` → `READY 15` for each `MsgSend()`. The
  `server` thread, created at 25, runs at 15 while it handles the client's message, at 10 after
  receiving `main`'s, and at 40 briefly: QNX's message-driven priority inheritance, visible thread by
  thread. `SND_MESSAGE`, `REC_MESSAGE` and `REPLY_MESSAGE` pair up into flows.
- **Pulses and timers.** `SND_PULSE_EXE` (the timer's `SIGEV_PULSE`) and `REC_PULSE`, and the
  `SYSTEM` `TIMER` events. The trace also found a real scheduling effect: the longest gap between two
  received timer pulses was **110 ms** for a 10 ms timer, because the server sat `READY 10` for
  100.6 ms while `low` (boosted to 30) and `medium` (20) held both CPUs. The pulse was created with
  `SIGEV_PULSE_PRIO_INHERIT`, which runs the receiver "at the initial priority of the process"
  (*Library: sigevent*) [docs], here 10, the SSH shell's. On real hardware with two CPUs the ordering
  would be the same. This is why the timer template in [new.md](new.md) gives its pulse an explicit
  priority.
- **User events**, with their strings: all seven `trace_logf()` markers and the ten `trace_logi()`
  values. `traceprinter` prints the string as `STR:"..."` except when its length is a multiple of 4
  (no room for the terminating zero in its last word): then it shows only the words `d0`, `d1`, ...,
  which hold the string little-endian; the converter rebuilds it from them [tested: `tracedemo:
  start`, 16 characters, and `low: releasing the mutex`, 24].
- **Interrupts**: `INT_DELIVER` for vector 27 (the timer) on each CPU, and `SYSTEM` `IPI_64` /
  `SEND_IPI_64` between CPUs. The traceprinter page also describes `INT_ENTR`/`INT_EXIT` and handler
  events; this kernel logged only `INT_DELIVER` for the interrupt class in the spike.
- **Processes and thread names**: every process at the start (the kernel's own state dump), and
  `PROCTHREAD_NAME` with `pthread_setname_np()`'s names (`low-10`, `server-25`, ...).

By class, the 13,481 events were: thread 43%, kernel call entry 18% and exit 17%, communication 11%,
system 8%, interrupt, process and control 1% each [tested]. `-F1` (no kernel calls) would remove a
third of the trace.

**Size**: 520 KB for 1.8 s of a mostly idle VM running this program. A shell loop that starts a
process every 100 ms produced 5 MB per second (315 buffers in 1 s) [tested]. A trace needs a limit.

**Viewing**: the JSON was checked for structure (it parses; every flow has a start and an end; every
slice has a duration) [tested]. Opening it in ui.perfetto.dev was **not** tested: the only browser
available to this worker was a headless one without `DataTransfer`, which couldn't hand the file to
Perfetto's file input, and Perfetto ignored a `postMessage` from the same page. The owner should drag
`t.json` into ui.perfetto.dev once before this is built (a minute), and look for the six named
threads, the `MUTEX 30` slice, the `RUNNING 30` slices in `low-10`, and the message flows.

## What QEMU's timing means for a trace

QEMU emulates the CPU (TCG; QNX 8.0 doesn't boot under Apple's HVF yet, per the README). The trace's
clock is the emulated generic timer: `TRACE_CYCLES_PER_SEC:: 62500000` [tested]. Emulated
instructions run at an uneven fraction of real speed, and the two virtual CPUs are host threads that
macOS schedules as it likes.

A trace in the VM **can** show:

- the order of events and what caused what: which thread ran, blocked, woke, on which CPU;
- the states a thread went through, and why it was blocked (a mutex, a reply, a receive);
- priorities and their changes: inheritance through mutexes and messages, and priority inversion;
- which messages and pulses went where, and how many;
- scheduling decisions such as the 110 ms pulse gap above: who held the CPUs while a thread waited.

It **cannot** show:

- real durations, latencies or deadlines: a 10 ms computation in QEMU says nothing about the same
  loop on the target board, and the ratio between two pieces of code is not preserved either (an
  instruction's cost in TCG doesn't follow its cost in silicon);
- interrupt latency, jitter or worst-case execution time;
- anything about real devices: the VM's interrupts are QEMU's virtual timer, network and disk.

The command says so once in its output (`qnx-mac: QEMU emulates the CPU: the trace shows order and
priorities, not real-time durations`), and the summary carries `"timing": "emulated"`.

## Command line

```text
qnx-mac trace [options] <program> [args...]
                                 Run the program in the persistent VM while QNX's tracelogger
                                 records kernel events, and write a trace that ui.perfetto.dev and
                                 chrome://tracing open. Exits with the program's status, or as
                                 qnx-mac run does (124, 125, 126, 129, 130, 141, 143)
qnx-mac trace [options] --seconds <s>
                                 Record the whole system for that long, with no program of its own
    -o, --output <file>          The trace to write (default: <program>-trace.json, or
                                 qnx-trace.json, in the current directory)
    --kev <file>                 Also keep the raw .kev file, for the Momentics System Profiler
    --seconds <s>                Stop recording after this long even if the program still runs
                                 (default: until it exits)
    --max-mb <n>                 Stop recording after about this many MB (default 64)
    --ring                       Keep only the last --max-mb, written when the program ends: a
                                 flight recorder for long runs (tracelogger -r)
    --fast                       Fast events: smaller, but no priorities (tracelogger default mode)
    --no-kernel-calls            Leave out kernel calls (-F1): about a third smaller
    --no-interrupts              Leave out interrupts (-F2)
    --file <file>, --timeout <s>, --json, --max-output <bytes>
                                 As for qnx-mac run
```

- Needs a running persistent VM, as `qnx-mac debug` does; without one it exits 126 saying `start the
  persistent VM first: qnx-mac vm start`. (One-shot runs could carry a trace back over the console
  as [core.md](core.md#one-shot-runs) does for cores, at about 190 KB/s; left for later.)
- `--max-mb` becomes `tracelogger -n <buffers>`; `--seconds` becomes `-s`. Defaults: wide events,
  every class on, continuous.
- The program's output is shown as `run` shows it. The last lines are qnx-mac's:

  ```text
  qnx-mac: exit status 0 after 1.4s
  qnx-mac: trace of 13481 events (1.8s, 2 CPUs) in tracedemo-trace.json: open it in https://ui.perfetto.dev
  qnx-mac: QEMU emulates the CPU: the trace shows order and priorities, not real-time durations
  ```

- Exit status: the program's, with `run`'s meanings for 124 to 143. A run whose trace couldn't be
  made (tracelogger busy, the container not running) exits 126 before the program starts, so a
  trace is never silently missing. If the program ran but decoding failed, the `.kev` file is kept
  next to the output and the status is 126 with a message naming it.
- Only one trace at a time on the VM (QNX allows one `tracelogger`): a second `qnx-mac trace`, or a
  `tracelogger` someone started in `vm shell`, gives 126 with `tracelogger is already running in the
  VM (only one trace can be recorded at a time)`. qnx-mac takes a lock file in `$QNX_MAC_HOME/vm`
  first, so two of its own traces don't race to start `tracelogger`; it reads `Resource busy` for the
  rest.

## JSON output

`run --json`'s fields, unchanged, plus a `trace` object:

```json
{"ok": true, "exit_code": 0, "signal": null, "vm": "persistent", "run_seconds": 1.4,
 "output": "...", "stdout": "...", "stderr": "",
 "trace": {
   "path": "/Users/you/project/tracedemo-trace.json",
   "kev_path": null,
   "events": 13481, "seconds": 1.8, "cpus": 2, "cycles_per_second": 62500000,
   "bytes_kev": 520820, "truncated": false, "mode": "wide", "timing": "emulated",
   "process": {"pid": 958485, "name": "./tracedemo",
     "threads": [
       {"tid": 3, "name": "low-10", "priorities": [10, 30, 40],
        "seconds": {"RUNNING": 0.1988, "READY": 0.0016, "REPLY": 0.0003},
        "longest_blocked": {"state": "READY", "seconds": 0.0003}},
       {"tid": 4, "name": "high-30", "priorities": [30, 40],
        "seconds": {"RUNNING": 0.0004, "READY": 0.0089, "MUTEX": 0.1267, "NANOSLEEP": 0.0513},
        "longest_blocked": {"state": "MUTEX", "seconds": 0.1267}},
       {"tid": 6, "name": "client-15", "priorities": [15, 40],
        "seconds": {"RUNNING": 0.0010, "READY": 0.0905, "SEND": 0.0001, "NANOSLEEP": 0.2195},
        "longest_blocked": {"state": "READY", "seconds": 0.0900}}],
     "messages_sent": 10, "pulses_received": 33},
   "user_events": [{"seconds": 0.0001, "tid": 1, "code": 0, "text": "tracedemo: start"}],
   "user_events_omitted": 0,
   "error": null}}
```

- `seconds` per state is wall time in the emulated clock; `longest_blocked` is the longest single
  slice in a state other than `RUNNING` and `READY`, or `READY` when that is longer (a thread that
  could run and didn't). The figures above are the spike's trace, summed from its JSON [tested];
  the field names are the design's. `client-15` waited `READY` for 90 ms: it could run, but both
  CPUs were taken by higher priorities, which is the kind of finding the summary is for.
- `user_events` keeps the first 200; `truncated` says `--max-mb` or `--seconds` cut the recording.
- `trace` is `null` with `"error"` at the top level when no trace could be made (status 126), and
  `trace.error` names the problem when the program ran but the trace failed.
- Without a program (`--seconds`), `process` is `null` and a `processes` array lists the ten busiest
  processes by `RUNNING` time with the same per-thread fields.

## MCP tools

Following [docs/mcp.md](../mcp.md#tool-conventions):

- **`qnx_trace`** (job, like `qnx_run`): runs `qnx-mac trace --json -o <path> ...`. Input: `program`,
  `args`, `files`, `timeout_seconds`, `max_output_bytes`, `wait_seconds` as for `qnx_run`; `output`
  (a path inside the roots; default `<program>-trace.json` next to the program); `seconds` (0.1 to
  600), `max_mb` (1 to 512, default 64), `fast`, `kernel_calls` (default true), `interrupts`
  (default true). Output: the job reply, with `result` the JSON above. The description says the
  summary is what the model reads; the JSON file is for the user, who opens it in ui.perfetto.dev,
  and that durations in the VM are emulated. Refusal: no VM running ("start it with
  qnx_vm_start"), output outside the roots. Annotations: not read-only, not destructive, not
  idempotent.
- **`qnx_trace_query`** (read-only, idempotent): reads a trace JSON written by `qnx_trace` (inside the
  roots) and returns slices for one thread or a time window, at most 500, so a model can look closer
  at what the summary points to: input `trace` (path), `pid?`, `tid?`, `from_seconds?`,
  `to_seconds?`, `kinds?` (`state`, `ipc`, `user`, `interrupt`, `kernel`); output `{slices: [{tid,
  name, start_seconds, seconds, args}], omitted}`. Done in the server in Rust, with no qnx-mac call.

`qnx_trace` with no `program` and a `seconds` is the system-wide trace.

## Implementation

| Change | Where |
| --- | --- |
| `cmd_trace`: options, the lock, deploy as `run` does, the remote script, copy back, decode, convert, print | `bin/qnx-mac` |
| The remote script: start `tracelogger -w -c -n <buffers> -f /dev/shmem/qnx-mac-<id>.kev`, wait for the header, run the program as `vm-run.pl` runs it, `kill -INT`, `wait`; the `.kev` is removed by the run's cleanup, also after a timeout or an interrupt | `libexec/qnx-mac/vm-run.pl` (a `trace` mode beside `run`) |
| The converter and the summary, from the spike's `kev2json.pl`, reading `traceprinter -n -p 'E %c %C %Z\|%z\|'` | `libexec/qnx-mac/trace-json.pl` |
| `qnx_trace`, `qnx_trace_query` | `mcp/src/tools/trace.rs`, `docs/mcp.md` |
| Usage, the commands table, a "Tracing" section | `bin/qnx-mac`, `README.md`, `skills/qnx-mac/SKILL.md` |

The run's existing guarantees carry over: exit statuses, one JSON result, signals stop the program
and now `tracelogger` too, nothing left in the VM.

The converter's parser keys on `traceprinter`'s documented layout: the `-p` prefix qnx-mac chooses,
then `name:value` pairs. A line it doesn't understand is counted in `trace.unparsed_lines` rather than
failing the run, so a newer `traceprinter` degrades instead of breaking.

## Tests

- `tests/trace-json.sh` (no QNX): feeds `trace-json.pl` saved `traceprinter` output. The fixture is
  qnx-mac's own text, written by hand in `traceprinter`'s format (not a copy of SDP output): two
  CPUs, a mutex hand-off, a message with reply, a pulse, user events with both string forms, an
  unparsed line. It checks the JSON parses, the slices and flows, and the summary. Each case is
  checked to fail with the matching line of the converter removed.
- `tests/run-host.sh` with the fakes: option handling, `trace` without a VM gives 126, the lock, a
  busy `tracelogger`, the `.kev` removed after a timeout and after SIGINT.
- `tests/trace-tests.sh` (real QNX, its own scratch VM, like `tests/vm-tests.sh`): traces
  `tests/trace-probe.c` (the spike's program, in the tests directory) and checks the named threads,
  a `MUTEX` slice in the high thread, a `RUNNING` slice at the inherited priority in the low one,
  message flows, user events, the exit status, `--max-mb`, `--ring`, `--seconds` without a program,
  and that nothing is left in `/dev/shmem`.
- The MCP server: `qnx_trace` against the fake `qnx-mac` (a golden `trace --json` in
  `mcp/tests/golden/`), and `qnx_trace_query` on a fixture.

## Risks and limits

- **Size and memory**: wide traces of a busy system grow by megabytes a second, in RAM (`/dev/shmem`)
  on a VM with 1 GB. `--max-mb` (default 64) bounds it; `--ring` bounds a long run.
- **Overhead**: tracing slows the system, in QEMU more so; ordering can change slightly when
  tracing. Not measured.
- **One tracer**: a `qnx-mac debug` session is unaffected, but anyone else using `tracelogger` or the
  IDE's `qconn` tracing (qconn runs in the image) makes `trace` fail with a clear message.
- **`traceprinter`'s output format** is documented by example, not as a grammar. The parser is
  tolerant and counts what it skips.
- **Licensing**: `traceprinter` runs in the container from the user's SDP, as `qcc` does; no QNX file
  enters the repository or the trace beyond the user's own events.

## Decisions for the owner

1. **Persistent VM only** for the first version (recommended), or also one-shot runs, carrying the
   trace over the console as cores do?
2. **Default limit**: 64 MB of `.kev` per trace, about 13 seconds of a busy VM, or larger?
3. **Kernel calls on by default** (recommended: they say what each thread asked the kernel for), or
   off to halve the file?
4. **Where the trace goes by default**: the current directory (recommended, like `-o` of a compiler),
   or `$QNX_MAC_HOME/traces` with a list command like cores?

## What the implementation settled

The owner chose the recommended option for all four decisions: the persistent VM only, a 64 MB limit,
kernel calls included, and the trace in the current directory (no store, no list command). Tried on
2026-11-13 in a persistent VM of QNX 8.0.0 under QEMU 11.1.3, as in [Sources and labels](#sources-and-labels):

- **`--max-mb` is `tracelogger -S <n>M`, not `-n`.** `use tracelogger` lists `-S`, the output file's
  largest size, which `-c` honours: `-S 300k` stopped at 297,631 bytes and exited 0 [tested]. `-n`
  counts tracelogger's own buffers, which aren't of a fixed size: `-n 10` logged 12 buffers, 171,914
  bytes [tested]. So the limit is a file size, as the option says. `tests/trace-tests.sh` checks
  `--max-mb 1` stops between 900,000 and 1,048,576 bytes with the program's start in the trace.
- **`--ring` is `tracelogger -r -k <buffers per CPU>`.** In ring mode the ring is the kernel's
  buffers, `-k` per CPU of about 16 KB each ("Seeking 4096 buffers" for `-k 2048` on two CPUs), so
  `--max-mb` is divided by the CPUs that `getconf _SC_NPROCESSORS_ONLN` counts on QNX. `-r -k 2048`
  (64 MB) started and wrote its ring at `SIGINT` [tested]. `-r` writes the file's header at once,
  like `-c`, so the same readiness check works. A ring trace is `truncated` when the program's
  `PROCCREATE` event isn't in it (its start was overwritten): `--ring --max-mb 1` of a program making
  kernel calls for 3 seconds kept its end and not its start [tested].
- **Why a trace was cut.** `tracelogger` exits 0 with nothing on its output both when `-S` is
  reached and when `/dev/shmem` fills up first [tested: with 760 MB of the VM's 1 GB taken, a busy
  program with `--max-mb 200` stopped at 82 MB, 14.5 s into a 25 s run]. So its status can't tell
  them apart, and qnx-mac uses the file's size: at 90% of `--max-mb` or more, `max_mb`; less, with
  `--seconds`, `seconds`; else `memory`. In a ring an early stop is `--seconds`, and the trace has the
  program's start and lacks its end, not the reverse as the text output said before. The summary's
  `truncated_by` gives the reason, with `tracelogger_error` when tracelogger failed.
- **Whether a trace was cut** is the trace's to say: the program's `PROCDESTROY` isn't in it
  (`trace-json.pl --cut-if-unended`), since qnx-mac stops tracelogger only after the program has
  ended. Asking QNX whether tracelogger still ran at the program's end gave wrong answers under load
  [tested: with 11 busy CPUs on the Mac, `--ring --seconds 1` of a 3-second program said not cut in 2
  of 15 runs]: a tracelogger that has stopped recording can stay a process without threads that
  `kill -0` finds, or keep threads that `pidin` lists, in states such as `MUTEX?` and `REPLY`, for
  seconds. With the trace deciding, 0 of 32 such runs failed, and 32 of 32 traces of a program that
  ended first (wide and `--fast`) had its `PROCDESTROY` and weren't called cut [tested]. Not after a
  timeout, which tells tracelogger to stop before it kills the program, so that the end is never
  there. Then a file of at least 90% of `--max-mb` is `max_mb`, and with `--seconds` a trace that
  lasted at least `--seconds` less half a second and less than the time the program had (the timeout
  less the deploy) less a second is `seconds` (`trace-json.pl --seconds-span`); anything else makes no
  claim. A hang traced to the timeout lasted 0.03 to 0.13 s longer than the timeout less the deploy,
  idle (6 s: 5.72 to 5.86 s of trace), and 0.11 to 0.31 s longer with 11 busy CPUs on the Mac;
  `--seconds 2` gave 2.005 s of trace, and 2.002 s without kernel calls or interrupts [tested]. The
  second's margin is more than three times the largest difference seen.
- **traceprinter's container** is named `<run token>-traceprinter`: killing docker's client (at an
  interrupt, or a timeout while it decodes) leaves the container running, so qnx-mac `docker kill`s
  it by name [tested: before, it ran 8 to 10 seconds after the run had exited 130].
- **Names in Perfetto.** Perfetto shows a process's id after its name and a track's id after a
  thread's, so the names carry no ids of their own. Perfetto also gives every process a main thread
  whose id is the process's (in its JSON importer, creating a process creates that thread), which
  showed as an extra thread with no name; thread 1's track id is therefore the process id, and its
  name says `(tid 1)`, as does a reused thread's.
- **Strings and names as traceprinter prints them** [tested, `trace-probe strings`]: a user
  event's words come last on its line, zero-padded to an even count; `STR:"..."` comes before them,
  only for some strings (not for UTF-8, a tab or a newline), with quotes unescaped; a thread's name
  runs to the end of the line, whatever it holds. So the converter reads the words from the end and
  rebuilds the text from them as UTF-8, up to the first zero byte, and reads pid and tid only before
  `name:`: a thread named `evil pid:1 tid:1` names itself, not the kernel's thread 1.
- **A ring QNX can't allocate**: `tracelogger -r` writes the file's header, then fails with
  "tracelog_start: Not enough memory" and status 255 [tested: `--ring --max-mb 512`, or 300 with
  600 MB of `/dev/shmem` taken]. The audit of 2026-11-13 found 384 MB the largest ring that works in
  the VM, so `--ring` takes `--max-mb` up to 384; and qnx-mac gives tracelogger 0.2 seconds after its
  header and refuses the run (126, with tracelogger's own last line) if it has failed by then. A
  tracelogger that fails later is reported at the end with its status and last line.
- **`-s`** works with `-c` and takes fractions (`-s 1.5`) [tested]. With a program it cuts the trace
  if the program runs longer (`truncated`); without one it is the recording's length.
- **`-F1 -F2`** together leave out kernel calls and interrupts [tested]; the summary says which classes
  were recorded (`kernel_calls`, `interrupts`, read from the header's `TRACE_TRACELOGGER_ARGS`).
- **Fast mode** (no `-w`): thread state events carry pid and tid only, so the states have no priority
  and `priorities` is empty [tested]; the probe's trace in fast mode without kernel calls or interrupts
  was 92,366 bytes, against 349,193 in the default wide mode.
- **Longer traces**: 15 seconds in `tests/trace-tests.sh`, 20 seconds of a program by hand (1.7 MB,
  44,633 events), and 3.8 seconds of a hung program at its timeout [tested]. A program making kernel
  calls as fast as it can writes about 5 MB a second; a mostly idle VM about 120 KB a second.
- **The JSON's size** is 3 to 4 times the `.kev` file's [tested: 300 KB of `.kev` gave 963 KB for the
  probe, 1 MB of kernel calls 3.8 MB; the audit's 38 MB gave 139 MB and 512 MB gave 2.1 GB, 31 million
  events, which took 160 s to convert]. The owner kept the 64 MB default and `--max-mb` up to 512,
  so a trace above about 500 MB of JSON gets a `warning` in the summary and the text output, and
  `bytes_json` gives every trace's size. Whether Perfetto opens such files wasn't tested.
- **`/dev/shmem`** holds the `.kev` file [tested]: nothing is left there after a run, a timeout, a busy
  `tracelogger` or Ctrl-C (`tests/trace-tests.sh`).
- **A busy `tracelogger`** exits 255 with "tracelog_acquire: Resource busy" and writes no file
  [tested]; qnx-mac gives 126 before the program starts. Its own lock is `$QNX_MAC_HOME/vm/trace.lock`.
- **`INT_ENTR`/`INT_EXIT`**: still only `INT_DELIVER` in this kernel's traces [tested]. The converter
  makes an instant of every interrupt class event anyway.
- **The exec's loader.** Every traced program's trace has a short process with no name: the shell
  that becomes the program creates it (`PROCCREATE` with the shell as parent) while it calls `exec`;
  it opens the program, maps it and `ldqnx-64.so.2`, and is destroyed about 5 ms later, and QNX logs
  no `PROCCREATE_NAME` for it [tested, found by the audit of 2026-11-13]. The converter names such a
  process `exec of <its parent's last name>`, and ends every open state and CPU slice of a process at
  its `PROCDESTROY`; before, the loader's last `REPLY` ran to the end of the trace.
- **Thread ids are reused**, and a thread's events don't mark its start and end cleanly [tested, with
  `trace-probe sequence`, which creates and joins three threads that all get tid 2]. QNX logs a new
  thread's first `THREADY` just before its `THCREATE`; a joined thread logs `THDESTROY`, `THDEAD`,
  runs once more and logs `THDEAD` again; an `exec` logs `THDESTROY` and `THDEAD` for tid 1, which then
  carries on as the new program's main thread with no `THCREATE`. So the converter starts a new
  thread at a `THCREATE` for an id it has seen, giving it the `THREADY` just before, and closes the
  earlier thread's open state there. Each such thread has its own track (id: tid plus a million times
  its rank) and its own entry in the summary; the trace names its threads before its events, with
  their QNX `tid` in `args`, for `qnx_trace_query`.

Where the implementation departs from the design above, and why:

- **A timeout still writes the trace.** The design had the timeout stop the trace like Ctrl-C. But a
  program that hangs is one a trace explains best, so a timeout sends `tracelogger` `SIGINT` (which
  makes it write what it holds), kills the program, and only then waits for `tracelogger`; the run
  gives 124 with the trace: a hung probe's trace shows its main thread in `MUTEX` until the end
  [tested]. Ctrl-C kills `tracelogger` and the program at once and writes nothing: waiting for a
  `tracelogger` that didn't answer (one stopped with `slay -s STOP`) used to leave the program running
  on QNX, as the audit of 2026-11-13 found [tested, `tests/trace-tests.sh`].
- **User events keep their words as numbers.** `traceprinter` prints a `trace_logi()` event and a
  `trace_logf()` string that fills its words exactly in the same way (no `STR:`, only `d0`, `d1`), and
  a `trace_logi()` value whose bytes are printable reads as text: the spike's converter showed the
  values 32 to 126 as one-character strings. So each user event has `values` (its words) and `text`
  only when the words read as a string with no zero byte; the trace names a numbers event
  `user <code>: <a>, <b>`. Each user event also has its `pid`.
- **More summary fields**, added rather than renamed: `kernel_calls`, `interrupts`, `unparsed_lines`,
  and `running_seconds` for each of the busiest processes of a whole-system trace (the kernel's idle
  threads aren't counted). `messages_sent` counts every message the process sent, the C library's to
  QNX's servers included (108 for the probe, whose client sends 10).
- **`longest_blocked`** is the longest stretch in any state but `RUNNING`, so it is `READY` when that
  is the longest, as the design meant.
- **Kernel calls that fail** (`KER_EXIT` with an `errno`) get an instant of their own, `<CALL> failed:
  errno <n>`; other `KER_EXIT` events stay out, since the call is already on the thread's track.
- **A thread leaves its CPU's track when it blocks**, not only when another thread starts running
  there, and thread and process names with spaces (`io-sock main`) are read whole.
- **The converter streams**, in two passes over `traceprinter`'s text (the names first, so that a
  CPU's slices carry the name a thread gave itself later), writing the JSON a line per event, because
  a 64 MB trace is about a million events. `qnx_trace_query` relies on that layout to read a trace a
  line at a time, and refuses a file that doesn't start and end as qnx-mac writes it.
- **Options**: `--env` and `--no-core` are accepted as for `run`; `--seconds` takes 0.1 to 3600 (the
  MCP tool 0.1 to 600) and `--max-mb` 1 to 512. Without `--timeout`, a `--seconds` longer than 240
  raises the timeout to `--seconds` plus a minute. `qnx_trace`'s `output` defaults to
  `<program>-trace.json` next to the program, since the server has no current directory of its own.

## Not verified

- The JSON opening and rendering in ui.perfetto.dev and `chrome://tracing`: no browser here can hand a
  file to Perfetto. The owner checks it with the probe's trace.
- Tracing overhead: not measured.
