# `qnx-mac core`: crash dumps and post-mortem debugging

Status: implemented; [As built](#as-built) says where the implementation differs from this design.
Size: **medium**.

Opening a core file already works: `qnx-mac debug --core <file> <program>` takes a core on the Mac or
at a path on QNX, and the MCP server's `qnx_debug_start` has `mode: core`. What is missing is
everything around it: `qnx-mac run` doesn't say that a crash left a core, the core stays on the VM's
small disk under a name the next crash overwrites, a one-shot run's core is lost with the VM, and
nothing checks that the program given to GDB is the one that crashed. This design makes a crash
leave a core you can open with one command, in the terminal, in VS Code or through MCP.

## Contents

- [Sources and labels](#sources-and-labels)
- [What exists already](#what-exists-already)
- [How QNX 8.0 writes core files](#how-qnx-80-writes-core-files)
- [The spikes](#the-spikes)
- [Design](#design)
  - [The VM's dumper](#the-vms-dumper)
  - [Persistent VM runs](#persistent-vm-runs)
  - [One-shot runs](#one-shot-runs)
  - [The core store](#the-core-store)
  - [Copying cores back, not opening them on QNX](#copying-cores-back-not-opening-them-on-qnx)
  - [Matching the core with its binary and debug information](#matching-the-core-with-its-binary-and-debug-information)
  - [Command line](#command-line)
  - [JSON output](#json-output)
  - [GDB in the terminal](#gdb-in-the-terminal)
  - [VS Code](#vs-code)
  - [MCP tools](#mcp-tools)
- [Implementation](#implementation)
- [Tests](#tests)
- [Risks](#risks)
- [Decisions for the owner](#decisions-for-the-owner)
- [Not verified](#not-verified)
- [As built](#as-built)

## Sources and labels

- **[tested]**: run on 2026-11-12 on this Mac (macOS 27.2.1, QEMU 11.1.3, Homebrew LLVM 23.1.5, the
  SDP's GDB 14.2 `qnx800-gdb-14.2-release-55-g85f1a3`), in a persistent VM and a one-shot run of
  QNX 8.0.0 (`2026/06/05-16:21:14EDT`), with qnx-mac at `78e899d`. Commands are given.
- **[docs]**: the SDP's own documentation, `$QNX_TARGET/usr/help/eclipse/plugins/
  com.qnx.doc.neutrino.utilities` (`Bundle-Version: 8.0.0.20241204`), pages *dumper* and
  *coreinfo*; and `use dumper` on the VM, the binary's own usage, which documents two options the
  page lacks (`-D`, `-M`).
- **[untested]**: designed, not run.

## What exists already

[tested, and covered by `tests/debug-tests.sh`'s "core files" cases]:

- `qnx-mac debug --core /data/var/dumper/app.core app` copies the core from QNX over SSH into the
  session's directory on the Mac (`vm_ssh "cat ..."`), mounts it in GDB's container and runs
  `core-file`. With a core already on the Mac it needs no VM.
- `bin/qnx-gdb` passes `--core` through, so an editor can open a core too.
- The MCP server's `qnx_debug_start` takes `mode: core` with `core` a path in the roots or an
  absolute path on QNX; the session is `stopped` with `reason: core`, and resuming is refused
  ([docs/mcp.md](../mcp.md#starting)).

Gaps [tested unless noted]:

1. `qnx-mac run` reports `exit status 139 (probably SIGSEGV)` and nothing about the core
   QNX wrote; the user has to know to look in `/data/var/dumper` (the test does `ls -t | head -1`).
2. The core is named `<program>.core`: a second crash of the same program overwrites it, and two at
   once race.
3. Cores stay on the VM's `/data` partition (257 MB, 248 MB free on a fresh VM), which also holds
   `/tmp`, until the image is rebuilt. A 3.3 MB core per crash of a small C++ program adds up.
4. A one-shot run writes a core too, on a disk that is thrown away.
5. Nothing checks that the binary matches the core. GDB only compares times: with a rebuilt binary it
   said `warning: exec file is newer than core file.` and showed a backtrace anyway.

## How QNX 8.0 writes core files

[docs: *Utilities: dumper*, `use dumper`]

- `dumper` runs in the background. When a process is terminated by `SIGABRT`, `SIGBUS`, `SIGEMT`,
  `SIGFPE`, `SIGILL`, `SIGQUIT`, `SIGSEGV`, `SIGSYS`, `SIGTRAP` or `SIGXCPU` that it doesn't handle,
  the kernel asks `dumper` (through `/proc/dumper`) to write an ELF core: registers of every thread,
  the memory map, memory, and QNX notes. `kill -SIGABRT <pid>` dumps a running process; `dumper -p
  <pid>` dumps one at once and exits.
- Where: `-d <dir>`, default the user's home or `/tmp`. `-M <uid>`: processes with a uid of at
  least `uid` go to their home's `-D <subdirectory>` instead.
- Names: `<program>.core`; `-I` adds the pid (`<program>-<pid>.core` [tested]); `-n`/`-N <max>`
  number them; `-u` adds a timestamp. `-z <1-9>` gzips them.
- Size: `-s <size>` truncates at a size (an incomplete core); `-H <size>` writes no memory for a
  process using more than that (a complete core without memory, never a partial one); `-m` never
  writes memory; `-S` skips shared memory; `-t` only the faulting thread's stack. `RLIMIT_CORE` also
  limits it.
- `-b` writes a backtrace to `slog2` (needs `libbacktrace.so.1`).
- `coreinfo` (host and target) prints a core's process, threads, memory map and link map, "with
  build IDs of the associated binaries" (`-l`). It checks for a valid QNX license first.
- GDB opens a core with `gdb program_binary program_core`.

The VM [tested]:

- mkqnximage's default image starts `dumper -U 30:30 -d /data/var/dumper -M 1000 -D cores` (from
  its `startup.sh`), both in the persistent VM and in one-shot runs. Programs run as root, so their
  cores go to `/data/var/dumper`, mode `0640`, owner root, group 30.
- `ulimit -a` in the VM: `coredump(blocks) unlimited`.
- `tests/debug/threads.cpp crash` (`raise(SIGSEGV)`) left a 3,346,432-byte core in the persistent
  VM, and [spikes/crashcheck.c](spikes/crashcheck.c) (a C program whose child raises `SIGSEGV`) left a
  1,626,112-byte core in a one-shot run. Gzip at level 1 makes the first one 1,153,483 bytes.

## The spikes

[tested] With a scratch `QNX_MAC_HOME` and the persistent VM:

```sh
qnx-clang++ -g -O0 tests/debug/threads.cpp -o threads
qnx-mac run --json threads crash
# {"ok":false,"exit_code":139,"signal":"SIGSEGV","vm":"persistent",...}
qnx-mac vm shell -- ls -l /data/var/dumper          # threads.core, 3346432 bytes
printf 'bt\ninfo threads\ninfo sharedlibrary\nquit\n' | qnx-mac debug --core /data/var/dumper/threads.core threads
```

```text
qnx-mac: copying the core file from QNX
Core was generated by `/tmp/qnx-mac-810c52d23a8f37f7/threads'.
Program terminated with signal SIGSEGV, Segmentation fault.
#0  SignalKill () at .../lib/c/kercalls/aarch64/SignalKill.S:7
#1  0x000000514895d8a0 in main (argc=2, argv=0x486fa22bf8) at tests/debug/threads.cpp:49
```

In 2.5 seconds, with every library's symbols read (`info sharedlibrary`: `Yes` for libc++, libm,
ldqnx-64, libc and libgcc_s, from the Mac's target files).

Further findings:

- **The core is complete when the shell sees the exit status.** Five crashes in a row, each core's
  size checked right after the status and again a second later: equal every time [tested]. So
  `run` can fetch the core as soon as the program's status is known.
- **`dumper -I` gives each crash its own file.** Restarted with `-I` (`slay -f dumper; dumper -U
  30:30 -d /data/var/dumper -M 1000 -D cores -I &` from `vm shell`), it outlived the SSH session,
  and two crashes of the same program at once left `threads-2306068.core` and
  `threads-2306069.core` [tested].
- **Build IDs match.** The driver links with `--build-id=md5`; `coreinfo -l` (run in the container)
  lists the core's binaries with their GNU build IDs: the program's (`c781107c...`, the same as
  `qnx-readelf -n threads`) and libc++, libm, ldqnx-64, libc and libgcc_s, whose IDs equal those of
  the Mac's target files [tested]. `coreinfo -i -t` gives the pid, the arguments
  (`/tmp/qnx-mac-810c52d23a8f37f7/threads crash`) and the faulting thread (`thread 1
  SIGNALLED-SIGSEGV`) [tested].
- **GDB doesn't check them.** A rebuilt `threads2` (build ID `5b3306fe...`) opened against the same
  core gave only `warning: exec file is newer than core file.` [tested].
- **Editors' path works.** `bin/qnx-gdb --interpreter=mi --core threads.core threads` answered
  `-thread-info` and `-stack-list-frames` with the crash's frames, and `-exec-continue` with
  `^error,msg="The program is not being run."` [tested]. VS Code itself wasn't run.
- **The console can carry a core.** In the persistent VM, `base64 < core.gz > /dev/ser1` moved the
  1.15 MB gzipped core to QEMU's console log in 6.1 s (about 190 KB/s); the raw 3.3 MB took 18.4 s
  [tested]. QNX's image has `gzip`, `base64` and `uuencode` [tested].

## Design

### The VM's dumper

Both images (persistent and one-shot) restart `dumper` from qnx-mac's `post_start.custom` snippet with
the options qnx-mac needs, keeping the image's own:

```sh
slay -f dumper
dumper -U 30:30 -d /data/var/dumper -M 1000 -D cores -I -H 128M </dev/null >/dev/null 2>&1 &
```

- `-I` puts the pid in the name, so a run fetches exactly its own program's core, and simultaneous
  crashes don't overwrite each other. The pid is known: `vm-run.pl` already keeps it in
  `<run dir>/.qnx-mac-pid`.
- `-H 128M` writes a core without memory for a process using more than 128 MB, rather than filling
  `/data` (257 MB) with one core. The registers, threads and stacks' addresses are still there;
  [decision 3](#decisions-for-the-owner).
- Both values join the image's fingerprint (`vm_fingerprint`), so a changed setting rebuilds the
  image, as other snippet changes do.

Restarting through `slay` is a little crude. mkqnximage's own `startup.sh` and `slm.builtin` hold the
command line; overriding them through a mkqnximage option would be cleaner, but mkqnximage has none
for `dumper` [tested: `mkqnximage --help`], and editing its inputs means carrying a copy of an SDP
file, which the repository can't hold.

### Persistent VM runs

When the program ends with a status of 128 plus one of `dumper`'s signals (134 `SIGABRT`, 138
`SIGBUS`, 135 `SIGEMT`, 136 `SIGFPE`, 132 `SIGILL`, 131 `SIGQUIT`, 139 `SIGSEGV`, 140 `SIGSYS`,
133 `SIGTRAP`, 158 `SIGXCPU`), `vm-run.pl`, still inside the run:

1. looks for `/data/var/dumper/<name>-<pid>.core`, waiting up to 2 seconds (it was always there at
   once in the spike);
2. copies it to the core store on the Mac over the run's SSH connection, gzip-free (loopback; the
   3.3 MB core took well under a second within `debug --core`'s 2.5 s), and removes it from QNX;
3. copies the program and its `--file` files into the same store entry, from the Mac, since they
   are the exact bytes that ran;
4. records what's needed to open it later in `info.json`.

`run` then prints, after its usual status line:

```text
qnx-mac: exit status 139 (probably SIGSEGV) after 0.4s
qnx-mac: core file kept as threads-20261112-005243-1138705 (3.2 MB): qnx-mac core show threads-20261112-005243-1138705
```

A status of 128 + N is only "probably" a signal (README, *The persistent VM*), but a core file with
the program's pid settles it: when a core is found, `signal` is certain, and the JSON says so
(`"signal_source": "core"`).

`--no-core` turns it off for a run. The time spent fetching counts in the run's timeout, so a
timeout still means what it says.

### One-shot runs

A one-shot run has no SSH. After the program exits, the image's run script (`.qnx-mac-run` in
`bin/qnx-mac`'s `post_start.custom`) checks for `/data/var/dumper/<name>-<pid>.core` (the script
knows `$!`), and if one is there writes it to the console between markers, before its exit marker:

```text
qnx-mac-<token> core <bytes> <name>-<pid>.core
<base64 of gzip -1 of the core, 76 columns>
qnx-mac-<token> core-end
```

`watch-console.pl` decodes it into the core store, so the program's output never contains it. At the
measured 190 KB/s, a 1.6 MB core (1 MB or less gzipped) costs about 5 seconds. Over
`QNX_MAC_CORE_CONSOLE_MAX` (default 16 MB gzipped, about 90 s) the core is skipped, and the JSON says
why (`"core": {"skipped": "larger than 16 MB gzipped: run in the persistent VM (qnx-mac vm start) to
keep it"}`). The transfer has its own limit of 120 seconds, outside the program's `--timeout`, so a
program that crashes after 299 of 300 seconds still gets its core.

### The core store

`$QNX_MAC_HOME/cores/<id>/`, mode 700, where `<id>` is `<program>-<YYYYMMDD-HHMMSS>-<pid>`:

```text
threads-20261112-005243-1138705/
  core          the core file
  program/      the program and its --file files, as they ran (copies)
  info.json     what was run and found
```

`info.json`: `{"id", "created", "program": "<path on the Mac when it ran>", "program_copy",
"files": [...], "args": [...], "signal", "exit_code", "pid", "vm": "persistent|one-shot",
"qnx_path": "/data/var/dumper/<name>-<pid>.core", "bytes", "build_id", "sysroot_build_ids":
{"libc.so.6": "..."}}`.

- **Retention**: the 20 most recent cores and at most 1 GB in all, the oldest removed first, checked
  each time one is added; `QNX_MAC_CORE_KEEP` and `QNX_MAC_CORE_MAX_MB` change them. `qnx-mac core
  rm` removes by hand.
- The store is outside every project, so a core (process memory, possibly secrets) never ends up in
  a repository by accident; `qnx-mac core export <id> <dir>` copies one out for a bug report.

### Copying cores back, not opening them on QNX

Copy back, always. Reasons:

- The VM's `/data` is small (257 MB) and shared with every run's `/tmp`; cores left there fill it.
- Cores on QNX are lost when the image is rebuilt (a qnx-mac update or an SDP resync) and, for
  one-shot runs, at once.
- GDB runs on the Mac side (in the container) anyway: `debug --core <QNX path>` already copies the
  core to the Mac before opening it. Opening on QNX would mean running `pdebug` and reading the core
  remotely, which this GDB doesn't do.
- A core on the Mac needs no VM to debug, and can be kept with the exact binary.

The cost is disk space on the Mac (bounded by retention) and a second or so per crash.

### Matching the core with its binary and debug information

GDB needs the exact binary with its debug information; it only warns when the file is newer
[tested]. Three layers:

1. **Keep the binary.** The store keeps a copy of the program and its `--file` libraries as they ran,
   and `qnx-mac core debug` and `show` open the core with that copy. Rebuilding the project doesn't
   break an old core. Sources are not copied: GDB shows today's source lines, and says when a source
   file is newer than the binary.
2. **Check build IDs** when the core didn't come from `run` (a core from `core pull`, or `debug --core
   <file> <program>` with a program of the user's choice): `coreinfo -l` gives the build IDs of the
   core's binaries [tested]; qnx-mac compares the first with `qnx-readelf -n <program>`'s. A mismatch
   gives `qnx-mac: <program> (build ID 5b3306fe...) is not the binary that crashed (c781107c...):
   the backtrace would be wrong` and exit 126, unless `--force`. A program built without a build ID
   (by another linker) gives a warning, not an error. `coreinfo` needs the license check to pass;
   if it fails, qnx-mac warns that it couldn't check and carries on.
3. **Check QNX's libraries.** The same `coreinfo -l` lists `libc.so.6` and the rest with their build
   IDs, which matched the Mac's target files [tested]. After a `qnx-mac setup` resync from a newer SDP
   they might not: qnx-mac compares them and warns, naming the libraries whose frames may be wrong.
   `info.json` keeps the IDs seen at crash time, so `show` doesn't need `coreinfo` for cores from
   `run`.

### Command line

```text
qnx-mac core list [--json]       List the kept core files, newest first
qnx-mac core show [--json] <id | core file> [<program>]
                                 What crashed and where: the signal, the faulting thread, and a
                                 backtrace of every thread. Needs no VM
qnx-mac core debug [--interpreter mi2|dap] <id>
                                 Open GDB on a kept core, with the binary that crashed
qnx-mac core pull [--json] [<path on QNX>]
                                 Copy core files from the persistent VM's /data/var/dumper into
                                 the store (all of them by default), and remove them from QNX
qnx-mac core rm <id>... | --all  Remove kept core files
qnx-mac core export <id> <dir>   Copy a kept core, its binaries and info.json to a directory
qnx-mac run --no-core ...        Don't fetch a core file from a crash
```

- `core show` runs GDB in the container in batch mode (`-batch -ex 'info threads' -ex 'thread apply
  all bt'`), with the kept binary, and prints the result with a short header from `info.json`. No
  VM, no `pdebug`. [The GDB commands are tested through `qnx-mac debug --core`, 2.5 s; batch mode
  itself is untested.]
- `core debug <id>` is `qnx-mac debug --core <store>/<id>/core <store>/<id>/program/<name>`, plus
  `--file` for each kept library, so everything `debug` does (mounts, cleanup, MI and DAP) applies.
- `qnx-mac debug --core` keeps working as today, and gains the build-ID check of layer 2.
- An id may be abbreviated to any unique prefix, as git does.
- Exit statuses: 0, 1 for a bad id, 126 when the operation couldn't run (no container, a damaged
  core); `core debug` exits with GDB's status as `debug` does.

### JSON output

`run --json` gains one field, `core`, `null` when there is no core:

```json
{"ok": false, "exit_code": 139, "signal": "SIGSEGV", "signal_source": "core", "vm": "persistent",
 "run_seconds": 0.4, "output": "", "stdout": "", "stderr": "",
 "core": {"id": "threads-20261112-005243-1138705", "path": "/Users/you/.qnx-mac/cores/threads-20261112-005243-1138705/core",
          "bytes": 3346432, "pid": 1138705, "build_id": "c781107c11e2f3305763cf4a84a60acc",
          "skipped": null}}
```

`signal_source` is `"status"` when the signal is inferred from 128 + N, as today, and `"core"` when a
core file confirms it. `core.skipped` says why a core that was written wasn't kept (too large for the
console, `--no-core`, the store couldn't be written); `id` and `path` are then null.

`core list --json`: `{"cores": [{"id", "created", "program", "signal", "bytes", "vm"}], "bytes_total"}`.

`core show --json`:

```json
{"id": "threads-20261112-005243-1138705", "program": "/Users/you/project/threads",
 "signal": "SIGSEGV", "pid": 1138705, "args": ["crash"], "build_id_match": true,
 "faulting_thread": 1,
 "threads": [{"id": 1, "name": null, "frames": [
   {"level": 0, "function": "SignalKill", "file": ".../SignalKill.S", "line": 7, "address": "0x105d60c288"},
   {"level": 1, "function": "main", "file": "tests/debug/threads.cpp", "line": 49, "address": "0x514895d8a0"}]}],
 "warnings": []}
```

`show --json` runs `qnx-mac debug --interpreter mi2 --core ...` with `-thread-info` and
`-stack-list-frames` for each thread, and reads the replies with a small GDB/MI reader in Perl
(`libexec/qnx-mac/core-store.pl`), rather than scraping GDB's text, whose layout changes between
versions. MI's records are already what the MCP server's parser reads, so both agree.

### GDB in the terminal

```sh
qnx-mac run ./app            # crashes: "core file kept as app-20261112-...: qnx-mac core show app-2026"
qnx-mac core show app-2026   # where it crashed, every thread
qnx-mac core debug app-2026  # GDB, at the crash: bt, frame 1, print x, info locals
```

### VS Code

`qnx-mac editor --vscode` adds a second configuration to the `launch.json` it writes:

```jsonc
{
  "name": "QNX: open a core file",
  "type": "cppdbg",
  "request": "launch",
  "program": "${workspaceFolder}/${input:qnxProgram}",
  "miDebuggerPath": "<qnx-mac>/bin/qnx-gdb",
  "miDebuggerArgs": "--core \"${input:qnxCore}\" \"${workspaceFolder}/${input:qnxProgram}\"",
  "MIMode": "gdb",
  "targetArchitecture": "arm64",
  "customLaunchSetupCommands": [{"text": "-gdb-set confirm off"}],
  "cwd": "${workspaceFolder}"
}
```

with an input `qnxCore` that asks for a core id or file (`"type": "promptString"`, default the newest:
the description says to run `qnx-mac core list`). `qnx-gdb` resolves an id to the stored core and
binary itself, so the user types `app-2026` rather than a path. The editor opens stopped at the
crash, with the call stack, every thread, variables and watches; Continue and Step fail as GDB
refuses them for a core (`The program is not being run.`, [tested over MI]).

The extension's own `coreDumpPath` key isn't used, for the reason the existing configuration
explains in the README: its launch steps are replaced by `customLaunchSetupCommands`, since qnx-mac's
GDB is already set up when the extension connects.

### MCP tools

Following [docs/mcp.md](../mcp.md#tool-conventions):

- **`qnx_run`**: its result gains `core` and `signal_source`, as `run --json` does (an added field;
  `mcp/tests/golden/` updated). The description says: when `core` is set, call `qnx_core_show` with
  its id.
- **`qnx_core_list`** (read-only, idempotent): `qnx-mac core list --json`. Input: none. Output: as
  above, at most 100 entries.
- **`qnx_core_show`** (read-only, idempotent): `qnx-mac core show --json <id>`. Input: `id`,
  `max_frames` (1 to 200, default 50 per thread). Output: as above. Gives a model the crash in one
  call, without a debug session. A few seconds (one GDB in a container).
- **`qnx_debug_start`** with `mode: core` gains `core_id` (one of `qnx_core_list`'s ids) beside
  `core`, and opens the kept binary, so `program` is optional with `core_id`. The store is outside the
  roots, and the server reads it only through ids, so it needs no new path rule.
- **`qnx_core_delete`** (destructive, idempotent): `qnx-mac core rm <id>...`.
- `qnx_core_pull` isn't added: cores reach the store through `qnx_run`; a user can run `core pull`.

## Implementation

| Change | Where |
| --- | --- |
| Restart `dumper` with `-I -H` in both images' `post_start.custom`; add the options to the fingerprint | `bin/qnx-mac` (`vm_snippet`, the one-shot image) |
| Persistent runs: find, copy and remove the core; copy the program; write `info.json` | `libexec/qnx-mac/vm-run.pl`, `libexec/qnx-mac/RunResult.pm` (the `core` field) |
| One-shot runs: the console transfer in `.qnx-mac-run`; decoding in the watcher | `bin/qnx-mac`, `libexec/qnx-mac/watch-console.pl` |
| `cmd_core`: list, show, debug, pull, rm, export; retention | `bin/qnx-mac`, a helper `libexec/qnx-mac/core-store.pl` |
| The build-ID check in `debug --core` | `bin/qnx-mac` (`coreinfo -l` in the container; `qnx-readelf -n`) |
| `launch.json`'s second configuration; `qnx-gdb` resolving a core id | `bin/qnx-mac` (`vscode_launch`), `libexec/qnx-mac/qnx-gdb` |
| `qnx_core_list`, `qnx_core_show`, `qnx_core_delete`, `core_id` | `mcp/src/tools/core.rs`, `docs/mcp.md` |
| Usage text, README ("Crashes and core files"), SKILL.md (the `core` field, `core show`) | as AGENTS.md asks |

## Tests

- `tests/run-host.sh` with the fakes: a fake `ssh` that reports status 139 and serves a core file;
  `run` keeps it, prints the line, sets `core` and `signal_source`; `--no-core`; a status of 139
  with no core leaves `core` null and `signal_source` `status`; retention removes the oldest; the
  console format decoded by `watch-console.pl` from a canned console log, including a truncated
  transfer.
- `tests/debug-host.sh`: `debug --core` refuses a program whose build ID differs (with a fake
  `coreinfo` in the fake docker) and accepts it with `--force`; `qnx-gdb` resolves an id.
- `tests/debug-tests.sh` (real QNX): its "core files" section switches to `run` keeping the core (no
  more `ls -t`), then `core show --json` has `main` in thread 1's frames, `core debug` gives the
  backtrace, two crashes of one program at once give two cores, nothing is left in
  `/data/var/dumper`, and a one-shot run's crash gives a core too.
- `tests/cli.sh`: `core list`, `rm`, `export` and id prefixes on a store made by hand.
- MCP: `qnx_core_show` and `qnx_core_list` against goldens; `qnx_debug_start` with `core_id`.

Each new case is checked to fail with its part of the change removed, as AGENTS.md asks.

## Risks

- **Restarting `dumper`** relies on `slay` and the image's dumper options staying the same in later
  SDPs; a changed default would be lost. The snippet should read the running command line (`pidin
  -p dumper -f a`) and add `-I -H` to it rather than repeat it. [untested]
- **Large cores**: `-H` trades memory contents for disk; a program with a large heap crashes into a
  core without its heap. The console path is slow for big cores.
- **Privacy**: cores hold the process's memory. The store is mode 700 and outside projects; `core
  export` is explicit.
- **`coreinfo`'s license check**: only for cores that didn't come from `run`; failure degrades to a
  warning.
- **VS Code** wasn't run; the configuration follows the one already tested by the README's steps.

## Decisions for the owner

1. **Keep cores by default** on every crash (recommended), or only with `run --core`?
2. **One-shot runs over the console**: worth the seconds per crash (recommended, with the 16 MB cap),
   or persistent VM only?
3. **`-H 128M`**: no memory in cores of processes over 128 MB (recommended, `/data` is 257 MB), a
   larger VM data partition (`--data-size`), or no limit?
4. **Retention**: 20 cores and 1 GB?
5. **Build-ID mismatch**: an error unless `--force` (recommended), or a warning?

## Not verified

- VS Code opening a core through the new configuration (MI tested only).
- `dumper -H`, `-z` and `-n`: documented, not run.
- Restarting `dumper` from the image's snippet at boot (it was restarted from `vm shell`).
- GDB batch mode (`-batch`) through `qnx-mac debug`'s container.
- A core from a program that runs as a non-root user (it would go to that user's `~/cores`).

## As built

The owner took the recommended option for each decision ([README](README.md#decided)); retention is
20 cores and 1 GB. Where the implementation settled what the design left open, or differs from it:

- **The dumper's options** are read from the running dumper (`pidin -p dumper -F '%a %A'`, which shows
  `dumper -U 30:30 -d /data/var/dumper -M 1000 -D cores` in both images [tested]), and `-I` and
  `-H 128M` are added unless present (`-d /data/var/dumper` too). The script is a file copied into
  the image (`/system/etc/qnx-mac/dumper.sh`) rather than snippet lines, since snippets go through the
  C preprocessor; the persistent image runs it before `sshd`, the one-shot image before the program.
  `startup.sh` starts the image's dumper before `post_startup.sh` [tested].
- **Persistent runs** learn the program's pid from the remote command's last line
  (`<token> exit <status> <pid>`) and copy the core over a second SSH connection (`cat`), then remove
  it with a third once it is kept, so that a core the store couldn't take stays on QNX for `core pull`.
- **One-shot runs** start the program through `/bin/sh -c 'echo $$ >/tmp/.qnx-mac-pid && exec "$@"'`,
  which records the pid that names the core, by its full path, since an `--env PATH` is already in
  place. The script says `<token> ended <status>` as soon as the program ends, and the core follows
  as `<token> core <pid> <gzipped bytes>`, base64 lines and `<token> core-end`, or `<token>
  core-skipped <pid> <bytes> <no-core|too-large|gzip-failed>`. From `ended` on, the run's timeout no
  longer counts and the transfer has 120 seconds; a transfer cut short gives the program's status,
  with `core.skipped` saying why.
- **`info.json`** keeps the program's build ID, not the libraries'. The libraries are checked when a
  core is opened, by `coreinfo -l` in `qnx-mac debug --core`, which every `core show` and `core debug`
  goes through, at a second's cost.
- **`core show`** reads GDB/MI through `qnx-mac debug --interpreter mi2`, as designed; its text form
  is made from the same records (with `-stack-list-arguments` for the arguments), not from GDB's
  `bt`. Its JSON adds `ok`, `core`, `binary`, `qnx_command` and `more_frames` per thread; `core
  list --json` adds `ok`, `pid`, `has_binary`, `core`, `binary`, `files` and `store`.
- **Ids**: `latest` names the newest core (VS Code's prompt defaults to it). A core pulled from QNX
  that dumper named without a pid has an id without one. `core debug <id> [<program>]` and `core show`
  take a program for a pulled core, which has no kept binary, or in place of the kept one.
- **`qnx-gdb --core <id>`** opens the kept binary rather than the program the editor names, which
  is used only for a pulled core.
- **MCP**: `qnx_debug_start`'s `program` became optional (with `core_id`); the server resolves
  `core_id` through `core list --json`.

### After the review

- **The store's place** is a setting, `QNX_MAC_CORE_STORE` (default `$QNX_MAC_HOME/cores`), so that
  tests keep their crashes in a store of their own and check that the user's is unchanged.
- **One-shot transfers**: each base64 line starts with `:`, and any other line during a transfer is
  program output, so a child still writing, or a kernel message, no longer damages the core. The
  core's lines are taken out of `console.log` once the run is over, and both images' console logs
  are mode 600. A program can print the markers itself, since it can read the run's script (it runs
  as root); the watcher keeps what arrives only if it is an ELF core file (`ET_CORE`) of at most the
  announced and allowed size, at most 1 GB uncompressed, as a new entry in the store.
- **Retention**: going from the newest, the first entry past the count or the size is removed with
  every older one, so the oldest always go first.
- **Ids and paths**: an argument with a slash is a core file's path, anything else an id, even when
  a file of that name is in the current directory (`core show`, `qnx-gdb --core`); the MCP server
  refuses an id with a slash. Ids take at most the first 100 bytes of a program's name, and a pulled
  file's pid is a number below 2^31 (leading zeros dropped), or no pid.
- **Claims**: a run renames its core to `<core>.run`, and `core pull` each one it takes to
  `<core>.pull`, before copying it; whoever renames first has it, and the other leaves it alone
  (for a pull, a core taken since its listing isn't a failure). A core that can't be kept gets its
  name back. dumper holds the crashed process until the core is written, so the program's status
  comes back only once the file is whole [tested: a 106 MB core, the status after the last write].
- **A dumper that refuses `-I -H`** (a later SDP's, say): the image's own dumper starts again with
  its options, and the console says so; with none running, the console says crashes leave no cores.
- **Warnings**: `qnx-mac debug --core` (so `core show` and `core debug`) warns when the core has
  writable segments with nothing in the file, which dumper's `-H` leaves [tested: 89 such segments,
  140 MB, in the core of a 140 MB process]; `core show` warns when no frame has a source line, or the
  crashing thread's frames have no function names.
- **VS Code**: the core configuration sets `coreDumpPath` (to the program, which exists), which makes
  the C/C++ extension report the session stopped and ask for the stack; its custom setup commands
  mean it never loads that path itself. `tests/vscode-core.sh` drives the extension's adapter.
