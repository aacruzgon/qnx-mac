# `qnx-mac log`: QNX's system log from the Mac

Status: **implemented** (`qnx-mac log`, `run --log`, `libexec/qnx-mac/Slog.pm` and `log.pl`, the MCP
tool `qnx_log` and `log` on `qnx_run`), as this design describes. Size: **small to medium**.

`qnx-mac run` returns a program's standard output and error. On QNX, drivers, resource managers and
system services (`io-sock`, `devc-*`, `devb-*`, `random`) and programs that call `slog2f()` or
`syslog()` report through **slog2**, QNX's system log, which neither a person on the Mac nor a coding
agent could see without `vm shell` and knowing `slog2info`. A resource manager that fails to register,
or a driver that rejects a device, says why only there.

## Contents

- [Sources and labels](#sources-and-labels)
- [What QNX provides](#what-qnx-provides)
- [What qnx-mac changes in the persistent image](#what-qnx-mac-changes-in-the-persistent-image)
- [`qnx-mac log`](#qnx-mac-log)
- [`run --log`](#run---log)
- [JSON](#json)
- [MCP](#mcp)
- [Tests](#tests)
- [Decisions for the owner](#decisions-for-the-owner)
- [Limits and what isn't verified](#limits-and-what-isnt-verified)

## Sources and labels

- **[tested]**: run on 2026-11-15 on this Mac (macOS 27.2.1, QEMU 11.1.3, Homebrew LLVM 23.1.5), in a
  persistent VM under a scratch `QNX_MAC_HOME` and in one-shot runs, QNX 8.0.0, with qnx-mac at
  `dafd4ec` and this branch. The probe is [tests/log-probe.c](../../tests/log-probe.c): every severity
  from critical to debug2 in two buffers, a message on three lines, control characters, bytes that
  aren't UTF-8, a 3,000-byte message, a `syslog()` line and a child with a buffer set of its own.
- **[docs]**: the SDP's pages *Utilities: slog2info* and *Utilities: slogger2*
  (`com.qnx.doc.neutrino.utilities`, `Bundle-Version: 8.0.0.20241204`), and `use slog2info` in the VM.
  Described here in qnx-mac's own words.
- **[untested]**: designed, not run.

## What QNX provides

**slogger2** keeps the log in shared memory [docs]. Each process that logs registers a *buffer set*
(up to four buffers) and gets a file `/dev/shmem/slogger2/<set name>.<pid>`; a second set of the same
process is `<set name>.<pid>..<n>` [tested: `ls /dev/shmem/slogger2`]. The image starts it as
`slogger2 -U 21:21` [tested: `pidin -p slogger2 arg`]. A program's `syslog()` lines land in a set
named after the program with `-` as `_` (`log-probe` gives `log_probe`), in a buffer called `slog`,
with syslog's own `<11>Nov 15 20:24:39 log-probe:` prefix in the message [tested]. Severities are 0
(shutdown) to 7 (debug2), lower being more severe [docs, `<sys/slog2.h>`].

**What happens to a process's buffers when it exits** [docs, *slogger2* `-Q`]: they stay in RAM, on a
queue of orphaned buffer sets, 16 by default; the 17th to arrive pushes out the oldest. The image
doesn't set `-Q`. [tested: a probe's entries were still readable 20 s after it exited, then gone a
minute later, after a few `vm shell` calls.]

**slog2info** prints the log [docs, `use slog2info`, all tested]:

- One entry per line: time, `<set>.<pid>` file name, buffer name, code, message; right-aligned
  columns, the message after two spaces. `-f` prints the time as `<seconds since the epoch>.<ms>`
  (milliseconds only), `-t` adds the thread id, `-s` the severity as a number (`-S` as
  `SLOG2_WARNING`). A `*` after the buffer name marks the oldest entry still in that buffer.
- The VM's clock is UTC [tested: `date` on QNX against `date -u` on the Mac], and the time is
  `CLOCK_REALTIME` (slogger2 `-m` would make it monotonic; the image doesn't) [docs].
- Entries of all sets come merged in time order [tested].
- A message with newlines continues on lines of its own, with no columns; `-n` instead repeats the
  columns on each line, as separate entries [tested]. qnx-mac uses the first form and joins the lines
  back into one message.
- Control characters reach the output raw: ESC, BEL, CR, tab, DEL [tested: `cat -v`].
- A 3,000-byte message comes back as its first 500 bytes [tested]. A message comes back cut just
  after its first byte that isn't UTF-8 (`latin1[\xe9`, the rest gone) [tested]. Which of `slog2f`
  and `slog2info` does either isn't known.
- `-b set1,set2`: only those buffer sets, by exact name [tested: `-b logprobe` leaves out
  `logprobe_child`]. `-l <file>`: one set file; `-e code,...`: only those codes (numbers) [tested].
  There is no filter by severity or by process.
- `-w`: prints the whole log, then new entries as they come; `-W`: new entries only. Each line is
  written as it comes, also to a pipe [tested: over SSH]. In these modes slogger2 also prints a line
  with no buffer, code 0 and severity 0, `-----ONLINE-----`, when a buffer set comes online
  [tested]; it isn't an entry, and qnx-mac drops it.
- `-w` and `-W` run until killed. When the SSH connection that started one is closed, it **keeps
  running** on QNX until it next writes [tested: killing the Mac's `ssh` left `slog2info -W` in
  `pidin`].
- **The exit status is always 0**: for a bad option (`slog2info -x` prints `Error with argument
  '-x'`), for a set that doesn't exist, for a file that doesn't exist [tested]. Failures show only as
  text on standard error.
- `-c` clears buffers and `-V` changes a set's verbosity: both change the system, and qnx-mac never
  uses them.

`pidin -F '%a %n'` gives each running process's id and path [tested]; `%P` its process group. An
exited process has no name anywhere; its buffer set's name is often the program's.

**The system's own noise** [tested]: in the VM, `io-sock` and `io-usb-otg` log a failed USB attach
every second (`iousb0: IOUSB rw connect failed`), about 1,100 entries in the first ten minutes. A
filter is what makes the log readable.

## What qnx-mac changes in the persistent image

Every SSH connection to the VM orphaned **four** buffer sets [tested: `sshd.<pid>`,
`sshd_session.<pid>` and two `sshd_session.<pid>..<n>`, each 64 KB, each with an `Accepted publickey`
or `Disconnected` line], so four connections (a `run`, a `vm status`, a `qnx-mac log`) pushed a
finished program's entries off the queue. `-o LogLevel=ERROR` doesn't help: sshd registers the sets
anyway, empty [tested]. **`-E /dev/null`**, which sends sshd's own log to a file instead, stops it
[tested: with it, seven `vm shell` calls after a run, the probe's sets were all still there]. The
persistent image's sshd now runs with `-E /dev/null`; the image's fingerprint changes with it, so the
next `vm start` rebuilds the image once. sshd's own messages (logins) are no longer in the system log.

## `qnx-mac log`

```text
qnx-mac log [--program <name>]... [--buffer-set <name>]... [--pid <pid>]... [--severity <level>]
            [-n|--lines <n>|all] [-f|--follow | --wait <seconds>] [--json] [--max-output <bytes>]
```

- Reads the **persistent VM's** log over its SSH connection, as `vm shell` does. Without a running VM
  it says so and exits 1; there is no one-shot boot (a fresh boot has nothing of the user's in its
  log).
- One SSH call runs `pidin -F '%a %n'` (names of running processes), then `slog2info -f -t -s`, with
  `-b` for `--buffer-set`; the Mac parses and filters. [tested: 0.7 s for 1,124 entries.]
- **Filters** (each one given must match; within one, any item): `--program` matches a running
  process's name, or a buffer set named after the program (as is, or with characters other than
  letters, digits and `_` as `_`, which is what `syslog()` gives); `--buffer-set` the set's name;
  `--pid` the process; `--severity` keeps that level and more severe. Names are letters, digits and
  `. _ + -`, at most 64.
- `--lines`: the last n matching entries, 100 by default (10 with `--follow`), or `all`.
- **Text**: one line per entry, `2026-11-15 15:34:29.592 log-probe[4251665] logprobe/main ERROR
  code 101: R1 error: level 2`: the time on the Mac's clock, the process name (when it is running,
  else only `[pid]`), set/buffer, severity, the code when not 0, the message. Lines of a message after
  its first are indented. **Log text is data from QNX**: control characters become `\t`, `\r`,
  `\xNN`, C1 controls and the characters that reorder text (U+200E, U+200F, U+202A to U+202E, U+2066
  to U+2069) and U+2028, U+2029 `\u{NNNN}`, a byte that isn't UTF-8 `\xNN`, and a backslash `\\`,
  so that the text `\x1b` in a message reads `\\x1b`, not like an escaped ESC [tested: the probe's
  ESC comes out as `\x1b`].
- **`--follow`**: prints the last `--lines`, then new entries until Ctrl-C. The remote command prints
  the log once, then runs `slog2info -w`, whose reprint of the old entries is skipped on the Mac by
  their exact text, so that nothing is lost between the two and nothing is shown twice. Since
  `slog2info -w` outlives a closed connection, the remote shell keeps the connection's standard input
  on a descriptor of its own and kills `slog2info` when it ends: when qnx-mac closes it on Ctrl-C, or
  when the connection dies [tested: after Ctrl-C, `pidin` shows no `slog2info`; exit 130]. A process
  that appears during the follow is named with one `pidin -p` call.
- **`--wait <s>`**: the same, but ends half a second after the first new matching entries, or after
  s seconds, and prints one result: for scripts and agents waiting for a program's line [tested:
  returned 0.5 s after a run's entries].
- **Exit status**: 0 (no matching entries is not an error: an empty list), 1 when the log couldn't
  be read (no VM, SSH failed, `slog2info` missing or saying it failed), 2 for a usage error; 130, 143
  or 129 for SIGINT, SIGTERM or SIGHUP (how a `--follow` ends), 141 when standard output's reader went
  away.
- **Errors say what to do**: no VM (`start it with: qnx-mac vm start`), SSH (`qnx-mac vm status says
  whether it is answering`), `slog2info` missing from the image, `slog2info failed: <its message>`
  when it says something on standard error and no entries came.

## `run --log`

`run --log` adds what the program **and its children** wrote to the system log during the run, after
it ends, to the text output (on standard error, after the exit status) and to `--json` as `log`.

Which entries [tested]: the run's script lists the buffer set files before the program starts, and
once it has ended (before its process group is killed) lists them again and runs `pidin -F '%a %P
%n'`. The entries kept are those of **sets that appeared during the run** whose process is the
program, or was in its process group at its end, or **had already exited** (its children). A set of a
process still running elsewhere is left out. In a persistent VM where other runs start programs at the
same time, a program of theirs that logged and exited during this run is counted too: QNX keeps no
record of an exited process's parent.

**When**: in the persistent VM the capture is made **by the run's own script**, in its SSH session,
and copied back afterwards like librcheck's events: a capture made after the run, from another
connection, could already have lost the program's sets off the 16-set queue. After a timeout, the
helper makes the capture itself, then. [tested]

**One-shot boots**: supported. The run's script does the same once the program has ended, and sends
the capture over the console as it sends librcheck's events (gzipped, base64, lines starting with
`:`, between `<token> log <pid> <bytes> <gzipped bytes>` and `<token> log-end`), at most 1 MB of
`slog2info` text [tested: 16 entries, the child's among them].

## JSON

`qnx-mac log --json` prints one object (with `--follow`, one entry object per line instead):

```json
{"ok": true,
 "entries": [{"time": "2026-11-15T20:34:29.592Z", "epoch_ms": 1794774869592, "pid": 4251665, "tid": 1,
              "process": "log-probe", "buffer_set": "logprobe", "buffer": "main",
              "severity": "error", "severity_level": 2, "code": 101, "message": "R1 error: level 2"}],
 "matched": 1, "omitted": 0, "unparsed_lines": 0, "warnings": [], "error": null}
```

`process` is null when the process had exited. `matched` counts the entries that passed the filters,
`omitted` those of them left out (older than `--lines`, or beyond `--max-output`), `new_entries` (with
`--wait`) those that came while waiting. `--max-output <bytes>` keeps the newest entries whose messages
fit in it. Messages go through qnx-mac's JSON escaping: valid JSON for any bytes (U+FFFD for bytes
that aren't UTF-8, control characters escaped).

`run --json`'s `log` is null without `--log`, else `{"entries": [...], "matched": n, "omitted": n,
"error": null}`, the same entries; `--max-output` keeps the newest entries whose messages fit in it.
`error` says why the log is missing (the run ended first, the console brought it damaged, no
`slog2info`); a missing log never changes the run's exit status.

## MCP

- **`qnx_log`** (read-only): `program`, `buffer_set`, `pid` (lists), `severity`, `lines` (default 50,
  at most `limits::LOG_ENTRIES_MAX`, 100), `wait_seconds` (0 to 40: `--wait`, a bounded wait for new
  entries; no follow mode). The result is `qnx-mac log --json`'s, with each message cut to
  `limits::LOG_MESSAGE_MAX_BYTES` (512 bytes; slog2's are at most 500 [tested], so it is a guard)
  and `messages_cut`, the count of messages cut. An entry's fields take about 230 bytes of JSON
  besides its message, so 100 entries of 500 bytes are about 73 KB, under the 25,000-token budget of
  `docs/mcp.md`.
- **`qnx_run`'s `log`** (bool): `run --log`; the result's `log` is the run's, with at most
  `limits::RUN_LOG_ENTRIES_MAX` (50) entries listed, the newest, and the count left out in `omitted`.

## Tests

- **`tests/log-host.sh`** (Mac only, with a fake `ssh` on PATH): the parser on `slog2info` text
  recorded from the VM ([tests/log/slog2info.txt](../../tests/log/slog2info.txt): QNX's services and
  the probe), the multi-line message, the dropped ONLINE marker, every filter, `--lines`, escaping,
  the JSON (valid for any bytes, the fields), `--max-output`, the errors (no VM, SSH refused,
  `slog2info` missing or failing, a usage error), `--follow` and `--wait` against a fake
  `slog2info -w` (old entries not repeated, Ctrl-C's 130, the remote side stopped), and `run_log`'s
  choice of entries.
- **`tests/run-host.sh`**: `run --log` in both back ends with fakes (the capture in the scripts, the
  JSON `log`, the files removed).
- **`tests/vm-tests.sh`** on real QNX: the probe through `log` (filters, severities, escaping, the
  child), `log --follow` (started, an entry written, stopped, no `slog2info` left), `log --wait`, and
  `run --log` in the persistent VM; **`tests/target-tests.sh`**: `run --log` in a one-shot boot.
- MCP: schema and golden files, the client test, and `qnx_log` in the end-to-end test.

## Decisions for the owner

1. **sshd's own log goes to `/dev/null`** in the persistent image (`-E /dev/null`), so that qnx-mac's
   SSH connections stop pushing finished programs' entries off slogger2's queue. Without it, `log`
   would rarely show a program that has exited. The alternative, a larger queue (`slogger2 -Q`),
   would mean changing how the image starts slogger2, which mkqnximage's snippets don't reach.
2. **Process names** come from `pidin` and so only for running processes; an exited process shows
   as `[pid]` and `process: null`, while `--program` also matches the buffer set named after the
   program, which is what `syslog()` and most code use. `run --log` names the program itself.
3. **`--lines` defaults** to 100, and 10 with `--follow`, as `tail -f` does.
4. **Ctrl-C ends `--follow` with 130**, as an interrupt ends every qnx-mac command, not 0.
5. **`--wait`** was added for scripts and the MCP tool: a bounded wait that ends soon after new
   entries come.
6. **`--follow --json`** prints one entry object per line (JSON Lines) instead of one result.
7. **`run --log`'s children** include any process that logged and exited during the run (see above).
8. **Text output's time** is the Mac's local time; JSON's is UTC (ISO 8601) and `epoch_ms`.

## Limits and what isn't verified

- A message line that itself looks exactly like `slog2info`'s columns would be read as a new entry.
- Entries are kept at millisecond resolution, so two identical entries in the same millisecond are
  told apart from the old ones in a follow only by their count.
- The 500-byte cut and the cut at a byte that isn't UTF-8 are QNX's.
- `slogger2` restarting under a `--follow` ends it with an error [untested].
- A system log large enough to take more than 60 seconds to read over SSH fails [untested].
