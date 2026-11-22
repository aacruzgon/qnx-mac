# Debugging and core files

To debug a program on QNX, the persistent VM must be running (`qnx-mac vm start`):

```sh
qnx-mac debug <program> [args...]           # stops at main; a GDB prompt on standard input
qnx-mac debug --attach <pid> <program>      # a running process, left running afterwards
qnx-mac debug --core <file> <program>       # a core file on the Mac, or on QNX (/data/var/dumper/...)
qnx-mac core debug <id>                     # a core that run kept, with the binary that crashed; no VM
qnx-mac debug --interpreter mi2 <program>   # MI on stdin and stdout, for a program that drives GDB
```

Build with `-g -O0`. GDB reads commands from standard input, so a script can feed it: pipe in `break
main.cpp:10`, `continue`, `bt`, `info locals`, then `quit`, and read the replies. Always give it a
time limit (your tool's timeout, or `perl -e 'alarm 120; exec @ARGV' qnx-mac debug ...`): while the
program runs GDB reads nothing, not even the end of its input, so a program that never reaches a
breakpoint keeps the session open. The session leaves nothing behind when the limit kills it. `--file <file>`
installs a library next to the program, as `qnx-mac run` does, and finds its symbols. Arguments
reach the program as with `qnx-mac run`, except an empty one or one that starts with `<`, `>` or
`2>`, and any control character such as a newline: those are refused with 126. With no VM
running it exits 126 naming `qnx-mac vm start`: start one, don't work around it. The exit status is
GDB's; 126 means the session couldn't start.

If GDB itself crashes (the SDP's GDB 14.2 sometimes fails an internal check, `internal-error:
finish_step_over` or `resume_1`, while threads step, and soon after any conditional breakpoint on a
function that several threads run in a loop), `qnx-mac debug` ends the session itself and exits with
128 plus the signal's number: 134 (`SIGABRT`) or 139 (`SIGSEGV`). It says `qnx-mac: GDB crashed
(signal N, SIG…)` on standard error and, with `--interpreter mi2`, also as a `~` console record on
standard output. The fault is GDB's, not the program's or qnx-mac's: start the session again. In the
MCP server the session ends with `ended.reason` `gdb_exited` and that `exit_status`.

In a program with several threads, if `continue` or
`next` prints `PC register is not available` and returns to the prompt, GDB lost a thread that had
just ended (a GDB and `pdebug` fault), and a line starting `qnx-mac:` follows that names a thread
that is alive: send `thread <that number>`, then `continue` (or the step again). If the line says no
thread is left, end the session. With `--interpreter mi2`, qnx-mac does that itself, and names threads
`Thread T` (the QNX thread id) in `target-id`. If a thread stops with `SIGTRAP` at a breakpoint you
had deleted (or where a `finish` or `next` would have ended) and a `qnx-mac:` line says GDB had
already removed that breakpoint, two threads trapped at once and QNX reported the second late:
send `continue`. With `--interpreter mi2` qnx-mac resumes the program itself. Everything the session started on QNX and in the
container goes away when it ends, and the VM stays up; don't run `qnx-mac vm stop` during a session.
A session debugs a copy of the program made as it started (the copy that runs on QNX), so after a
rebuild, end the session and start a new one. Every session copies the program, `--file` files and a
core on the Mac (with `--attach` and `--core` too) into its own directory under `QNX_MAC_HOME`, for
as long as it lasts: free clones when they are on the same APFS volume as `QNX_MAC_HOME`, full copies
from another disk. A source file that can't be read is left out with a warning. Run `qnx-mac debug`
from the project's directory: GDB's container mounts, read-only, the deepest folder of it that holds
the sources and the program's directory's parent (a path such as `../common/util.h` included; never
above the current directory or the program's, never the home directory or a folder above it, a
whole disk, `/Users` (also with your home directory elsewhere), `/Users/Shared`, `/private` or
`$TMPDIR`, under any name), rather than each source's own directory, which a
rebuild can replace; a program at a project's top (`.git`, `CMakeLists.txt`, `Cargo.toml`, not a
`Makefile`) doesn't widen it to the folder above. Sources reached through a symbolic link to a folder
outside the project (`vendor -> ../vendorlib`) have the folder that holds them mounted, or a lone one
its own copy; a source in a dot-folder or `~/Library` never is. If the first session after a rebuild that removed the program's directory says
`<program>: No such file or directory`, start another one.
A program the session started ends with it: with `--interpreter mi2`, `-gdb-exit` or the end of
input kills a program that `-exec-run` (or `run`, `start`, `starti`) started (`[Inferior 1 (pid N)
killed]`), and leaves a process attached with `--attach`, `-target-attach` or `attach` running; in a terminal, `quit` alone detaches from it and the
session's teardown kills it a moment later, so send `kill` before `quit` to end it under GDB.
`--attach` leaves the process running. With `--interpreter mi2`, `-thread-info` while the program
runs gets an answer at once, listing its threads with `state="running"` and no frames (GDB itself
can't answer until the program stops); interrupt it (`-exec-interrupt`) for frames. Thread lists
leave out a thread that has ended; when QNX gives its id to a new thread, which GDB takes for the old
one, a `=thread-created` record names that thread again.

## Crashes: core files

A program killed by `SIGSEGV`, `SIGABRT`, `SIGBUS`, `SIGFPE`, `SIGILL` and the like leaves a core
file, which `run` keeps on the Mac with a copy of the binary that crashed, in a one-shot run too
(a few seconds more, over QNX's console). `core.id` in the result names it. Then:

```sh
qnx-mac core show --json <id>      # the signal, the thread that crashed, every thread's frames; no VM
qnx-mac core debug <id>            # GDB at the crash, on standard input: bt, frame 1, info locals, quit
qnx-mac core list --json           # the kept cores, newest first
```

Start with `core show`: in `threads`, the thread whose `id` is `faulting_thread` crashed, and its
frames give `function`, `file` and `line`, innermost first; the first frame in your own code is
usually where to look. An id can be shortened to a unique start, or be `latest`. `core debug` takes
GDB commands as `qnx-mac debug` does, with a time limit; nothing can be resumed in a core. The 20
newest cores are kept; `qnx-mac core rm <id>` removes one. Don't open a core with a rebuilt program:
`qnx-mac debug --core <file> <program>` refuses a program whose build ID isn't the one that crashed
(exit 126) unless `--force`, since the backtrace would be wrong. A core holds the program's memory:
don't copy it into the project. Only the program's own core is kept: a crashed child process's core
stays in `/data/var/dumper` on QNX, and `qnx-mac core pull --json` keeps it (persistent VM only).
`core show` warns when the backtrace can't help (no `-g`, a stripped binary) or the core has no heap
(a process over 128 MB).
