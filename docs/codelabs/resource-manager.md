# A QNX resource manager: your own /dev/memo

About 50 minutes · Introductory: you know C, and QNX is new to you

On QNX, a driver is an ordinary program. It takes over a path, such as `/dev/ser1`, and the
`open()`, `read()` and `write()` calls of other programs on that path arrive at it as messages. Such
a program is a **resource manager**. In this codelab you write one that serves a device of your own,
`/dev/memo`, and use it from QNX's shell with `echo` and `cat`, and from a C program.

## What you'll build

`memo`: a resource manager that serves `/dev/memo`. Whatever a program writes to the device becomes
the memo; whatever reads the device gets the last memo written:

```sh
echo "buy milk" > /dev/memo
cat /dev/memo          # buy milk
```

You also write `memo_client`, an ordinary C program that uses the device with `open()`, `write()`
and `read()`, and a test that `ctest` runs on QNX.

## What you'll learn

- What a resource manager is: a process that the **path manager** sends file-system messages to.
- How `resmgr_attach()` takes over a path, and how the **dispatch layer** receives each message
  and calls your handler for it.
- What the **iofunc** layer's default handlers do for you (`open()`, `close()`, `stat()`,
  permissions), and how to write your own `read()` and `write()` handlers.
- What the **attributes** structure and the **open control block** (OCB) hold, and why each
  `open()` has its own offset.
- Why attaching a path needs root, and what an ordinary user sees.

## What you need

