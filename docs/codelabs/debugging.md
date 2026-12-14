# Debug a QNX program on your Mac

**About 60 minutes · Intermediate: you know C, and QNX is new to you**

## What you'll build

You start from `tally`, a small C program that adds up numbers with worker threads on QNX 8.0. It
has five bugs, planted on purpose. You find each one with the tool that QNX gives you for that kind of
bug, and fix it:

1. a crash, which you read from its core file;
2. a heap overrun and a leak that don't crash, which QNX's heap checker reports;
3. a wrong answer, which you track down in VS Code's debugger, with breakpoints, stepping,
   variables and threads;
4. a slowdown: four threads that take as long as one, which a kernel trace explains;
5. error paths that no test ever runs, which code coverage shows.

The program runs on QNX 8.0 in a virtual machine on your Mac. You build it on the Mac with
[qnx-mac](../../README.md).

## What you'll learn

- What happens on QNX when a process touches memory it doesn't own: the MMU fault, the `SIGSEGV`
  signal, and how QNX's `dumper` turns the dead process into a core file.
- How QNX's heap checker, `librcheck`, checks every call to `malloc`, `free` and `strcpy` in a running
  program, and finds blocks that nothing points to any more.
- How GDB debugs a program on a QNX target through `pdebug`, QNX's debug agent, and how to follow
  several threads at once.
- How the QNX kernel schedules threads: the states a thread goes through (`RUNNING`, `READY`, `MUTEX`,
  `NANOSLEEP`, `JOIN`, `REPLY`), and how the instrumented kernel records every change for a trace.
- How to see which lines of a QNX program its tests run.

## What you need

