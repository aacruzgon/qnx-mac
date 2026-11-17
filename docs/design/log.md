# `qnx-mac log`: QNX's system log from the Mac

Status: **implemented** (`qnx-mac log`, `run --log`, qnx-mac's reader on QNX
`share/qnx-mac/qnx/qnx-mac-slog.c`, `libexec/qnx-mac/Slog.pm` and `log.pl`, the MCP tool `qnx_log` and
`log` on `qnx_run`), as this design describes. Size: **small to medium**.

`qnx-mac run` returns a program's standard output and error. On QNX, drivers, resource managers and
system services (`io-sock`, `devc-*`, `devb-*`, `random`) and programs that call `slog2f()` or
`syslog()` report through **slog2**, QNX's system log, which neither a person on the Mac nor a coding
agent could see without `vm shell` and knowing `slog2info`. A resource manager that fails to register,
or a driver that rejects a device, says why only there.

## Contents

- [Sources and labels](#sources-and-labels)
- [What QNX provides](#what-qnx-provides)
- [qnx-mac's reader](#qnx-macs-reader)
- [What qnx-mac changes in the persistent image](#what-qnx-mac-changes-in-the-persistent-image)
- [`qnx-mac log`](#qnx-mac-log)
- [`run --log`](#run---log)
- [JSON](#json)
- [MCP](#mcp)
- [Tests](#tests)
- [Decisions for the owner](#decisions-for-the-owner)
- [Limits and what isn't verified](#limits-and-what-isnt-verified)

## Sources and labels

- **[tested]**: run on 2026-11-15 and 2026-11-16 on this Mac (macOS 27.2.1, QEMU 11.1.3, Homebrew
  LLVM 23.1.5), in a persistent VM under a scratch `QNX_MAC_HOME` and in one-shot runs, QNX 8.0.0,
  with qnx-mac at `dafd4ec` and this branch, before and after the audit's fixes. The probe is
  [tests/log-probe.c](../../tests/log-probe.c): every severity from critical to debug2 in two
  buffers, a message on three lines, control characters, bytes that aren't UTF-8, a 3,000-byte
  message, a `syslog()` line and a child with a buffer set of its own; and in modes of their own,
  forged entries, daemons, a flood, short-lived children and buffer sets with names no shell can
  split or cut.
- **[docs]**: the SDP's pages *Utilities: slog2info* and *Utilities: slogger2*
  (`com.qnx.doc.neutrino.utilities`, `Bundle-Version: 8.0.0.20241204`), and `use slog2info` in the VM.
  Described here in qnx-mac's own words.
- **[untested]**: designed, not run.

## What QNX provides

**slogger2** keeps the log in shared memory [docs]. Each process that logs registers a *buffer set*
(up to four buffers) and gets a file `/dev/shmem/slogger2/<set name>.<pid>`; a second set of the same
process is `<set name>.<pid>..<n>`, `<n>` counting from 0 [tested: `ls /dev/shmem/slogger2`]. A set's
name may hold any byte but NUL, and slogger2 rewrites a few as `_` in the file's name [tested: every
byte from 1 to 255 registered with `slog2_register` in the VM, at a name's start and in its middle]:

- **The first byte** stays only if it is a letter or `_`: anything else, a digit, `$`, `-`, `.`, a
  control character or a byte that isn't ASCII included, becomes `_` (`-dash` gives `_dash`, `.`
  gives `_`, `..` gives `_.`, `$(touch /tmp/pwned)` gives `_(touch__tmp_pwned)`).
- **Every other byte** stays, except space, `#`, `&`, `*`, `+`, `,`, `-`, `/`, `?`, `@` and `|`,
  which become `_` (`gl*ob?[x]` gives `gl_ob_[x]`). A newline, a carriage return, a tab, `$`, a
  backslash, quotes, backticks and bytes that aren't UTF-8 stay, a name may end in a dot (`tr.`
  gives the file `tr..<pid>`) or hold `..2` or `..1x`.
- **The name is cut to 63 bytes** (a 70-byte name gives a 63-byte one before `.<pid>`), and an empty
  name is refused.

A process may hold more than 16 sets while it runs [tested: 24, of different names and of one name,
all in `/dev/shmem/slogger2`]; once it exits, its sets go on the queue of exited processes' sets
below, which holds 16, so that at most 16 of them stay: the first 16 it registered [tested: of 24
sets of one name, `<name>.<pid>` and `..0` to `..14` stayed, and `..15` to `..22` were gone]. A
buffer's name keeps commas, and may be empty. The image starts it as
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
  columns on each line, as separate entries, and leaves empty lines out [tested]. Neither form can
  be read back exactly: in the first, a program can write a message whose second line is in
  `slog2info`'s columns and names another process (pid 1, or io-sock with its real set, buffer, pid
  and the current time), which reads as that process's entry; in the second, where messages begin
  and end is lost [tested by the audit of this design: its `A1 inject`, `multi`, `bufname` and
  `forge2` cases, now `tests/log-probe.c --forge`]. There is no option for a delimiter. So qnx-mac
  doesn't parse this text: it has a reader of its own (below).
- Control characters reach the output raw: ESC, BEL, CR, tab, DEL [tested: `cat -v`].
- A 3,000-byte message comes back as its first 501 bytes, and a message comes back cut just after
  its first byte that isn't UTF-8 (`latin1[\xe9`, the rest gone) [tested]. Both are `slog2f`'s: the
  packets that slogger2 holds are already cut [tested: qnx-mac's reader shows the same bytes]. An
  empty message isn't stored at all [tested].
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

`pidin -F '%a %n'` gives each running process's id and path [tested], as `/proc/<pid>/exefile`
does [tested: the same names for every process in the VM]. An exited
process has no name anywhere; its buffer set's name is often the program's.

**libslog2parse** is QNX's library for reading the log, which `slog2info` uses [tested: `pidin mem`
of a running `slog2info` lists `libslog2parse.so.1`] [docs: the SDP's `slog2_parse.h`; described
here in qnx-mac's own words]. `slog2_parse_all()` walks every buffer set
file of the live log (or of a directory), optionally only the sets named in a comma-separated list,
and calls a function once per packet, merged in time order. Each packet comes with its time stamp in
nanoseconds, its type (text, binary, a loss of synchronisation, or a buffer set coming online), its
thread, code and severity, slogger2's sequence number, the owner's pid, the set's file name and the
buffer's name, and its bytes. With its "dynamic" flag it goes on after the last packet and calls
again for each packet as it is written, until stopped. It only reads. [tested: `libslog2parse.so.1`
is in `/system/lib`, in the persistent image and in a one-shot run's.]

**The system's own noise** [tested]: in the VM, `io-sock` and `io-usb-otg` log a failed USB attach
every second (`iousb0: IOUSB rw connect failed`), about 1,100 entries in the first ten minutes. A
filter is what makes the log readable.

## qnx-mac's reader

`share/qnx-mac/qnx/qnx-mac-slog.c` (about 300 lines, 220 of them code) prints the log through `libslog2parse`, one
packet per line, every field that a program chooses in hexadecimal:

```text
<time ns> <flags> <pid> <tid> <sequence> <code> <severity> <type> <file> <buffer> <process> <data>
```

so that nothing a program writes, in its message or its set's and buffer's names, can pass for
another entry or another field: one packet is one entry, with its pid, set and buffer from the
packet, and its message exactly as stored, newlines, empty lines and a final newline included.
A line cut short is never taken for an entry: a text packet's data must end with its NUL byte (a
line cut inside the data, at an even number of digits, would otherwise read as a shorter message),
the last line of a connection that ended without its newline is left out, and a marker of the
remote shell's that follows part of a line (a reader killed between two writes of a line longer than
its 64 KB buffer) is still found; each such part is counted in `unparsed_lines`.
`<process>` is the base name of `/proc/<pid>/exefile` when the process runs as the packet is read
(cached by pid; in live mode for a second), so that no name lookups go over SSH. `-b` passes a list
of set names to the library, `-w` is the live mode; for `run --log`, `-l` lists the buffer set files,
each name in hexadecimal, and `-N <listing>` keeps only the packets of files that aren't in an
earlier listing, comparing whole names (below). It exits 1 with the reason on standard error when
the library fails, with the library's own `errno`: the lookups in `/proc` leave it as it was, where
an exited process's name, not found, used to blame the failure on `ENOENT` [tested: with
`tests/log-shim.c`, a stand-in for the library preloaded into the reader]. [tested: on the whole VM
log, `tests/log-compare.pl` finds its entries identical, line for line, to `slog2info -n`'s; it
reads 1,100 entries in 0.04 s, as `slog2info` does.]

Only the source is in the repository. `bin/qnx-mac` builds it with `qnx-clang -std=gnu17 -O2 -Wall
-Wextra ... -lslog2parse` the first time it is needed, into `$QNX_MAC_HOME/tools/qnx-mac-slog-<key>`,
where `<key>` is a checksum of what decides the binary: the source, those flags, the compiler driver
(`qnx-clang`), Clang's and lld's versions, and the SDP's version (`target/qnx/etc/qversion`),
`slog2_parse.h` and `libslog2parse.so`; so a changed source, a new LLVM or another SDP builds it
again. Worktrees and checkouts that share one `QNX_MAC_HOME` can each need their own build at once,
so a build is removed only once it has gone unused for 30 days: each use marks it (its modification
time), and then the other `qnx-mac-slog-<16 hex digits>` builds whose mark is older than that are
removed, never the one about to be used, nor a build under way (`<name>.<pid>`). Marking and removing
happen under one flock (`tools/.qnx-mac-slog.lock`), so a build that a run has just marked can't be
removed before the run copies it to QNX [tested: `tests/run-host.sh`, through `slog_reader`]. It is
deployed the way UBSan's runtime is:

- **The persistent VM**: once, into `/data/qnx-mac/slog/<key>/`, with a `.complete` mark, through a
  directory of the installing call's own that is then moved into place. Checkouts that share a
  `QNX_MAC_HOME` share its VM, so the rule is the Mac's: each use marks the reader (the modification
  time of `.complete`), and the other `<16 hex digits>` directories beside it whose mark is older
  than 30 days are removed, never the one being used or installed, nor an install under way
  (`<key>.<token>`). QNX's shell has no flock, so marking and removing happen under a directory made
  with `mkdir` (`.qnx-mac-lock`), held for a few file operations; one older than 10 seconds was left
  by a call killed while holding it, and is removed. `libexec/qnx-mac/VmKit.pm` writes this shell
  text, for UBSan's runtime too [tested: `tests/run-host.sh` and `tests/log-host.sh` with fakes,
  `tests/vm-tests.sh` on QNX; before, two checkouts' `qnx-mac log` in turn, A B A B, installed four
  times, each removing the other's, and a `run --log` lost its reader to the other checkout's
  install while its program ran]. `qnx-mac log` tries it, and installs it only when the VM says it's missing (one SSH call
  more, the first time; the remote command checks for it in the same call that reads the log);
  `run --log` installs it before the program starts, as `vm-run.pl` does UBSan's runtime.
- **A one-shot boot**: in the image, as `/system/qnx-mac/.qnx-mac-slog` (a name no `--file` can
  have), only with `--log`.

There is no fallback to `slog2info`: a reader that can't be built (no target files), installed or
run is an error with its reason, `log`'s exit 1 or `run --log`'s `log.error`, and the run itself
goes on.

## What qnx-mac changes in the persistent image

Every SSH connection to the VM orphaned **four** buffer sets [tested: `sshd.<pid>`,
`sshd_session.<pid>` and two `sshd_session.<pid>..<n>`, each 64 KB, each with an `Accepted publickey`
or `Disconnected` line], so four connections (a `run`, a `vm status`, a `qnx-mac log`) pushed a
finished program's entries off the queue. `-o LogLevel=ERROR` doesn't help: sshd registers the sets
anyway, empty [tested]. **`-E /dev/null`**, which sends sshd's own log to a file instead, stops it
[tested: with it, seven `vm shell` calls after a run, the probe's sets were all still there]. The
persistent image's sshd now runs with `-E /dev/null`; the image's fingerprint changes with it, so the
next `vm start` rebuilds the image once. sshd's own messages (logins) are no longer in the system log.
What that costs: the reasons for refused or dropped connections (`MaxStartups`, a refused key or
user), which were readable only over SSH anyway. README's "When SSH refuses connections" says how to
see them: `ssh -v` for the client's side, and `sshd` started again from `vm shell` with `-E
/tmp/sshd.log` for the server's [tested: a refused user's "Invalid user nobody from 10.0.2.2" in
the file, while the existing connection stayed up].

## `qnx-mac log`

```text
qnx-mac log [--program <name>]... [--buffer-set <name>]... [--pid <pid>]... [--severity <level>]
            [-n|--lines <n>|all] [-f|--follow | --wait <seconds>] [--json] [--max-output <bytes>]
```

- Reads the **persistent VM's** log over its SSH connection, as `vm shell` does. Without a running VM
  it says so and exits 1; there is no one-shot boot (a fresh boot has nothing of the user's in its
  log).
- One SSH call runs the reader, with `-b` for `--buffer-set`; the Mac parses and filters. [tested:
  0.7 s for 1,100 entries; 2.3 s the first time, which builds and installs the reader.]
- **Filters** (each one given must match; within one, any item): `--program` matches a running
  process's name, or a buffer set named after the program, as is or as slogger2 stores that name
  (the rules above: a first byte that isn't a letter or `_` as `_`, space and `# & * + , - / ? @ |`
  as `_`, cut to 63 bytes), which is what `syslog()` gives: `9prog` writes to `_prog`, `v1.2-x` to
  `v1.2_x` [tested: `tests/log-host.sh`; `tests/vm-tests.sh` with `9log-probe`, whose syslog() line
  is in `_log_probe`; before, `--program 9prog` and `--program v1.2-x` found nothing]; `--buffer-set` the set's name;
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
  ESC comes out as `\x1b`]. A newline in a name (the process's, the set's, the buffer's) becomes
  `\n`: slogger2 keeps newlines in set and buffer names, which reached the text raw and could start a
  line that read as another entry [tested: `log-probe --names`, seven entries on seven lines; before,
  a name's newline started a line of its own].
- **`--follow`**: prints the last `--lines`, then new entries until Ctrl-C. The remote command prints
  the log once, then runs the reader live (`-w`), whose reprint of the old entries is skipped on the
  Mac by each packet's time stamp in nanoseconds, sequence number and bytes, so that nothing is lost
  between the two and nothing is shown twice. Like `slog2info -w`, the live reader outlives a closed
  connection, so the remote shell keeps the connection's standard input on a descriptor of its own
  and kills the reader when it ends: when qnx-mac closes it on Ctrl-C, or when the connection dies
  [tested: after Ctrl-C, `pidin` shows no reader; exit 130]. The reader names a process that appears
  during the follow itself, from `/proc`, so a follow makes no other SSH call. A follow or wait whose
  connection ends without the remote side's end line says why, and exits 1: "the persistent VM
  stopped" when its state file no longer says running or its QEMU is gone, else "lost the connection
  to the VM" with ssh's last line or how it ended [tested: `vm stop` during a follow in vm-tests.sh;
  before, both read "slog2info -w stopped (status ?)"]. A live reader doesn't notice slogger2
  restarting, which also wipes the log, and would show nothing more [tested by the audit with
  `slog2info -w`]; so the remote command notes slogger2's pid (`pidin -p slogger2`) and checks once a
  second that it still runs, and if it doesn't, stops the reader and says so: the follow or wait
  ends with exit 1 and "slogger2 restarted" [tested: vm-tests.sh restarts slogger2 under a
  follow].
- **`--wait <s>`**: the same, but ends half a second after the first new matching entries, or after
  s seconds, and prints one result: for scripts and agents waiting for a program's line [tested:
  returned 0.5 s after a run's entries]. SIGINT, SIGTERM or SIGHUP end it early with what came so
  far, `ok` false and `error` `interrupted` (`interrupted by SIGTERM`, ...), and exit 130, 143 or 129,
  so that a script can tell it from a wait that ran its course (it exited 0 before).
- **Exit status**: 0 (no matching entries is not an error: an empty list), 1 when the log couldn't
  be read (no VM, SSH failed, the reader failed or couldn't be built or installed), 2 for a usage
  error; 130, 143 or 129 for SIGINT, SIGTERM or SIGHUP (how a `--follow` ends; a `--wait` cut short
  too), 141 when standard output's reader went away.
- **Errors say what to do**: no VM (`start it with: qnx-mac vm start`), SSH (`qnx-mac vm status says
  whether it is answering`), the reader's build failing (with `qnx-clang`'s last line), its install
  failing, `qnx-mac's reader of the system log failed: <its reason>`.

## `run --log`

`run --log` adds what the program **and its children** wrote to the system log during the run, after
it ends, to the text output (on standard error, after the exit status) and to `--json` as `log`.

Which entries [tested]: the run's script has the reader list the buffer set files (`-l`, each name
in hexadecimal) and lists the running processes (`ls /proc`) before the program starts, and once it
has ended (before its process group is killed) has the reader print the packets of the files that
weren't listed (`-N`). The reader compares whole names, so a set whose name holds a newline, a tab
or dots and digits is found exactly [tested: `log-probe --names`'s seven sets all came back; before,
when the script split `ls`'s output and cut the names in the shell, two].
The entries kept are those of **sets that appeared during the run** of **processes that weren't
running when it started**: the program, and its children, whether they had exited, still ran in its
process group, or had left it as daemons do (`setsid()`, `procmgr_daemon()`, which resource managers
call), named by the reader while they run. A process that was running before, such as `io-sock`
registering a new set, is left out. In a persistent VM where other runs start programs at the same
time, a program of theirs that logged during this run is counted too: QNX keeps no record of an
exited process's parent, so "started during the run" is the closest test there is.

Both back ends run the program in a **process group of its own** (`set -m`), capture once it has
ended, then kill the group, so a one-shot run and a persistent VM give the same entries and the same
names [tested: `tests/target-tests.sh` runs `log-probe --daemon` in either; `vm-tests.sh` in the
persistent VM]. Before, a one-shot run left the program in the boot script's group: a child still
running was left out, and one that held standard output open was captured only after it exited,
unnamed.

What else the group changes in a one-shot run, compared on QNX with `main` (`dafd4ec`) and this
branch, one-shot runs with no persistent VM [tested]:

- **A program that stops itself** (`raise(SIGSTOP)`): `main` waited for the timeout (`--timeout 40`:
  exit 124 after 40 s, `before raise` printed); now the run ends at once with exit status 0 and the
  stopped program is killed with its group, which is what the persistent VM does (exit 0 after
  0.3 s): QNX's shell, with job control on, returns from `wait` when the job stops. Left as it is:
  the program didn't work on `main` either, and both back ends now agree.
- **Terminal calls** (`tcgetpgrp(1)`, `tcgetattr()`/`tcsetattr()` on standard output): no SIGTTOU in
  either. The console is a tty (`isatty(1)` is 1) but no one's controlling terminal: `tcgetpgrp(1)`
  is -1 and `tcgetattr()` fails with `ENOTTY` on `main` and on this branch alike; only `getpgrp()`
  differs (the boot script's group on `main`, the program's own here). In the persistent VM
  standard output is a pipe (`isatty(1)` 0, the same `ENOTTY`).

**When**: in the persistent VM the capture is made **by the run's own script**, in its SSH session,
and copied back afterwards like librcheck's events: a capture made after the run, from another
connection, could already have lost the program's sets off the 16-set queue. After a timeout, the
helper makes the capture itself, then. [tested]

**Its time**: the run's script says the program's status (`<token> ended <status>`) as soon as the
program has ended, before the capture, so the capture counts neither against `--timeout` nor in
`run_seconds`, in either back end [tested in `run-host.sh`: a reader that took 4 s under `--timeout
3` gave exit 124 and no log before; now the program's 0, its entries, `run_seconds` under 2]. The
capture has a time of its own on QNX, 30 seconds (`QNX_MAC_LOG_CAPTURE_SECONDS`, 1 to 3600; another
value gives 30, with a warning on standard error, never in `--json`'s standard output): the
script runs the reader in the background, looks every tenth of a second whether it has ended (QNX
has no `timeout` command), and kills it when the time runs out; the log's `error` says so and the
exit status stays the program's. The persistent VM's helper gives what follows the program (the
capture, the group's kill, `tracelogger`'s stop) that time and 30 seconds more before it stops the
remote command itself. The status then stays the program's, librcheck's events (`--memcheck`),
complete once the program has ended, are still read, and a trace is still made from what
`tracelogger` wrote, which gets SIGINT once more and 10 seconds [tested: in `run-host.sh`, and on
QNX with the backstop shortened (`QNX_MAC_TEST_AFTER_SECONDS`, for tests only) and a reader made to
sleep: before, the events were removed first and `memcheck.error` said "librcheck wrote no events";
a trace whose stop the backstop cut still had all its events]. Those 30 seconds, not what is left of
`--timeout`, are all `tracelogger`'s stop gets now: a full 384 MB ring took 3 s to stop and write on
QNX [tested]. A one-shot run's watcher gives what the script sends after the program 120
seconds and the capture's time. The capture writes `<file>.part` and renames it once whole, and
stopping the run's shell (a timeout, an interrupt) also kills what it started besides the program,
each in a process group of its own under `set -m`: before, the reader went on writing its file
after a timeout, and the helper could read it half-written [tested in `run-host.sh`: SIGTERM during
the capture left the reader running; now it is gone]. A program that ends while `vm stop` is
already under way (its guest shutdown sends SIGTERM) still gives 125 when the connection then
closes before the script's end, as when no status comes at all [tested: `vm-tests.sh`'s `vm stop`
during a run, which gave 143 once the status came early; and in `run-host.sh`]; one that ended by
itself keeps its status, and the log says the connection was lost.

**One-shot boots**: supported. The run's script does the same once the program has ended, and sends
the capture over the console as it sends librcheck's events (gzipped, base64, lines starting with
`:`, between `<token> log <pid> <bytes> <gzipped bytes>` and `<token> log-end`) [tested: 16
entries, the child's among them]. The image has the reader with `--log`.

**How much**: the reader's text of the run's entries is cut at **1 MB** in a one-shot run (the
console's limit, about 2,000 entries of 200 bytes: the reader's hexadecimal doubles each message)
and **16 MB** in the persistent VM. The script writes the reader's output to a file, then the
capture holds its line and byte counts and its first 1 MB or 16 MB; the Mac keeps the whole entries
in that part, drops a last line the cut left incomplete, and counts the rest in `size_omitted`
[tested: `log-probe --flood 6000`, 2.8 MB of text, gives 2,182 entries and `size_omitted` 3,818 in a
one-shot run, all 6,000 in the persistent VM]. Before, the cut also took the capture's end marker, so
a run over 1 MB came back with no entries and the wrong reason. The reader prints only the run's
entries (`-P` leaves out the processes that were running before, `-e` the markers of sets coming
online or of lost synchronisation), so nothing the run would drop uses up the limit, and
`size_omitted` counts entries of the run's alone [tested in `log-host.sh`: 30 entries of a process
that ran before and 10 markers ahead of a program's 3 entries; before, they filled the limit, and
the run came back with none of the program's and `size_omitted` 42].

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
"size_omitted": n, "error": null}`, the same entries; `--max-output` keeps the newest entries whose
messages fit in it, and `size_omitted` counts the entries past what the run brings back (1 MB or 16
MB of the reader's text, above), which aren't in `matched`.
`error` says why the log is missing (the run ended first, the console brought it damaged, the
reader failed or couldn't be built); a missing log never changes the run's exit status.

## MCP

- **`qnx_log`** (read-only): `program`, `buffer_set`, `pid` (lists), `severity`, `lines` (default 50,
  at most `limits::LOG_ENTRIES_MAX`, 100), `wait_seconds` (0 to 40: `--wait`, a bounded wait for new
  entries; no follow mode). The result is `qnx-mac log --json`'s, with each message cut to
  `limits::LOG_MESSAGE_MAX_BYTES` (512 bytes; slog2's are at most 501 [tested], so it is a guard)
  and `messages_cut`, the count of messages cut. The size that counts is the JSON's, escapes
  included: each control character is 6 bytes (`\u0001`), so 100 messages of 500 of them were
  319,591 bytes [measured in `mcp/src/log.rs`'s tests; the audit saw 312 KB through the server,
  against the 73 KB this design first estimated]. The server keeps the newest entries whose JSON fits
  in `limits::LOG_JSON_MAX_BYTES` (48 KiB), counting the rest in `omitted` and `server_omitted`: such
  a result is now 48,244 bytes of text [measured through the server in `mcp/tests/client.rs`].
- **`qnx_run`'s `log`** (bool): `run --log`; the result's `log` is the run's, with at most
  `limits::RUN_LOG_ENTRIES_MAX` (50) entries listed, the newest, within
  `limits::RUN_LOG_JSON_MAX_BYTES` (16 KiB of JSON), and the count left out in `omitted` and
  `server_omitted`.

## Tests

- **`tests/log-host.sh`** (Mac only, with a fake `ssh` and a fake reader): the parser on what the
  reader printed in the VM ([tests/log/qnx-mac-slog.txt](../../tests/log/qnx-mac-slog.txt): QNX's
  services, the probe and its forged messages), the multi-line message, a message that tries to pass
  for init's or io-sock's entry, dropped ONLINE packets, every filter, `--lines`, escaping, the JSON
  (valid for any bytes, the fields), `--max-output` and its boundary, the reader's install, the
  errors (no VM, SSH refused, the reader failing, missing or not built, a usage error), `--follow`
  and `--wait` against a fake live reader (old entries not repeated, Ctrl-C's 130, the remote side
  stopped), and `run_log`'s choice of entries.
- **`tests/run-host.sh`**: `run --log` in both back ends with fakes (the capture in the scripts, the
  reader in the one-shot image and installed in the VM once, the JSON `log`, the files removed, the
  reader failing or not built).
- **`tests/vm-tests.sh`** on real QNX: the probe through `log` (filters, severities, escaping, the
  child), its entries against `slog2info -n`'s line for line (`tests/log-compare.pl`), the forged
  messages (`log-probe --forge`: each one entry of the probe's, nothing for init or io-sock),
  `log --follow` (started, an entry written, stopped, no reader left), `log --wait`, and `run --log`
  in the persistent VM (`log-probe --names`' sets among them), and the reader's errors with
  `tests/log-shim.c`; **`tests/target-tests.sh`**: `run --log` in a one-shot boot.
- MCP: schema and golden files, the client test, and `qnx_log` in the end-to-end test.

## Decisions for the owner

1. **sshd's own log goes to `/dev/null`** in the persistent image (`-E /dev/null`), so that qnx-mac's
   SSH connections stop pushing finished programs' entries off slogger2's queue. Without it, `log`
   would rarely show a program that has exited. The alternative, a larger queue (`slogger2 -Q`),
   would mean changing how the image starts slogger2, which mkqnximage's snippets don't reach.
2. **Process names** come from `/proc` (the reader) and so only for running processes; an exited
   process shows as `[pid]` and `process: null`, while `--program` also matches the buffer set named
   after the program, which is what `syslog()` and most code use. `run --log` names the program
   itself.
3. **`--lines` defaults** to 100, and 10 with `--follow`, as `tail -f` does.
4. **Ctrl-C ends `--follow` with 130**, as an interrupt ends every qnx-mac command, not 0.
5. **`--wait`** was added for scripts and the MCP tool: a bounded wait that ends soon after new
   entries come.
6. **`--follow --json`** prints one entry object per line (JSON Lines) instead of one result.
7. **`run --log`'s children** are every process that started during the run and logged: exited,
   still in the program's process group, or a daemon in a session of its own (see above). In a
   persistent VM, another run's processes started meanwhile count too.
8. **Text output's time** is the Mac's local time; JSON's is UTC (ISO 8601) and `epoch_ms`.

Decided in the audit's fix round, beyond what the owner specified:

9. **A one-shot run kills the program's process group** once it has ended, for every run, not only
   with `--log`, as the persistent VM always did: the same entries and names in both, and a child
   left running no longer goes on writing to the console until the VM is shut down.
10. **New fields, nothing renamed**: `run --json`'s `log.size_omitted` (entries past the capture's
    limit, not in `matched`), and the MCP's `server_omitted` in `qnx_log` and in `qnx_run`'s `log`
    (entries the server left out, also counted in `omitted`).
11. **The MCP's size caps**: 48 KiB of entries' JSON for `qnx_log`, 16 KiB for a run's `log`, beside
    the streams' 48 KiB.
12. **An interrupted `--wait`'s JSON** has `ok` false and `error` `interrupted`, like an interrupted
    `run`, with the entries that came so far.
13. **Where the reader lives**: `$QNX_MAC_HOME/tools/qnx-mac-slog-<key>` on the Mac,
    `/data/qnx-mac/slog/<key>/` in the persistent VM (beside UBSan's `/data/qnx-mac/lib`, each
    directory removing only its own versions unused for 30 days), `/system/qnx-mac/.qnx-mac-slog` in a one-shot
    image. `log` installs it the first time a VM needs it, without an extra SSH call when it is
    there.

## Limits and what isn't verified

- The 501-byte cut and the cut at a byte that isn't UTF-8 are `slog2f`'s: the packets hold no more.
- JSON and text keep millisecond times (`epoch_ms`), as before; the reader's nanoseconds are used
  only to tell packets apart.
- Binary packets (type 1) are shown as their bytes, escaped; no program in the VM writes them
  [tested: none in the whole log], so how `slog2info` shows them isn't compared.
- A system log large enough to take more than 60 seconds to read over SSH fails, with one JSON
  error and nothing left on the Mac [tested by the audit, with `slog2info` stopped for 70 s].
- A follow sees an exited process's entries only while its buffer set is still on slogger2's queue
  of 16 when the live reader looks: 40 children that each log once and exit within a second give
  16 entries [tested: the same with the earlier `slog2info -w`]. 15 come whole, the last 0.1 s after
  the run (4.4 s before the reader named processes, when each new one cost an SSH call).