- A Mac with Apple Silicon and qnx-mac installed and set up: follow the
  [Quick start](../../README.md#quick-start) in the README, up to `qnx-mac doctor` showing every line
  `ok`.
- CMake 3.24 or later: `brew install cmake`.
- Two terminal windows.
- A text editor.

The [message-passing codelab](message-passing.md) explains `MsgSend()`, `MsgReceive()` and
`MsgReply()`, which a resource manager uses under the hood. It helps to have done it first, but you
don't need to. The finished code of this codelab is in [resource-manager/](resource-manager/).

## 1. Create the project

`qnx-mac new` writes a CMake project that builds for QNX. You keep its build set-up and replace its
sample code with your own. In your first terminal:

```sh
cd ~
qnx-mac new c memo
```

```text
qnx-mac: wrote memo/ from the c template (version 1): 11 files
qnx-mac: configured memo/build with cmake --preset qnx
qnx-mac: wrote .clangd and .vscode/ for clangd and VS Code
qnx-mac: wrote ~/.qnx-mac/qnx800/.clangd, so that the SDP's headers open with QNX's flags
...
qnx-mac: next: cd memo && cmake --build --preset qnx && qnx-mac vm start && ctest --preset qnx
```

The line about `~/.qnx-mac/qnx800/.clangd` appears only the first time qnx-mac writes that file,
so you may not see it.

Remove the sample program, its test and its README:

```sh
cd memo
rm -r README.md .qnx-mac-template src include tests
```

What is left is the build set-up: `CMakePresets.json` (the `qnx` preset), `cmake/qnx-mac.cmake`
(it finds qnx-mac's CMake toolchain file, which sets the QNX compilers), and `.gitignore`. `.clangd`
and `.vscode/` are for your editor, and `build/` is where CMake builds.

Now replace `CMakeLists.txt` with this one. It builds C11 with QNX's extensions, with warnings on,
and looks for headers in `include/`:

```cmake
cmake_minimum_required(VERSION 3.24)
project(memo LANGUAGES C)

set(CMAKE_C_STANDARD 11)
# gnu11 rather than c11: QNX's headers declare some functions only outside strict ISO C.
set(CMAKE_C_EXTENSIONS ON)
add_compile_options(-Wall -Wextra)
include_directories(include)
```

Configure the project again:

```sh
cmake --preset qnx
```

```text
-- Configuring done (0.0s)
-- Generating done (0.0s)
-- Build files have been written to: ~/memo/build
```

## 2. Take over a path

Start with a resource manager that has no code of its own for `read()` and `write()`: it takes over
`/dev/memo` and lets QNX's default handlers answer everything.

First, what the server and its clients share. Create `include/memo.h`:

```c
// What the memo resource manager and its clients share.
#ifndef MEMO_H
#define MEMO_H

// The path the server takes over.
#define MEMO_PATH "/dev/memo"

// The longest memo, in bytes: a longer write() fails with EFBIG.
#define MEMO_MAX 256

#endif
```

Then the server. Create `src/memo.c`:

```c
// memo: a resource manager that serves one device, /dev/memo by default. A program that writes to
// the device leaves a memo there; a program that reads the device gets the last memo written.
//
// Usage: memo [path]
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
// <sys/iofunc.h> comes before <sys/dispatch.h>: it defines types that the dispatch layer uses.
#include <sys/iofunc.h>
#include <sys/dispatch.h>

#include "memo.h"

// The device's attributes: its type, permissions, owner, size and times, which ls -l shows.
static iofunc_attr_t attr;

int main(int argc, char **argv) {
    const char *path = argc > 1 ? argv[1] : MEMO_PATH;
    // Standard output may be a pipe: print each line as soon as it is written.
    setvbuf(stdout, NULL, _IOLBF, 0);

    // A second server of a path would hide the first, so refuse a path that already exists.
    struct stat st;
    if (stat(path, &st) == 0) {
        fprintf(stderr, "memo: %s already exists\n", path);
        return 1;
    }

    // The dispatch layer receives messages on a channel and calls a handler for each.
    dispatch_t *dpp = dispatch_create();
    if (dpp == NULL) {
        perror("memo: dispatch_create");
        return 1;
    }
    // Start from the default handlers, which do the POSIX work: open, close, stat, permissions.
    static resmgr_connect_funcs_t connect_funcs;
    static resmgr_io_funcs_t io_funcs;
    iofunc_func_init(_RESMGR_CONNECT_NFUNCS, &connect_funcs, _RESMGR_IO_NFUNCS, &io_funcs);
    // A character device that everyone may read and write.
    iofunc_attr_init(&attr, S_IFCHR | 0666, NULL, NULL);

    // Takes over the path: from now on, the messages for it come to this program.
    if (resmgr_attach(dpp, NULL, path, _FTYPE_ANY, 0, &connect_funcs, &io_funcs, &attr) == -1) {
        perror("memo: resmgr_attach");
        return 1;
    }
    dispatch_context_t *ctp = dispatch_context_alloc(dpp);
    if (ctp == NULL) {
        perror("memo: dispatch_context_alloc");
        return 1;
    }
    printf("memo: serving %s\n", path);

    for (;;) {
        // Waits for a message, as MsgReceive() does...
        if (dispatch_block(ctp) == NULL) {
            perror("memo: dispatch_block");
            return 1;
        }
        // ...and calls its handler, which replies.
        dispatch_handler(ctp);
    }
}
```

Three layers of QNX's resource manager library work together here:

- The **dispatch layer** (`dispatch_create()`, `dispatch_block()`, `dispatch_handler()`) owns a
  channel. `dispatch_block()` waits for the next message; `dispatch_handler()` looks at its type and
  calls the handler for it, then replies to the client with what the handler returned.
- The **resource manager layer** (`resmgr_attach()`) registers the path, and says which handlers
  answer which messages. There are two tables. The **connect** functions answer messages that name
  a path, such as `open()`. The **I/O** functions answer messages on a file that is already open,
  such as `read()`, `write()`, `lseek()` and `close()`.
- The **iofunc layer** gives default handlers that behave as POSIX says. `iofunc_func_init()` fills
  both tables with them. They work on an **attributes** structure, `iofunc_attr_t`, that describes
  the device as `stat()` reports it: its type (`S_IFCHR`, a character device), its permissions
  (`0666`), its owner, size and times. `iofunc_attr_init()` sets it up, with this process's user
  and group as the owner.

The `stat()` check matters because QNX lets two servers attach the same path. The newest goes in
front, so a typo such as `/dev/null` would hide a device that other programs need.

Add the server to the end of `CMakeLists.txt`:

```cmake
add_executable(memo src/memo.c)
```

Build it, start the persistent VM (a QNX 8.0 virtual machine that stays up between commands), and
run the server in it:

```sh
cmake --build --preset qnx
qnx-mac vm start
qnx-mac run --timeout 3600 build/memo
```

```text
...
[100%] Built target memo
state: running
qemu process: 31226
ssh: root@127.0.0.1 port 60089
console log: ~/.qnx-mac/vm/persistent/console.log
serial ports: 7, 0 attached (qnx-mac vm serial list)
memo: serving /dev/memo
```

The first `vm start` also builds the VM's image, so it takes longer than later ones. The server runs
until you stop it, so `--timeout 3600` gives it an hour instead of the default 300 seconds. This is
**terminal 1**. Open **terminal 2**, go to the project, and look at the device from QNX's shell:

```sh
cd ~/memo
qnx-mac vm shell -- ls -l /dev/memo
```

```text
crw-rw-rw-  1 root root 0,   1 2026-12-14 05:19 /dev/memo
```

`qnx-mac vm shell -- <command>` runs one command on QNX. There is your device: a character device
(`c`), readable and writable by everyone (`rw-rw-rw-`), owned by root, which `qnx-mac run` runs
programs as. All of that came from the attributes structure. Now write to it and read it:

```sh
qnx-mac vm shell -- sh -c 'echo hello > /dev/memo; echo "write: $?"; cat /dev/memo; echo "read: $?"'
```

```text
write: 0
read: 0
```

Both work, and `cat` prints nothing. The default write handler takes the bytes and throws them away;
the default read handler says "end of file" at once. The device has no data of its own yet: that
is the part you write.

**If it doesn't work.** `memo: /dev/memo already exists` means another `memo` already serves the
path: only one should run at a time. Stop the other one first.

## 3. What happened: a resource manager is a server

When `cat` opened `/dev/memo`, no file system was involved. This is what QNX did:

1. `open()` in the C library asked the **path manager** who serves `/dev/memo`. The path manager is
   part of `procnto`, QNX's kernel and process manager, which keeps the **path space**: the tree of
   names in which every device, file system and service has its place. `resmgr_attach()` put
   `/dev/memo` there, with the process and channel to reach it.
2. The C library connected to your channel and sent your server an `_IO_CONNECT` message: "open
   this path, for reading". The default open handler checked the permissions against the
   attributes, made an **open control block** (OCB) for this `open()`, and replied "OK". The
   connection became `cat`'s file descriptor.
3. `read()` sent an `_IO_READ` message on that connection, and `write()` an `_IO_WRITE` message.
   `close()` sent `_IO_CLOSE`.

Each of those is the same `MsgSend()` that a client uses in the message-passing codelab, and each
reply is a `MsgReply()`. `dispatch_block()` is a `MsgReceive()`. You can see it: list the server's
thread with QNX's `pidin`:

```sh
qnx-mac vm shell -- pidin | grep -e STATE -e memo
```

```text
     pid tid name                         prio STATE          Blocked
  573468   1 nx-mac-65539cdc139d9918/memo  10r RECEIVE        1
```

Your pid will differ. The `name` ends with the program's path on QNX, in the directory that
`qnx-mac run` copied it into. The server waits in the **RECEIVE** state on its channel (`1`), like
any QNX server waiting in `MsgReceive()`. Drivers for serial ports, disks, USB and the network stack
are built the same way, so a program uses all of them with `open()`, `read()` and `write()`.

## 4. Handle read()

Give the device a memo, and a handler that returns it.

In `src/memo.c`, add the memo above the attributes:

```c
// The memo. One thread handles every message, so nothing here needs a lock.
static char memo[MEMO_MAX] = "no memo yet\n";
static size_t memo_len;
```

Add the read handler below the attributes, before `main()`:

```c
// Handles read(): copies the memo, from where this reader got to, into the reply.
static int memo_read(resmgr_context_t *ctp, io_read_t *msg, iofunc_ocb_t *ocb) {
    // Checks that the client opened the device for reading.
    int status = iofunc_read_verify(ctp, msg, ocb, NULL);
    if (status != EOK) return status;
    // Only plain reads: not pread() and the like, which carry an offset of their own.
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) return ENOSYS;

    // ocb is this open()'s "open control block". Its offset is where this reader got to.
    size_t offset = ocb->offset < (off_t)memo_len ? (size_t)ocb->offset : memo_len;
    size_t n = memo_len - offset;
    if (n > _IO_READ_GET_NBYTES(msg)) n = _IO_READ_GET_NBYTES(msg);  // no more than asked for
    ocb->offset += n;
    // read() returns n to the client, with n bytes of the memo; 0 bytes means the end of the file.
    _IO_SET_READ_NBYTES(ctp, n);
    return _RESMGR_PTR(ctp, memo + offset, n);
}
```

In `main()`, set the memo's length first:

```c
    const char *path = argc > 1 ? argv[1] : MEMO_PATH;
    memo_len = strlen(memo);
```

After `iofunc_func_init()`, put your handler in the table in place of the default one:

```c
    // Then replace the ones for the messages this device answers itself.
    io_funcs.read = memo_read;
```

and after `iofunc_attr_init()`, give the device its size, which `stat()` reports:

```c
    attr.nbytes = (off_t)memo_len;
```

How the handler works:

- `msg` is the `_IO_READ` message. `msg->i` is what the client sent: `_IO_READ_GET_NBYTES(msg)` is
  the size of the client's buffer, the most it asked for.
- `ocb` is the **open control block**: one per `open()`, made by the default open handler. It holds
  how the file was opened (for reading, for writing) and the **offset**, where the next `read()`
  starts. Two programs that read the device at once each have their own.
- `iofunc_read_verify()` checks that this `open()` was for reading. If it wasn't, the handler
  returns `EBADF`, and the dispatch layer replies with that error, as `MsgError()` would: the
  client's `read()` fails with `errno` set to `EBADF`.
- `_RESMGR_PTR(ctp, memo + offset, n)` makes the reply: `n` bytes straight from the memo. The kernel
  copies them into the client's buffer, and `_IO_SET_READ_NBYTES()` sets the number `read()`
  returns.

The offset is what makes `cat` stop. `cat` calls `read()` until it returns 0. The first `read()`
returns the memo and moves the offset to its end; the next one finds nothing left and returns 0,
"end of file". A handler that always returned the whole memo would make `cat` print it forever.

Build in terminal 2:

```sh
cmake --build --preset qnx
```

In terminal 1, press Ctrl-C to stop the server. `qnx-mac run` stops it on QNX too:

```text
memo: serving /dev/memo
qnx-mac: interrupted
```

Then start the new one:

```sh
qnx-mac run --timeout 3600 build/memo
```

Read the device in terminal 2, first with `cat`, then with `dd`, five bytes per `read()`:

```sh
qnx-mac vm shell -- cat /dev/memo
qnx-mac vm shell -- dd if=/dev/memo bs=5
```

```text
no memo yet
no memo yet
2+1 records in
2+1 records out
12 bytes (12 B) copied, 0.008 s, 1.4 K/s
```

`dd` read 5 bytes, 5 bytes, then the last 2 (`2+1 records`: two full reads and one short one), and a
fourth `read()` returned 0. Your handler served each from the offset where the previous one ended.

## 5. Handle write()

Now let programs leave a memo. Add the write handler after `memo_read()`:

```c
// Handles write(): the bytes written become the memo.
static int memo_write(resmgr_context_t *ctp, io_write_t *msg, iofunc_ocb_t *ocb) {
    // Checks that the client opened the device for writing.
    int status = iofunc_write_verify(ctp, msg, ocb, NULL);
    if (status != EOK) return status;
    if ((msg->i.xtype & _IO_XTYPE_MASK) != _IO_XTYPE_NONE) return ENOSYS;

    size_t n = _IO_WRITE_GET_NBYTES(msg);
    if (n > MEMO_MAX) return EFBIG;
    // The bytes follow the message's header. resmgr_msgget() copies them from the client.
    char data[MEMO_MAX];
    if (resmgr_msgget(ctp, data, n, sizeof msg->i) == -1) return errno;
    memcpy(memo, data, n);
    memo_len = n;
    attr.nbytes = (off_t)memo_len;  // the size that stat() shows
    // write() returns n to the client.
    _IO_SET_WRITE_NBYTES(ctp, n);
    return EOK;
}
```

and put it in the table, below the read handler:

```c
    io_funcs.read = memo_read;
    io_funcs.write = memo_write;
```

An `_IO_WRITE` message is a header, `msg->i`, followed by the bytes the client wrote.
`_IO_WRITE_GET_NBYTES(msg)` is how many. The dispatch layer receives messages into a buffer of a
fixed size, so a long write may not fit in it. `resmgr_msgget()` copies the bytes straight from the
client's buffer, from just after the header, however much of the message arrived. It works because
the client is still REPLY-blocked: its memory holds the message until your handler replies.

Each `write()` replaces the memo. One longer than `MEMO_MAX` is refused with `EFBIG`, "file too
large", and the memo stays as it was.

Build in terminal 2:

```sh
cmake --build --preset qnx
```

In terminal 1, press Ctrl-C, then start the new server the same way as before:

```sh
qnx-mac run --timeout 3600 build/memo
```

Restart it after every build: the server that is running is the one you built last time. In
terminal 2, leave a memo and read it:

```sh
qnx-mac vm shell -- sh -c 'echo "buy milk" > /dev/memo; cat /dev/memo'
```

```text
buy milk
```

`echo` and `cat` are QNX's own programs. Neither knows anything about your device: they open a path
and call `write()` and `read()`. An error from your handler reaches them the same way. `head` writes
300 bytes here in one `write()`, more than a memo holds:

```sh
qnx-mac vm shell -- sh -c 'head -c 300 /dev/zero > /dev/memo'
```

```text
head: xwrite: File too large
```

## 6. Use it from a C program

A program uses your device as it would use a file. Nothing in it is special to QNX. Create
`src/memo_client.c`:

```c
// memo_client: leaves a memo with write() and reads it back with read(), as any program uses a
// file. Nothing in it is special to QNX.
//
// Usage: memo_client <text> [path]
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#include "memo.h"

int main(int argc, char **argv) {
    if (argc < 2 || argc > 3) {
        fprintf(stderr, "usage: memo_client <text> [path]\n");
        return 2;
    }
    const char *path = argc > 2 ? argv[2] : MEMO_PATH;

    int fd = open(path, O_WRONLY);
    if (fd == -1) {
        fprintf(stderr, "memo_client: %s: %s\n", path, strerror(errno));
        return 1;
    }
    char text[MEMO_MAX];
    snprintf(text, sizeof text, "%s\n", argv[1]);
    ssize_t n = write(fd, text, strlen(text));
    if (n == -1) {
        fprintf(stderr, "memo_client: write: %s\n", strerror(errno));
        return 1;
    }
    printf("wrote %zd bytes\n", n);
    close(fd);

    fd = open(path, O_RDONLY);
    if (fd == -1) {
        fprintf(stderr, "memo_client: %s: %s\n", path, strerror(errno));
        return 1;
    }
    char memo[MEMO_MAX + 1];
    n = read(fd, memo, MEMO_MAX);
    if (n == -1) {
        fprintf(stderr, "memo_client: read: %s\n", strerror(errno));
        return 1;
    }
    memo[n] = '\0';
    printf("read back: %s", memo);
    close(fd);
    return 0;
}
```

Add it to the end of `CMakeLists.txt`:

```cmake
add_executable(memo_client src/memo_client.c)
```

Build it and run it in terminal 2, then read the memo from QNX's shell:

```sh
cmake --build --preset qnx
qnx-mac run build/memo_client "call home"
qnx-mac vm shell -- cat /dev/memo
```

```text
...
[100%] Built target memo_client
wrote 10 bytes
read back: call home
qnx-mac: exit status 0 after 1.0s
call home
```

The client's `open()`, `write()`, `close()`, `open()` and `read()` each became a message to your
server, and each `write()` and `read()` ran your handler. The memo stays in the server, so any
program that opens the device later reads it.

## 7. Why it runs as root

`qnx-mac run` and `qnx-mac vm shell` run as root:

```sh
qnx-mac vm shell -- id
```

```text
uid=0(root) gid=0(root) groups=0(root)
```

Taking over a path is a privilege. Any program could otherwise put itself in front of `/dev/null` or
a disk. Try it as `qnxuser`, the ordinary user of the VM's image. First copy the server into the
VM's `/tmp` (the shell's standard input is the file), then run it with QNX's `su`:

```sh
qnx-mac vm shell -- sh -c 'cat > /tmp/memo && chmod 755 /tmp/memo' < build/memo
qnx-mac vm shell -- su qnxuser -c '/tmp/memo /dev/memo2'
qnx-mac vm shell -- su qnxuser -c '/tmp/memo /tmp/memo2'
```

```text
memo: resmgr_attach: Operation not permitted
memo: resmgr_attach: Operation not permitted
```

`resmgr_attach()` fails with `EPERM` for an ordinary user, under `/dev` and anywhere else in the
path space. QNX divides root's powers into **abilities**, and taking over a path needs the one
called `PROCMGR_AID_PATHSPACE`. Root has it. On a real system, a server that runs as another user
can keep only the abilities it needs, with `procmgr_ability()`.

Using the device is another matter. The default open handler checks the device's permissions
against each client, as a file system does, and your device is `0666`:

```sh
qnx-mac vm shell -- su qnxuser -c 'id; echo "from qnxuser" > /dev/memo; cat /dev/memo'
qnx-mac vm shell -- rm /tmp/memo
```

```text
uid=1000(qnxuser) gid=1000(qnxuser) groups=1000(qnxuser)
from qnxuser
```

With `S_IFCHR | 0644` in `iofunc_attr_init()`, the same `echo` would fail with `Permission denied`,
and `cat` would still work.

## 8. Test it with ctest

A test starts the server itself, on a path of its own, uses the device as programs would, and checks
each result. It runs on QNX, like the server. Create `tests/memo_test.c`:

```c
// memo_test: starts the memo server on a path of its own, uses the device as programs would, and
// stops the server. Prints "ok" or "not ok" for each check, and exits with the number of failures.
//
// qnx-mac run --file build/memo --file build/memo_client build/memo_test
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "memo.h"

extern char **environ;
static int failures;
static char path[64];

static void check(int ok, const char *what) {
    printf("%s - %s\n", ok ? "ok" : "not ok", what);
    if (!ok) failures++;
}

static void sleep_ms(long ms) {
    struct timespec t = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&t, NULL);
}

// Reads the whole device into buf, as a string; returns its length, or -1.
static ssize_t read_memo(char *buf, size_t size) {
    int fd = open(path, O_RDONLY);
    if (fd == -1) return -1;
    ssize_t n = read(fd, buf, size - 1);
    close(fd);
    if (n >= 0) buf[n] = '\0';
    return n;
}

// Writes text to the device; returns what write() returned.
static ssize_t write_memo(const char *text, size_t length) {
    int fd = open(path, O_WRONLY);
    if (fd == -1) return -1;
    ssize_t n = write(fd, text, length);
    close(fd);
    return n;
}

// Runs a program and returns its exit status, or -1. With a uid other than -1, runs it as that
// user and group, as an ordinary user would.
static int run(char *const argv[], int uid) {
    pid_t pid = fork();
    if (pid == -1) return -1;
    if (pid == 0) {
        if (uid != -1 && (setgid((gid_t)uid) == -1 || setuid((uid_t)uid) == -1)) _exit(126);
        execv(argv[0], argv);
        _exit(127);
    }
    int status;
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status)) return -1;
    return WEXITSTATUS(status);
}

int main(int argc, char **argv) {
    (void)argc;
    setvbuf(stdout, NULL, _IOLBF, 0);
    char self[PATH_MAX], server[PATH_MAX], client[PATH_MAX];
    snprintf(self, sizeof self, "%s", argv[0]);
    const char *dir = dirname(self);
    snprintf(server, sizeof server, "%s/memo", dir);
    snprintf(client, sizeof client, "%s/memo_client", dir);
    // A path of the test's own, so that a server you left running doesn't answer instead.
    snprintf(path, sizeof path, "/dev/memo-test-%d", (int)getpid());

    pid_t pid;
    char *server_argv[] = {server, path, NULL};
    check(posix_spawn(&pid, server, NULL, NULL, server_argv, environ) == 0, "the server starts");
    // The path appears once the server has called resmgr_attach().
    struct stat st;
    int up = 0;
    for (int i = 0; i < 100 && !(up = stat(path, &st) == 0); i++) sleep_ms(50);
    check(up, "the device appears");
    if (!up) {
        kill(pid, SIGTERM);
        return 1;
    }
    check(S_ISCHR(st.st_mode) && (st.st_mode & 0777) == 0666, "it is a character device that everyone may use");

    char buf[MEMO_MAX + 1];
    check(read_memo(buf, sizeof buf) == 12 && strcmp(buf, "no memo yet\n") == 0, "a new device reads as no memo yet");
    check(write_memo("buy milk\n", 9) == 9, "write() takes the whole memo");
    check(read_memo(buf, sizeof buf) == 9 && strcmp(buf, "buy milk\n") == 0, "read() returns it");
    check(stat(path, &st) == 0 && st.st_size == 9, "stat() shows its size");

    // Each open() has its own offset.
    int a = open(path, O_RDONLY), b = open(path, O_RDONLY);
    char first[4], second[4];
    check(a != -1 && b != -1 && read(a, first, 4) == 4 && read(b, second, 4) == 4 && memcmp(first, "buy ", 4) == 0 &&
              memcmp(second, "buy ", 4) == 0 && read(a, first, 4) == 4 && memcmp(first, "milk", 4) == 0,
          "two readers have offsets of their own");
    if (a != -1) close(a);
    if (b != -1) close(b);

    static char big[MEMO_MAX + 1];
    memset(big, 'x', sizeof big);
    errno = 0;
    check(write_memo(big, sizeof big) == -1 && errno == EFBIG, "a memo longer than MEMO_MAX gives EFBIG");
    check(write_memo(big, MEMO_MAX) == MEMO_MAX, "a memo of MEMO_MAX bytes fits");
    int fd = open(path, O_RDONLY);
    errno = 0;
    check(fd != -1 && write(fd, "x", 1) == -1 && errno == EBADF, "write() needs the device open for writing");
    if (fd != -1) close(fd);
    fd = open(path, O_WRONLY);
    errno = 0;
    check(fd != -1 && read(fd, buf, 1) == -1 && errno == EBADF, "read() needs the device open for reading");
    if (fd != -1) close(fd);

    char *client_argv[] = {client, "call home", path, NULL};
    check(run(client_argv, -1) == 0 && read_memo(buf, sizeof buf) == 10 && strcmp(buf, "call home\n") == 0,
          "memo_client leaves a memo with write() and reads it back");
    check(run(server_argv, -1) == 1, "a second server refuses the path, which exists");

    // An ordinary user (uid 1000 is qnxuser in the VM) can't take over a path.
    char other[80];
    snprintf(other, sizeof other, "%s-user", path);
    char *user_argv[] = {server, other, NULL};
    check(run(user_argv, 1000) == 1 && stat(other, &st) == -1, "an ordinary user can't attach a path");

    kill(pid, SIGTERM);
    int status;
    check(waitpid(pid, &status, 0) == pid, "the server stops");
    // QNX takes the path away once the server has ended, which can be a moment after waitpid().
    int gone = 0;
    for (int i = 0; i < 100 && !(gone = stat(path, &st) == -1 && errno == ENOENT); i++) sleep_ms(50);
    check(gone, "the device goes away with its server");
    printf("memo_test: %d failure%s\n", failures, failures == 1 ? "" : "s");
    return failures;
}
```

The test serves `/dev/memo-test-<its pid>`, so it runs even while your server in terminal 1 still
has `/dev/memo`. It finds the server and the client next to itself: `qnx-mac run --file` copies
extra files into the same directory on QNX. To check step 7's rule, it runs a second server as user
1000 (`qnxuser`) with `setuid()`. When the server ends, however it ends, QNX takes its path away;
the last check waits for that.

Add the test to the end of `CMakeLists.txt`. `QNX_MAC_COMMAND` is the `qnx-mac` that qnx-mac's
toolchain file found:

```cmake
add_executable(memo_test tests/memo_test.c)

# ctest runs the test on QNX with qnx-mac run, which copies the server and the client next to it.
enable_testing()
add_test(NAME memo_test
  COMMAND "${QNX_MAC_COMMAND}" run --timeout 300
    --file $<TARGET_FILE:memo> --file $<TARGET_FILE:memo_client> $<TARGET_FILE:memo_test>)
```

Build and run the tests:

```sh
cmake --build --preset qnx
ctest --preset qnx
```

```text
...
[100%] Built target memo_test
Test project ~/memo/build
    Start 1: memo_test
1/1 Test #1: memo_test ........................   Passed    1.79 sec

100% tests passed out of 1

Total Test time (real) =   1.80 sec
```

`ctest` shows a test's output only when it fails. To see each check, run the same command yourself:

```sh
qnx-mac run --file build/memo --file build/memo_client build/memo_test
```

```text
ok - the server starts
memo: serving /dev/memo-test-2744350
ok - the device appears
ok - it is a character device that everyone may use
ok - a new device reads as no memo yet
ok - write() takes the whole memo
ok - read() returns it
ok - stat() shows its size
ok - two readers have offsets of their own
ok - a memo longer than MEMO_MAX gives EFBIG
ok - a memo of MEMO_MAX bytes fits
ok - write() needs the device open for writing
ok - read() needs the device open for reading
wrote 10 bytes
read back: call home
ok - memo_client leaves a memo with write() and reads it back
memo: /dev/memo-test-2744350 already exists
ok - a second server refuses the path, which exists
memo: resmgr_attach: Operation not permitted
ok - an ordinary user can't attach a path
ok - the server stops
ok - the device goes away with its server
memo_test: 0 failures
qnx-mac: exit status 0 after 0.5s
```

The server's and the client's own lines appear among the test's, since they share its output. Your
code is now the same as the finished code in [resource-manager/](resource-manager/).

When you are done, stop the server with Ctrl-C in terminal 1, and the VM:

```sh
qnx-mac vm stop
```

```text
qnx-mac: the persistent VM has been stopped
```

**If it doesn't work.** A test that fails prints its output under `ctest`. Run it with `qnx-mac
run`, as above, to see every line. Without the persistent VM, `ctest` still works, but each run
boots QNX first and takes about 8 seconds.

## 9. What you built

You wrote a QNX resource manager from scratch, and used it as a device:

- `resmgr_attach()` put `/dev/memo` in QNX's **path space**. From then on, the path manager sent
  every `open()` of that path to your process, and the C library sent your process the `read()`,
  `write()` and `close()` messages for each file descriptor.
- The **dispatch layer** received each message and called its handler; the **iofunc layer's**
  defaults answered everything you didn't handle yourself, following POSIX: `open()` with its
  permission checks, `close()`, `stat()` from the attributes structure.
- Your `read()` handler served the memo from each **open control block's** offset, so `cat` and
  `dd` stop at the end; your `write()` handler fetched the client's bytes with `resmgr_msgget()`, and
  its errors, such as `EFBIG`, reach `head` or any other program as `errno`.
- Attaching a path needs root (or `PROCMGR_AID_PATHSPACE`); using the device needs only the
  permissions you gave it.

Underneath it is message passing: each call is a `MsgSend()` from the client, a `MsgReceive()` in
`dispatch_block()` and a `MsgReply()` with what your handler returned.

## Next steps

- [QNX message passing](message-passing.md): the `MsgSend()`, `MsgReceive()` and `MsgReply()`
  underneath, with your own messages, pulses and a kernel trace.
- [Debug a QNX program](debugging.md), and the [other codelabs](README.md).
- Make it yours: `qnx-mac new resmgr <name>` writes a fuller resource manager with `devctl()`
  commands, and `qnx-mac new sensor <name>` one that serves a serial board's readings
  ([Starting a project](../../README.md#starting-a-project), [Serial devices](../../README.md#serial-devices)).
  A server whose handlers wait (for hardware, or another server) needs more than one thread: see
  `thread_pool_create()` in QNX's documentation.
- The README: [the persistent VM](../../README.md#the-persistent-vm),
  [debugging](../../README.md#debugging) a server with GDB, and [the system log](../../README.md#the-system-log),
  where drivers write what they do.
- QNX's documentation: [Resource Managers](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.sys_arch/topic/resource.html)
  in the System Architecture guide, the [Resource Managers](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.resmgr/topic/about.html)
  guide, which covers directories, `devctl()`, `select()` and thread pools, and the reference pages
  of [`resmgr_attach()`](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/r/resmgr_attach.html)
  and [`procmgr_ability()`](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/p/procmgr_ability.html).