- A Mac with Apple Silicon, with qnx-mac installed and set up: follow the
  [Quick start](../../README.md#quick-start) up to `qnx-mac doctor`, which should show every line
  `ok`.
- [CMake](https://cmake.org) 3.24 or later: `brew install cmake`.
- For steps 5 and 6: [VS Code](https://code.visualstudio.com) with Microsoft's C/C++ extension
  (`ms-vscode.cpptools`), for its debugger. Without VS Code, follow step 7, which does the same with
  GDB in the terminal.
- For step 11: the network, once, so that qnx-mac can fetch the sources of the coverage runtime.

The commands in this codelab run in your terminal on the Mac, from the project's folder,
`~/tally`. Times and addresses in the output will differ on your Mac, and the output here writes
your home folder as `~`.

## 1. Create the project

`qnx-mac new` writes a CMake project that builds for QNX and runs its tests on QNX. Make one with the
`c` template, in your home folder:

```sh
cd ~
qnx-mac new c tally
cd tally
```

```text
qnx-mac: wrote tally/ from the c template (version 1): 11 files
qnx-mac: configured tally/build with cmake --preset qnx
qnx-mac: wrote .clangd and .vscode/ for clangd and VS Code
...
qnx-mac: next: cd tally && cmake --build --preset qnx && qnx-mac vm start && ctest --preset qnx
```

The template comes with an example library and its test. You don't need them: remove them.

```sh
rm -r include tests src/main.c README.md
```

You keep `CMakePresets.json` and `cmake/`, which tell CMake to build for QNX with qnx-mac's
compilers, and `.vscode/launch.json`, which you use in step 5. Now replace `CMakeLists.txt` with this:

```cmake
# tally: the program of qnx-mac's debugging codelab (docs/codelabs/debugging.md).
#
#   cmake --preset qnx            configure for QNX
#   cmake --build --preset qnx    build build/tally
#   ctest --preset qnx            run the tests on QNX, with qnx-mac run
cmake_minimum_required(VERSION 3.24)
project(tally LANGUAGES C)

if(NOT CMAKE_SYSTEM_NAME STREQUAL "QNX" OR NOT QNX_MAC_COMMAND)
  message(FATAL_ERROR "tally builds for QNX with qnx-mac: configure with cmake --preset qnx")
endif()

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
# gnu11 rather than c11: QNX's headers declare some POSIX and QNX functions only outside strict ISO C.
set(CMAKE_C_EXTENSIONS ON)
# -fno-builtin keeps every strcpy and memcpy a call, which QNX's heap checker can see.
add_compile_options(-Wall -Wextra -fno-builtin)

add_executable(tally src/tally.c)

# The tests run on QNX with qnx-mac run: about a second each with the persistent VM running.
enable_testing()
add_test(NAME tally_sum COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:tally> 1 2 3 4 5 6 7 8 9 10)
add_test(NAME tally_one COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:tally> 42)
set_tests_properties(tally_sum tally_one PROPERTIES TIMEOUT 360)
set_tests_properties(tally_sum PROPERTIES PASS_REGULAR_EXPRESSION "n=10 threads=4 total=55 ")
set_tests_properties(tally_one PROPERTIES PASS_REGULAR_EXPRESSION "n=1 threads=4 total=42 ")
```

Each test runs `tally` on QNX through `qnx-mac run` and passes when the output matches. The `qnx`
preset builds the `Debug` configuration, so the compiler adds `-g`: the debug information that lets
the debugger and the core file name your functions, lines and variables.

Then replace `src/tally.c` with the program. Read it through: it's short.

```c
// tally: adds up numbers with worker threads. Each worker takes a share of the
// numbers, measures each one (slow work: 50 ms a number), and adds what it
// measured to a total that every worker shares.
//
// Usage: tally number...
// TALLY_THREADS in the environment says how many workers to start.
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct job {
    pthread_t thread;
    char *name;          // the worker's thread name: worker-1, worker-2, ...
    const long *values;  // the first of this worker's numbers
    size_t count;        // how many numbers this worker takes
};

static pthread_mutex_t total_lock = PTHREAD_MUTEX_INITIALIZER;
static long total;  // shared by every worker, guarded by total_lock

// The slow part: a stand-in for reading a sensor, 50 ms a number.
static long measure(long value) {
    struct timespec wait = {0, 50 * 1000 * 1000};
    nanosleep(&wait, NULL);
    return value;
}

static void *worker(void *arg) {
    struct job *job = arg;
    pthread_setname_np(pthread_self(), job->name);
    for (size_t i = 0; i < job->count; i++) {
        pthread_mutex_lock(&total_lock);
        total += measure(job->values[i]);
        pthread_mutex_unlock(&total_lock);
    }
    return NULL;
}

static int parse(const char *text, long *value) {
    char *end;
    errno = 0;
    *value = strtol(text, &end, 10);
    return errno == 0 && end != text && *end == '\0';
}

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}

int main(int argc, char **argv) {
    int threads = atoi(getenv("TALLY_THREADS"));
    size_t n = argc - 1;
    long *values = malloc(n * sizeof *values);
    for (size_t i = 0; i < n; i++) {
        if (!parse(argv[i + 1], &values[i])) {
            fprintf(stderr, "tally: not a number: %s\n", argv[i + 1]);
            return 2;
        }
    }

    double start = now();
    struct job *jobs = calloc(threads, sizeof *jobs);
    size_t share = n / threads;
    for (int t = 0; t < threads; t++) {
        char name[16];
        snprintf(name, sizeof name, "worker-%d", t + 1);
        jobs[t].name = malloc(strlen(name));
        strcpy(jobs[t].name, name);
        jobs[t].values = values + t * share;
        jobs[t].count = share;
        pthread_create(&jobs[t].thread, NULL, worker, &jobs[t]);
    }
    for (int t = 0; t < threads; t++) pthread_join(jobs[t].thread, NULL);

    printf("tally: n=%zu threads=%d total=%ld time=%.2fs\n", n, threads, total, now() - start);
    free(jobs);
    free(values);
    return 0;
}
```

`main` splits the numbers between the workers. Each worker is a POSIX thread: on QNX a thread is what
the kernel schedules, and the threads of one process share its memory, so every worker can add to
`total`. The mutex `total_lock` makes sure that only one thread at a time changes it.
`pthread_setname_np` gives each thread a name, which the debugger and the trace show later.

If you'd rather not type, the same two files are in this repository, in
[`docs/codelabs/debugging/start/`](debugging/start/).

Configure the project again, since `CMakeLists.txt` changed, and build:

```sh
cmake --preset qnx
cmake --build --preset qnx
```

```text
-- Configuring done (0.0s)
-- Generating done (0.0s)
-- Build files have been written to: ~/tally/build
[ 50%] Building C object CMakeFiles/tally.dir/src/tally.c.o
[100%] Linking C executable tally
[100%] Built target tally
```

`build/tally` is a QNX program: an ELF binary for aarch64, linked against QNX's C library. It can't
run on macOS. It builds with no warning: none of its bugs is one the compiler catches.

## 2. Run it on QNX: a crash

Start the persistent VM: a QNX 8.0 virtual machine in QEMU that stays up, so that each run copies the
program in over SSH and starts in about a second.

```sh
qnx-mac vm start
```

```text
state: running
qemu process: 48394
ssh: root@127.0.0.1 port 54358
console log: ~/.qnx-mac/vm/persistent/console.log
serial ports: 7, 0 attached (qnx-mac vm serial list)
```

The first start also builds the VM's disk image, so it takes about 15 seconds; later starts take a
few. Now run `tally` there, with the numbers 1 to 10:

```sh
qnx-mac run build/tally 1 2 3 4 5 6 7 8 9 10
```

```text
qnx-mac: exit status 139 (SIGSEGV) after 0.5s
qnx-mac: core file kept as tally-20261214-000643-577565 (1.6 MB): qnx-mac core show tally-20261214-000643-577565
```

The program died before it printed anything. Exit status 139 is 128 + 11, and 11 is `SIGSEGV`, the
segmentation violation: the program read or wrote an address that isn't mapped in its memory.

Here is what happened inside QNX. Every QNX process has its own address space, which the CPU's MMU
(memory management unit) enforces. Nothing is mapped at the lowest addresses of a QNX process, so a
`NULL` pointer points at nothing. When the program read address 0, the MMU raised a fault, and
the kernel turned the fault into a `SIGSEGV` signal for the thread that caused it. The program has no
handler for `SIGSEGV`, so the signal killed the process.

A process killed by a signal like this one leaves a **core file**. On QNX it's written by
**`dumper`**, a system service that runs in the background and serves every process: whenever a
program ends abnormally, `dumper` writes a dump of its state to disk, named after the program. The
dump holds the process's memory and the registers of each of its threads. In qnx-mac's VM it goes to
`/data/var/dumper`. `qnx-mac run` copied that core back to your Mac, with a copy of the binary that
crashed, and gave it an id.

> **If it doesn't work:** if `qnx-mac vm start` fails, run `qnx-mac doctor` and fix what it reports. If
> the run ends with exit status 0 and prints a total, your `src/tally.c` isn't the starting code: copy it
> again from step 1.

## 3. Read the crash from its core file

`qnx-mac core show` opens the core with GDB, the debugger, and prints where each thread was when the
process died. `latest` names the newest core:

```sh
qnx-mac core show latest
```

```text
core tally-20261214-000643-577565: ~/tally/build/tally 1 2 3 4 5 6 7 8 9 10
  SIGSEGV, process 577565 on QNX, persistent VM, 2026-12-14 00:06:43, 1.6 MB
  binary: ~/.qnx-mac/cores/tally-20261214-000643-577565/program/tally

Thread 1 (the one that crashed):
  #0  0x0000002abc8f6510 _Stoint (nptr=0x0, endptr=0x0, endptr@entry=0x0, base=10, base@entry=10, flags=0, flags@entry=0) at /builds/workspace/QNXOS_805/build_aarch64/lib/c/ansi/xstoint.c:41
  #1  0x0000002abc924068 atoi (s=<optimized out>) at /builds/workspace/QNXOS_805/build_aarch64/lib/c/string/atoi.c:24
  #2  0x00000057bd52ad5c main (argc=11, argv=0x17ccb95b98) at ~/tally/src/tally.c:56
```

Read the frames from the top: frame `#0` is where the crash happened, and each frame below called the
one above it. Frames `#0` and `#1` are in QNX's C library (`libc.so`): `atoi` passed its string to
`_Stoint`, which read it. Its argument `nptr=0x0` is the `NULL` pointer. Frame `#2` is the first in
your own code, and that's where to look: `main`, line 56.

```c
    int threads = atoi(getenv("TALLY_THREADS"));
```

`getenv` returns `NULL` when a variable isn't set, and nothing sets `TALLY_THREADS`. Fix it: give the
program a default of 4 threads, and refuse a count that isn't a number above 0. Replace that line
with these:

```c
    const char *setting = getenv("TALLY_THREADS");
    int threads = setting ? atoi(setting) : 4;
    if (threads < 1) {
        fprintf(stderr, "tally: TALLY_THREADS must be a number above 0, not %s\n", setting);
        return 2;
    }
```

Build and run it again:

```sh
cmake --build --preset qnx
qnx-mac run build/tally 1 2 3 4 5 6 7 8 9 10
```

```text
[ 50%] Building C object CMakeFiles/tally.dir/src/tally.c.o
[100%] Linking C executable tally
[100%] Built target tally
tally: n=10 threads=4 total=36 time=0.42s
qnx-mac: exit status 0 after 0.8s
```

No crash. But the numbers 1 to 10 add up to 55, not 36: the program is still wrong.

## 4. Check the heap with librcheck

A wrong answer can come from memory corruption: a write past the end of one block can change the
data in the next. Rule that out first with QNX's heap checker, **librcheck**.

`librcheck.so` is a library that QNX ships as a replacement for the C library's memory allocator.
`qnx-mac run --memcheck` loads it into your program before the C library, with `LD_PRELOAD`, so its
`malloc`, `calloc`, `realloc` and `free` take the place of libc's. It records the size of every block
it hands out. It also checks the string and memory functions (`strcpy`, `memcpy`, `memset` and their
kin): each time the program calls one, librcheck checks that the bytes it writes fit in the block.
When the program exits, librcheck looks for **leaks**: blocks that are still allocated but that no
pointer in the program's memory reaches any more.

```sh
qnx-mac run --memcheck build/tally 1 2 3 4 5 6 7 8 9 10
```

```text
tally: n=10 threads=4 total=36 time=0.46s
qnx-mac: exit status 0 after 1.2s
qnx-mac: memcheck found 4 errors and 4 leaks (32 bytes)
  error: in strcpy: pointer points to heap but not to a user writable area (a 8-byte block from malloc)
    #0 main at ~/tally/src/tally.c:78
    #1 _start at /builds/workspace/QNXOS_805/build_aarch64/lib/c/startup/aarch64/crt1.S:80
  error: in strcpy: pointer points to heap but not to a user writable area (a 8-byte block from malloc)
    #0 main at ~/tally/src/tally.c:78
    #1 _start at /builds/workspace/QNXOS_805/build_aarch64/lib/c/startup/aarch64/crt1.S:80
  error: in strcpy: pointer points to heap but not to a user writable area (a 8-byte block from malloc)
    #0 main at ~/tally/src/tally.c:78
    #1 _start at /builds/workspace/QNXOS_805/build_aarch64/lib/c/startup/aarch64/crt1.S:80
  error: in strcpy: pointer points to heap but not to a user writable area (a 8-byte block from malloc)
    #0 main at ~/tally/src/tally.c:78
    #1 _start at /builds/workspace/QNXOS_805/build_aarch64/lib/c/startup/aarch64/crt1.S:80
  leak: 8 bytes from malloc (no stack: use --memcheck-stacks)
  leak: 8 bytes from malloc (no stack: use --memcheck-stacks)
  leak: 8 bytes from malloc (no stack: use --memcheck-stacks)
  leak: 8 bytes from malloc (no stack: use --memcheck-stacks)
```

Two bugs, neither of which crashed the program.

**The errors.** Line 78 is `strcpy(jobs[t].name, name);`, once for each worker. The name
`worker-1` has 8 characters, and line 77 allocates `strlen(name)`, 8 bytes. But `strcpy` also copies
the `'\0'` that ends the string: 9 bytes into an 8-byte block. The program didn't crash because the
allocator rounds blocks up, so the ninth byte landed in padding. With a longer name, it could
overwrite the next block.

**The leaks.** Four blocks of 8 bytes: the four names. To see where a leak was allocated, ask for
stacks:

```sh
qnx-mac run --memcheck --memcheck-stacks build/tally 1 2 3 4 5 6 7 8 9 10
```

```text
...
  leak: 8 bytes from malloc
    #0 main at ~/tally/src/tally.c:77
    #1 _start at /builds/workspace/QNXOS_805/build_aarch64/lib/c/startup/aarch64/crt1.S:80
...
```

Line 77 is the name's `malloc`. The names are never freed, and `free(jobs)` drops the only pointers
to them. Fix both. Make room for the `'\0'` on line 77:

```c
        jobs[t].name = malloc(strlen(name) + 1);
```

and free each name once its thread is done. Replace the `pthread_join` loop with this one:

```c
    for (int t = 0; t < threads; t++) {
        pthread_join(jobs[t].thread, NULL);
        free(jobs[t].name);
    }
```

Build and check again:

```sh
cmake --build --preset qnx
qnx-mac run --memcheck build/tally 1 2 3 4 5 6 7 8 9 10
```

```text
[ 50%] Building C object CMakeFiles/tally.dir/src/tally.c.o
[100%] Linking C executable tally
[100%] Built target tally
tally: n=10 threads=4 total=36 time=0.44s
qnx-mac: exit status 0 after 1.1s
qnx-mac: memcheck found no heap errors or leaks (librcheck checks the heap's calls and string and memory functions, not plain loads and stores, nor the stack or globals)
qnx-mac: hint: memcpy and memset of a constant size are inlined, out of librcheck's sight: build with -fno-builtin to check them
```

The heap is clean. The hint is general advice, and your `CMakeLists.txt` already builds with
`-fno-builtin`. As the first line says, librcheck checks calls, not every load and store: a plain
`p[8] = 'x'` past the end of a block goes unseen. But the total is still 36, so the wrong answer
comes from somewhere else.

## 5. Watch the workers in VS Code

Time for the debugger. On QNX, a debugger doesn't attach to your program directly: **`pdebug`**,
QNX's debug agent, runs on the target. It starts the program (or attaches to a running one), sets
breakpoints, stops threads and reads their registers and memory, and GDB on the host drives it over a
connection. qnx-mac starts `pdebug` in the VM over SSH and runs the SDP's GDB in a container on your
Mac; VS Code's C/C++ extension drives that GDB. `qnx-mac new` already wrote the configuration in
`.vscode/launch.json`.

1. Open the project in VS Code: **File > Open Folder** and choose `~/tally` (or run `code ~/tally`).
   Trust the folder, and install the extensions VS Code recommends: clangd, and Microsoft's C/C++.
2. The program needs its numbers. Open `.vscode/launch.json` and, in the configuration
   `QNX: debug a program`, add them to the end of `miDebuggerArgs`:

   ```jsonc
         "miDebuggerArgs": "\"${workspaceFolder}/${input:qnxProgram}\" 1 2 3 4 5 6 7 8 9 10",
   ```

   (VS Code's usual `args` key isn't used by this configuration: arguments go after the program here.)
3. Open `src/tally.c` and set a **breakpoint** on line 36, `total += measure(job->values[i]);`: click
   in the margin to the left of the line number. A red dot appears. The debugger stops every thread
   that reaches that line.
4. Open **Run and Debug** (⇧⌘D), choose **QNX: debug a program** at the top, and press **F5**. VS Code
   asks for the program, relative to the project. The default, `build/tally`, is right: press Enter.

The Debug Console shows GDB starting. It begins with a warning that `qnx-gdb` is not signed: it's
harmless (macOS wants signed debuggers for Mac programs, and this one debugs a program on QNX). After
a few seconds the program stops at line 36, in the thread `worker-1`.

Look at the **Variables** view. Under **Locals**, `i` is `0`, and `job` is a pointer to this worker's
`struct job`. Unfold `job`: its `name` is `"worker-1"` and its `count` is `2`. This worker takes two
numbers.

Now add a **Watch**: in the Watch view, click **+** and type `job->values[i]`. It shows `1`, the
number this worker is about to measure. The Watch view takes any C expression and works it out
again at every stop.

Press **F5** (Continue). The program runs until a thread reaches the breakpoint again, and stops
there. Each stop is one number, measured by whichever worker got the lock: the Call Stack view
highlights the thread that stopped, and the Watch view shows its number. The second stop is usually
`worker-2`, about to measure `3`.

Look at the **Call Stack** view. It lists the program's threads: `[1]`, the main thread, and the
workers, `worker-1 [2]` to `worker-4 [5]`. The number in brackets is the QNX thread id. Click the
thread `[1]` to see its stack. VS Code folds frames that have no source of yours: click **Show 2
More Stack Frames**. Innermost first, they are `ThreadJoin_r` and `pthread_join` in `libc.so.6`,
then `main` at line 84 of `src/tally.c`. The main thread is in `pthread_join`, waiting for
`worker-1` to end. `ThreadJoin_r` is a QNX **kernel call**: the thread asks the kernel to block it
until the other thread ends, so it uses no CPU while it waits.

Keep pressing **F5**, and note each stop's worker and number. After eight stops you have seen every
number the workers measure: `worker-1` measures 1 and 2, `worker-2` 3 and 4, `worker-3` 5 and 6,
`worker-4` 7 and 8. Each worker has a `count` of 2, so the four of them take the numbers 1 to 8.
Nobody takes 9 and 10.

Press **F5** once more. No thread reaches line 36 again, so the program runs to the end, and the
Debug Console shows its output:

```text
tally: n=10 threads=4 total=36 time=3.44s
```

The time is longer than in a plain run because the program stood still at each stop. Remove the
breakpoint (click the red dot).

> **If it doesn't work:** if VS Code says "Unable to start debugging" and the Debug Console shows
> `qnx-mac: no persistent VM is running; start one with: qnx-mac vm start`, the VM stopped: run
> `qnx-mac vm start` and press F5 again. If the program runs to the end without stopping, check that the red dot
> is on line 36 of `src/tally.c` and that you built after your last edit.

## 6. Step through the split in VS Code

The workers take two numbers each because that's what `main` gives them. Find out why.

1. Set a breakpoint on line 73, `size_t share = n / threads;`.
2. Press **F5** and press Enter for `build/tally`. The program stops in `main`, at line 73, before
   that line runs.

The Variables view shows `n = 10` and `threads = 4`. `share` holds garbage, since line 73 hasn't
run yet. Press **F10** (Step Over): the line runs, and the program stops at line 74. Hover over
`share`, or add it to the Watch view: `share = 2`. Add one more Watch, `n % threads`: it's `2`.

There's the bug: 10 numbers in 4 shares of `n / threads` is 2 each, and the 2 numbers left over, `n %
threads`, go to nobody. Stop the program with **Shift+F5** (or the red square): VS Code ends it on
QNX, and the session ends.

## 7. The same from the command line

`qnx-mac debug` gives you the same GDB in your terminal, without VS Code. It copies the program to
QNX, starts it under `pdebug`, and stops it at the start of `main`, at a `(gdb)` prompt. This session
does what steps 5 and 6 did, in one run:

```sh
qnx-mac debug build/tally 1 2 3 4 5 6 7 8 9 10
```

Then type the commands after each `(gdb)` prompt, one at a time: `break 73`, `break 36`, `continue`,
`print n`, `print threads`, `next`, `print share`, `print n % threads`, `continue`, `print *job`,
`print job->values[i]`, `continue`, `print job->values[i]`, `info threads`, `thread 1`, `bt`,
`delete` (and `y` to confirm), `continue`, and `quit`. Here is the whole session:

```text
qnx-mac: copying the program to QNX
qnx-mac: starting GDB in the container
Reading symbols from ~/tally/build/tally...
Remote target is little-endian
Temporary breakpoint 1 at 0xd8c: file ~/tally/src/tally.c, line 56.
Remote: /tmp/qnx-mac-498a4d753acbc586/tally
[New pid 2322461 tid 1]

Temporary breakpoint 1, main (argc=11, argv=0x81c88) at ~/tally/src/tally.c:56
56	    const char *setting = getenv("TALLY_THREADS");
(gdb) break 73
Breakpoint 2 at 0x100c0ec4: file ~/tally/src/tally.c, line 73.
(gdb) break 36
Breakpoint 3 at 0x100c124c: file ~/tally/src/tally.c, line 36.
(gdb) continue
Continuing.

Breakpoint 2, main (argc=11, argv=0x81c88) at ~/tally/src/tally.c:73
73	    size_t share = n / threads;
(gdb) print n
$1 = 10
(gdb) print threads
$2 = 4
(gdb) next
74	    for (int t = 0; t < threads; t++) {
(gdb) print share
$3 = 2
(gdb) print n % threads
$4 = 2
(gdb) continue
Continuing.
[New pid 2322461 tid 2]
[New pid 2322461 tid 3]
[Switching to pid 2322461 tid 2]

Thread 2 "worker-1" hit Breakpoint 3, worker (
    arg=0x780ad1d0 <__main_arena+1120>) at ~/tally/src/tally.c:36
36	        total += measure(job->values[i]);
(gdb) print *job
$5 = {thread = 2, name = 0x780ad260 <__main_arena+1264> "worker-1", 
  values = 0x780ad170 <__main_arena+1024>, count = 2}
(gdb) print job->values[i]
$6 = 1
(gdb) continue
Continuing.
warning: Thread pid 2322461 tid 3 already exists!
[New pid 2322461 tid 4]
[New pid 2322461 tid 5]
[Switching to pid 2322461 tid 3]

Thread 3 "worker-2" hit Breakpoint 3, worker (
    arg=0x780ad1f0 <__main_arena+1152>) at ~/tally/src/tally.c:36
36	        total += measure(job->values[i]);
(gdb) print job->values[i]
$7 = 3
(gdb) info threads
  Id   Target Id                              Frame 
  1    pid 2322461 tid 1 (JOIN)               ThreadJoin_r ()
    at /builds/workspace/QNXOS_805/build_aarch64/lib/c/kercalls/aarch64/ThreadJoin_r.S:7
  2    pid 2322461 tid 2 "worker-1" (MUTEX)   SyncMutexLock_r ()
    at /builds/workspace/QNXOS_805/build_aarch64/lib/c/kercalls/aarch64/SyncMutexLock_r.S:7
* 3    pid 2322461 tid 3 "worker-2" (STOPPED) worker (
    arg=0x780ad1f0 <__main_arena+1152>) at ~/tally/src/tally.c:36
  4    pid 2322461 tid 4 "worker-3" (MUTEX)   SyncMutexLock_r ()
    at /builds/workspace/QNXOS_805/build_aarch64/lib/c/kercalls/aarch64/SyncMutexLock_r.S:7
  5    pid 2322461 tid 5 "worker-4" (MUTEX)   SyncMutexLock_r ()
    at /builds/workspace/QNXOS_805/build_aarch64/lib/c/kercalls/aarch64/SyncMutexLock_r.S:7
(gdb) thread 1
[Switching to thread 1 (pid 2322461 tid 1)]
#0  ThreadJoin_r ()
    at /builds/workspace/QNXOS_805/build_aarch64/lib/c/kercalls/aarch64/ThreadJoin_r.S:7
warning: 7	/builds/workspace/QNXOS_805/build_aarch64/lib/c/kercalls/aarch64/ThreadJoin_r.S: No such file or directory
(gdb) bt
#0  ThreadJoin_r ()
    at /builds/workspace/QNXOS_805/build_aarch64/lib/c/kercalls/aarch64/ThreadJoin_r.S:7
#1  0x00000000780353a4 in pthread_join (thread=2, value_ptr=0x0)
    at /builds/workspace/QNXOS_805/build_aarch64/lib/c/1c/pthread_join.c:28
#2  0x00000000100c0ff0 in main (argc=11, argv=0x81c88) at ~/tally/src/tally.c:84
(gdb) delete
Delete all breakpoints? (y or n) y
(gdb) continue
Continuing.
tally: n=10 threads=4 total=36 time=1.14s
[Inferior 1 (pid 2322461) exited normally]
No inferior.
(gdb) quit
```

What the commands do:

- `break 73` sets a breakpoint at line 73 of the current file; `delete` removes every breakpoint.
- `continue` runs the program until a thread reaches a breakpoint. `next` runs one line and stops at
  the next.
- `print` shows any C expression: a variable, a structure (`*job`), a calculation (`n % threads`).
- `info threads` lists the threads with their QNX state in brackets. The main thread is in `JOIN`,
  waiting in `pthread_join`. The other workers are in `MUTEX`, blocked in the
  `SyncMutexLock_r` kernel call: they wait for the lock, which `worker-2` holds. (`worker-1` has
  already measured its first number. A worker that hasn't started yet shows `STOPPED` in
  `__thread_entry` instead.) `worker-2` hit the breakpoint, so GDB shows it `STOPPED`.
- `thread 1` switches to the main thread, and `bt` (backtrace) shows its stack: `main` called
  `pthread_join` at line 84, and `pthread_join` made the `ThreadJoin_r` kernel call.

GDB prints a `warning: ... No such file or directory` line for frames in QNX's C library: its source
files aren't on your Mac, so GDB can show the function and line but not the text. The warning
`Thread ... already exists!` is GDB's too, and harmless: GDB on QNX learns of a new thread late.

## 8. Fix the split

Give the left-over numbers to the first workers, one each, so that every number is taken. Change line
73 to keep track of where the next share starts:

```c
    size_t share = n / threads, first = 0;
```

and, in the loop, replace the two lines that set `values` and `count` with these:

```c
        // The first n % threads workers take one number more, so that every number is taken.
        jobs[t].values = values + first;
        jobs[t].count = (size_t)t < n % threads ? share + 1 : share;
        first += jobs[t].count;
```

With 10 numbers, the workers now take 3, 3, 2 and 2. Build and run:

```sh
cmake --build --preset qnx
qnx-mac run build/tally 1 2 3 4 5 6 7 8 9 10
```

```text
[ 50%] Building C object CMakeFiles/tally.dir/src/tally.c.o
[100%] Linking C executable tally
[100%] Built target tally
tally: n=10 threads=4 total=55 time=0.54s
qnx-mac: exit status 0 after 0.9s
```

55. The answer is right.

## 9. Why four threads are no faster: a kernel trace

Look at the time: 0.54 s. Each number takes 50 ms to measure, and the busiest worker measures 3
numbers, so four workers should be done in about 150 ms. Half a second is 10 × 50 ms: the workers
measure one number at a time, as if there were one thread. Which thread waits, and for whom?

A **kernel trace** answers that. QNX's instrumented kernel records an event each time something
happens in the system: a thread changes state, a kernel call is made, a message is sent, an interrupt
comes in. `tracelogger` saves these events to a file while your program runs. `qnx-mac trace` runs
your program in the VM under `tracelogger`, decodes the events with the SDP's `traceprinter`, and
converts them into a file that [Perfetto](https://ui.perfetto.dev), a trace viewer in your browser,
opens.

```sh
qnx-mac trace build/tally 1 2 3 4 5 6 7 8 9 10
```

```text
qnx-mac: recording a trace of tally
tally: n=10 threads=4 total=55 time=0.53s
qnx-mac: decoding the trace (990 KB)
qnx-mac: converting the trace
qnx-mac: exit status 0 after 1.3s
qnx-mac: trace of 25765 events (1.0s, 2 CPUs) in tally-trace.json: open it in https://ui.perfetto.dev
qnx-mac: QEMU emulates the CPU: the trace shows order and priorities, not real-time durations
```

Open [ui.perfetto.dev](https://ui.perfetto.dev) in your browser, choose **Open trace file** in the menu
on the left, and pick `~/tally/tally-trace.json`. The file is read in your browser, not uploaded.
Each process is a group of tracks; expand **tally**. It has one track per thread: the main thread and
`worker-1` to `worker-4`, named by `pthread_setname_np`. Press **W** to zoom in on the half second the
workers run (**S** zooms out, **A** and **D** move left and right).

Each slice on a thread's track is a stretch of time in one **thread state**, named with the state and
the thread's priority (`10` is the default):

| State | The thread is... |
| --- | --- |
| `RUNNING` | running on a CPU |
| `READY` | able to run, but waiting for a CPU |
| `NANOSLEEP` | sleeping in `nanosleep`: here, in `measure` |
| `MUTEX` | blocked on a mutex that another thread holds |
| `JOIN` | blocked in `pthread_join`, waiting for a thread to end |
| `REPLY` | waiting for the reply to a message it sent to another process: `printf`, for one, sends your output as a QNX message to the process that serves the program's standard output |

You'll see a staircase. At any moment one worker is in `NANOSLEEP` while the others are in `MUTEX`.
When the sleeper wakes, it runs for a moment, then drops into `MUTEX`, and another worker goes to
sleep. The main thread is in `JOIN` the whole time. Click a slice to see its details: its `priority`
and the `cpu` that logged it.

That's the bug: `worker` takes `total_lock` before it calls `measure`, so it holds the lock all
through the 50 ms sleep, and every other worker blocks on the lock. The lock that protects one
addition serializes the slow work. On QNX, `pthread_mutex_lock` doesn't involve the kernel while
the mutex is free; when it's taken, the thread makes a kernel call that blocks it in the `MUTEX`
state until the owner unlocks it. That kernel call is what the trace recorded.

`qnx-mac trace --json` gives the same facts as numbers: the seconds each thread spent in each state.
In this run, `worker-1` spent 0.33 s in `MUTEX` and only 0.16 s in `NANOSLEEP`, doing its own work.

QEMU emulates the CPU, so durations in a trace from the VM aren't those of real hardware. The order of
events, the states and who waits for whom are real: that's what this question needs.

> **If it doesn't work:** `tracelogger is already running` means another trace is being recorded in the
> VM: wait and try again. If Perfetto shows no `tally` group, check that you opened
> `tally-trace.json` from the project's folder.

## 10. Fix the lock

Measure without the lock, add the worker's numbers up in a local variable, and take the lock once,
for the one line that changes `total`. Replace the `for` loop in `worker` with these lines:

```c
    long sum = 0;
    for (size_t i = 0; i < job->count; i++) sum += measure(job->values[i]);
    // Only the update of the shared total needs the lock.
    pthread_mutex_lock(&total_lock);
    total += sum;
    pthread_mutex_unlock(&total_lock);
```

`sum` is a local variable, on each thread's own stack, so the threads don't share it and it needs no
lock. Build, and trace again:

```sh
cmake --build --preset qnx
qnx-mac trace build/tally 1 2 3 4 5 6 7 8 9 10
```

```text
[ 50%] Building C object CMakeFiles/tally.dir/src/tally.c.o
[100%] Linking C executable tally
[100%] Built target tally
qnx-mac: recording a trace of tally
tally: n=10 threads=4 total=55 time=0.17s
qnx-mac: decoding the trace (882 KB)
qnx-mac: converting the trace
qnx-mac: exit status 0 after 1.2s
qnx-mac: trace of 22680 events (0.7s, 2 CPUs) in tally-trace.json: open it in https://ui.perfetto.dev
qnx-mac: QEMU emulates the CPU: the trace shows order and priorities, not real-time durations
```

0.17 s instead of 0.54 s. Open the new `tally-trace.json` in Perfetto: the four workers now sleep in
`NANOSLEEP` side by side, `worker-1` and `worker-2` for three numbers and the other two for two. A
worker may still wait on the lock for a few microseconds, when two of them finish at the same moment:
that's what a lock is for.

## 11. Which code do the tests never run?

The program works. Do its tests cover it? Run them first:

```sh
ctest --preset qnx
```

```text
Test project ~/tally/build
    Start 1: tally_sum
1/2 Test #1: tally_sum ........................   Passed    1.41 sec
    Start 2: tally_one
2/2 Test #2: tally_one ........................   Passed    1.72 sec

100% tests passed out of 2

Total Test time (real) =   3.13 sec
```

Both pass. To see which lines they run, build with **code coverage**: Clang adds a counter to each
piece of your code, and a small runtime, built for QNX, writes the counts to a profile file when the
program exits. The `qnx-coverage` preset builds that way, into `build-coverage/`, and its tests bring
each run's profile back from QNX:

```sh
cmake --preset qnx-coverage
cmake --build --preset qnx-coverage
ctest --preset qnx-coverage
```

```text
-- The C compiler identification is Clang 23.1.7
-- Detecting C compiler ABI info
-- Detecting C compiler ABI info - done
-- Check for working C compiler: /opt/homebrew/opt/qnx-mac/bin/qnx-clang - skipped
-- Detecting C compile features
-- Detecting C compile features - done
-- Configuring done (12.0s)
-- Generating done (0.0s)
CMake Warning (unused-cli):
  Manually-specified variables were not used by the project:

    CMAKE_CXX_FLAGS


-- Build files have been written to: ~/tally/build-coverage
[ 50%] Building C object CMakeFiles/tally.dir/src/tally.c.o
[100%] Linking C executable tally
[100%] Built target tally
Test project ~/tally/build-coverage
    Start 1: tally_sum
1/2 Test #1: tally_sum ........................   Passed    5.03 sec
    Start 2: tally_one
2/2 Test #2: tally_one ........................   Passed    4.41 sec

100% tests passed out of 2

Total Test time (real) =   9.45 sec
```

The first configure takes a few seconds more: its first link with coverage builds the runtime for
QNX, after fetching the runtime's sources from GitHub, once. The warning about `CMAKE_CXX_FLAGS` is
harmless: the preset sets coverage flags for C++ too, and this project has no C++. Now ask which
lines never ran:

```sh
qnx-mac coverage report --uncovered build-coverage/coverage
```

```text
~/tally/src/tally.c:60-62
~/tally/src/tally.c:67-69
```

Lines 60 to 62 are the check of `TALLY_THREADS` that you added in step 3. Lines 67 to 69 print `not
a number`. The tests only ever give good input, so neither error path has ever run, on QNX or
anywhere. Add two tests that reach them, at the end of `CMakeLists.txt`:

```cmake
# The error paths: a number that isn't one, and a thread count that isn't one.
add_test(NAME tally_not_a_number COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 $<TARGET_FILE:tally> 1 2x 3)
add_test(NAME tally_no_threads COMMAND "${QNX_MAC_COMMAND}" run --timeout 300 --env TALLY_THREADS=0 $<TARGET_FILE:tally> 1 2 3)
set_tests_properties(tally_not_a_number tally_no_threads PROPERTIES TIMEOUT 360)
set_tests_properties(tally_not_a_number PROPERTIES PASS_REGULAR_EXPRESSION "tally: not a number: 2x\n")
set_tests_properties(tally_no_threads PROPERTIES PASS_REGULAR_EXPRESSION "TALLY_THREADS must be a number above 0, not 0\n")
```

`--env` sets a variable for the program on QNX. With `PASS_REGULAR_EXPRESSION`, CTest checks the
output and ignores the exit status, so a test can expect the program to fail. Build, test and report
again:

```sh
cmake --build --preset qnx-coverage
ctest --preset qnx-coverage
qnx-mac coverage report build-coverage/coverage
```

```text
-- Configuring done (0.0s)
-- Generating done (0.0s)
-- Build files have been written to: ~/tally/build-coverage
[100%] Built target tally
Test project ~/tally/build-coverage
    Start 1: tally_sum
1/4 Test #1: tally_sum ........................   Passed    6.71 sec
    Start 2: tally_one
2/4 Test #2: tally_one ........................   Passed    7.90 sec
    Start 3: tally_not_a_number
3/4 Test #3: tally_not_a_number ...............   Passed    6.24 sec
    Start 4: tally_no_threads
4/4 Test #4: tally_no_threads .................   Passed    8.97 sec

100% tests passed out of 4

Total Test time (real) =  29.83 sec
Filename                         Regions    Missed Regions     Cover   Functions  Missed Functions  Executed       Lines      Missed Lines     Cover    Branches   Missed Branches     Cover
---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
~/tally/src/tally.c                   46                 0   100.00%           5                 0   100.00%          60                 0   100.00%          22                 2    90.91%
---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
TOTAL                                 46                 0   100.00%           5                 0   100.00%          60                 0   100.00%          22                 2    90.91%
```

The tests run on QNX more slowly with coverage, since each brings its profile back. Every line runs
now, and `qnx-mac coverage report --uncovered build-coverage/coverage` prints nothing. The report also
counts **branches**, each way a condition can go (in an `if`, a `?:`, or each side of a `&&`): 2 of
the 22 never ran. To find them, write the report as web pages, with each line's count, and open it:

```sh
qnx-mac coverage report --format html build-coverage/coverage
open build-coverage/coverage/html/index.html
```

```text
qnx-mac: the report is in ~/tally/build-coverage/coverage/html/index.html
```

Click `src/tally.c`. Each line shows how many times it ran, and a line with a condition shows each
branch's count under it. Line 47, in `parse`, holds the two that never ran: `errno == 0` was never
false, since no test gives a number too large for a `long`, and `end != text` was never false, since
every argument the tests give starts with a digit. A test that runs `tally abc` would take the
second; add it the same way if you like.

## 12. What you built

You took a threaded QNX program from a crash to a fast, correct, tested one, and used a different
QNX tool for each kind of bug:

| Bug | Tool | What QNX did |
| --- | --- | --- |
| `atoi(NULL)` | the core file, `qnx-mac core show` | the MMU fault became `SIGSEGV`; `dumper` wrote the core |
| an overrun and four leaks | librcheck, `qnx-mac run --memcheck` | the heap checker, preloaded, checked every `strcpy` and found unreachable blocks |
| the lost numbers | GDB, in VS Code or `qnx-mac debug` | `pdebug` stopped the threads at a breakpoint and read their variables |
| four threads, one at a time | a kernel trace, `qnx-mac trace` and Perfetto | the instrumented kernel recorded each thread's `MUTEX` and `NANOSLEEP` |
| untested error paths | code coverage, `ctest --preset qnx-coverage` and `qnx-mac coverage report` | the profile runtime wrote each run's counts on QNX |

Your finished code is the same as [`docs/codelabs/debugging/`](debugging/) in this repository. When
you're done, stop the VM:

```sh
qnx-mac vm stop
```

## Next steps

- The README's sections on [debugging](../../README.md#debugging),
  [debugging from an editor](../../README.md#debugging-from-an-editor),
  [crashes and core files](../../README.md#crashes-and-core-files),
  [memory errors](../../README.md#finding-memory-errors), [tracing](../../README.md#tracing) and
  [code coverage](../../README.md#code-coverage) cover every option of these commands.
- Try `qnx-mac run --memcheck=abort`: it stops the program at the first heap error, with a core file
  that `qnx-mac core show` reads.
- Add your own events to a trace with `trace_logf()` from `<sys/trace.h>`: they show up in Perfetto
  at the moment the program logged them.
- QNX's own documentation for QNX 8.0 goes deeper:
  [Threads and processes](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.sys_arch/topic/kernel_THREADSANDPRO.html)
  in the System Architecture guide (thread states and scheduling),
  [Heap analysis](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.prog/topic/hat.html)
  in the Programmer's Guide (librcheck), the
  [System Analysis Toolkit](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.sat/topic/about.html)
  (kernel traces), and the reference pages of
  [`dumper`](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.utilities/topic/d/dumper.html),
  [`pdebug`](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.utilities/topic/p/pdebug.html) and
  [`tracelogger`](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.utilities/topic/t/tracelogger.html).
- The [other codelabs](README.md) teach [QNX message passing](message-passing.md),
  [resource managers](resource-manager.md), [Rust on QNX](rust.md) and
  [developing with an AI coding agent](ai-agents.md).
