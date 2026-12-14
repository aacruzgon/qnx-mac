# QNX message passing: a server and a client

About 60 minutes · Introductory: you know C, and QNX is new to you

QNX is a microkernel operating system. Drivers, file systems and the network stack are ordinary
programs, and programs talk to each other, and to those services, by sending messages through the
kernel. In this codelab you write a server and a client that talk the same way, run them on QNX 8.0,
and watch their messages in a kernel trace.

## What you'll build

`shout`: a server, `shout_server`, that replies to each text it receives with the same text in
capital letters, and a client, `shout_client`, that sends it text. You add a second kind of request
(the server's counters), errors, and a pulse that resets the counters. Then you run both on QNX in a
virtual machine, test them with `ctest`, and see each message in a trace in
[Perfetto](https://ui.perfetto.dev).

## What you'll learn

- How a server makes a **channel** and gives it a name (`name_attach()`), and how a client finds it
  and makes a **connection** (`name_open()`).
- The three calls of QNX message passing: `MsgSend()`, `MsgReceive()` and `MsgReply()`.
- Which side waits for which, in the **SEND-blocked**, **RECEIVE-blocked** and **REPLY-blocked**
  states, and why the kernel needs no message queue.
- How to give a message a type, answer it with an error (`MsgError()`), and send a **pulse**, a small
  message that needs no reply (`MsgSendPulse()`).
- How to find all of this in a kernel trace.

## What you need

- A Mac with Apple Silicon and qnx-mac installed and set up: follow the
  [Quick start](../../README.md#quick-start) in the README, up to `qnx-mac doctor` showing every line
  `ok`.
- CMake 3.24 or later: `brew install cmake`.
- Two terminal windows.
- A text editor.

The finished code is in [message-passing/](message-passing/). Compare yours with it if you get stuck.

## 1. Create the project

`qnx-mac new` writes a CMake project that builds for QNX. You keep its build set-up and replace its
sample code with your own. In your first terminal:

```sh
cd ~
qnx-mac new c shout
```

```text
qnx-mac: wrote shout/ from the c template (version 1): 11 files
qnx-mac: configured shout/build with cmake --preset qnx
qnx-mac: wrote .clangd and .vscode/ for clangd and VS Code
qnx-mac: wrote ~/.qnx-mac/qnx800/.clangd, so that the SDP's headers open with QNX's flags
...
qnx-mac: next: cd shout && cmake --build --preset qnx && qnx-mac vm start && ctest --preset qnx
```

The line about `~/.qnx-mac/qnx800/.clangd` appears only the first time qnx-mac writes that file,
so you may not see it.

Remove the sample program, its test and its README:

```sh
cd shout
rm -r README.md .qnx-mac-template src include tests
```

What is left is the build set-up: `CMakePresets.json` (the `qnx` preset), `cmake/qnx-mac.cmake`
(it finds qnx-mac's CMake toolchain file, which sets the QNX compilers), and `.gitignore`. `.clangd`
and `.vscode/` are for your editor, and `build/` is where CMake builds.

Now replace `CMakeLists.txt` with this one. It builds C11 with QNX's extensions, with warnings on,
and looks for headers in `include/`:

```cmake
cmake_minimum_required(VERSION 3.24)
project(shout LANGUAGES C)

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
-- Build files have been written to: ~/shout/build
```

## 2. Write the server

A QNX server owns a **channel**: a place in the kernel where messages for it arrive. A client sends
to a channel through a **connection**, which it holds like a file descriptor. To let clients find
the channel, the server gives it a name.

First, the messages. A message is a block of bytes that the kernel copies from one program to
another. Its layout is whatever the two sides agree on, so both include the same header. Create
`include/shout.h`:

```c
// The messages of the shout server, which the server and its clients both include.
#ifndef SHOUT_H
#define SHOUT_H

#include <stdint.h>
#include <sys/iomsg.h>
#include <sys/neutrino.h>

// The name the server registers with name_attach() and clients look up with name_open().
#define SHOUT_NAME "shout"

// The longest text, with its terminating '\0'.
#define SHOUT_TEXT_MAX 64

// Message types. Types up to _IO_MAX belong to QNX's I/O messages (what open(), read() and write()
// send), so ours start above it.
enum {
    SHOUT_MSG_UPPER = _IO_MAX + 1,  // reply with the text in capitals
};

// Every message starts with this header, so that the server can tell what it received.
struct shout_header {
    uint16_t type;
    uint16_t subtype;
};

struct shout_upper {
    struct shout_header header;  // type SHOUT_MSG_UPPER
    char text[SHOUT_TEXT_MAX];
};

struct shout_upper_reply {
    char text[SHOUT_TEXT_MAX];
};

#endif
```

Every message starts with a `type`. QNX's own I/O messages start the same way: when a program calls
`open()` or `read()`, the C library sends a message whose first field is its type, such as
`_IO_CONNECT` or `_IO_READ`. Those types go up to `_IO_MAX`, so yours start above it, and the server
can never take one for the other.

Now the server. Create `src/shout_server.c`:

```c
// shout_server: a QNX message-passing server. A client sends it text, and it replies with the
// text in capitals.
#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>

#include "shout.h"

// Anything that can arrive on the channel: one of our messages, or a pulse.
union message {
    struct shout_header header;
    struct shout_upper upper;
    struct _pulse pulse;
};

int main(void) {
    const char *name = getenv("SHOUT_NAME");
    if (name == NULL) name = SHOUT_NAME;
    // Standard output may be a pipe: print each line as soon as it is written.
    setvbuf(stdout, NULL, _IOLBF, 0);

    // Creates a channel and registers the name, so that clients can find it.
    name_attach_t *attach = name_attach(NULL, name, 0);
    if (attach == NULL) {
        perror("shout_server: name_attach");
        return 1;
    }
    printf("shout_server: serving %s\n", name);

    for (;;) {
        union message msg;
        struct _msg_info info;
        // Waits for a message or a pulse. The kernel copies it into msg.
        rcvid_t rcvid = MsgReceive(attach->chid, &msg, sizeof msg, &info);
        if (rcvid == -1) {
            perror("shout_server: MsgReceive");
            return 1;
        }
        // rcvid 0 means a pulse.
        if (rcvid == 0) {
            // A client closed its connection, or ended. Free our side of the connection.
            if (msg.pulse.code == _PULSE_CODE_DISCONNECT) ConnectDetach(msg.pulse.scoid);
            continue;
        }
        // info.msglen is how many bytes the client sent.
        if (msg.header.type != SHOUT_MSG_UPPER || info.msglen < (ssize_t)sizeof msg.upper) {
            MsgError(rcvid, ENOSYS);  // the client's MsgSend() fails with ENOSYS
            continue;
        }
        msg.upper.text[SHOUT_TEXT_MAX - 1] = '\0';
        struct shout_upper_reply reply;
        for (int i = 0; i < SHOUT_TEXT_MAX; i++) {
            reply.text[i] = (char)toupper((unsigned char)msg.upper.text[i]);
        }
        // Copies the reply into the client's buffer and unblocks it.
        MsgReply(rcvid, EOK, &reply, sizeof reply);
    }
}
```

What each QNX call does:

- `name_attach()` creates a channel and registers its name in QNX's **path space**, the tree of
  names that `/dev`, `/proc` and every mounted file system live in. The name appears under
  `/dev/name/local/`. `attach->chid` is the channel's id.
- `MsgReceive()` waits until a message arrives on the channel, then the kernel copies it straight
  from the client's memory into `msg`. It returns a **receive ID** (`rcvid`), which says whom to
  reply to. `info` says more about the message, such as `info.msglen`, the number of bytes the
  client sent.
- `MsgReply()` copies the reply into the client's buffer and lets the client go on. The `EOK` is
  the status the client's `MsgSend()` returns.
- `MsgError()` replies with an error instead: the client's `MsgSend()` returns -1 and sets `errno`.
  Every message must get a reply or an error, or its client waits forever.
- A **pulse** is a tiny message (a code and a value) that needs no reply. `MsgReceive()` returns 0
  for one. The kernel sends a `_PULSE_CODE_DISCONNECT` pulse to a channel made by `name_attach()`
  when a client goes away. `ConnectDetach()` then frees the server's side of that connection.

The `union` is as big as the largest thing that can arrive, so `MsgReceive()` can copy any of them
into it. The server reads `msg.header.type` first to know which member to use.

Tell CMake about the server: add this line at the end of `CMakeLists.txt`:

```cmake
add_executable(shout_server src/shout_server.c)
```

Build it:

```sh
cmake --build --preset qnx
```

```text
-- Configuring done (0.0s)
-- Generating done (0.0s)
-- Build files have been written to: ~/shout/build
[ 50%] Building C object CMakeFiles/shout_server.dir/src/shout_server.c.o
[100%] Linking C executable shout_server
[100%] Built target shout_server
```

That build ran natively on your Mac, with Clang, against QNX's headers and libraries. The result is a
QNX program for 64-bit ARM.

## 3. Run the server on QNX

A server and its client run at the same time, so you need one QNX system that stays up between
commands. `qnx-mac vm start` boots QNX 8.0 in a virtual machine and leaves it running; this is the
**persistent VM**. Then `qnx-mac run` copies a program into it over SSH and runs it there, with its
output in your terminal.

```sh
qnx-mac vm start
```

```text
state: running
qemu process: 7410
ssh: root@127.0.0.1 port 59192
console log: ~/.qnx-mac/vm/persistent/console.log
serial ports: 7, 0 attached (qnx-mac vm serial list)
```

The first start also builds the VM's image, so it takes longer than later ones. Now run
the server. It runs until you stop it, so give `qnx-mac run` a long timeout (its default is 300
seconds):

```sh
qnx-mac run --timeout 3600 build/shout_server
```

```text
shout_server: serving shout
```

Leave it running. This is **terminal 1**. Open a second terminal, **terminal 2**, and go to the
project:

```sh
cd ~/shout
qnx-mac vm shell -- ls /dev/name/local
```

```text
shout
```

`qnx-mac vm shell -- <command>` runs one command in QNX's shell. The name your server registered is
there.

**If it doesn't work.** `shout_server: name_attach: File exists` means another server already has
the name: only one program can register a name at a time. Stop the other one first.

## 4. Write the client

Create `src/shout_client.c`:

```c
// shout_client: a client of shout_server.
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>

#include "shout.h"

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: shout_client <text>\n");
        return 2;
    }
    const char *name = getenv("SHOUT_NAME");
    if (name == NULL) name = SHOUT_NAME;

    // Finds the server by name and connects to its channel. coid is the connection's id.
    int coid = name_open(name, 0);
    if (coid == -1) {
        fprintf(stderr, "shout_client: can't find %s: %s\n", name, strerror(errno));
        return 1;
    }

    int status = 0;
    struct shout_upper msg = {.header = {.type = SHOUT_MSG_UPPER}};
    snprintf(msg.text, sizeof msg.text, "%s", argv[1]);
    struct shout_upper_reply reply;
    // Sends the message and waits until the server replies; the reply lands in `reply`.
    if (MsgSend(coid, &msg, sizeof msg, &reply, sizeof reply) == -1) {
        fprintf(stderr, "shout_client: MsgSend: %s\n", strerror(errno));
        status = 1;
    } else {
        printf("%s\n", reply.text);
    }
    name_close(coid);
    return status;
}
```

- `name_open()` looks the name up and makes a connection to the server's channel. It returns a
  **connection ID** (`coid`), which works much like a file descriptor.
- `MsgSend()` sends `msg` and waits for the reply. It gives the kernel two buffers: the message to
  copy to the server, and the place to copy the reply into. When `MsgSend()` returns, the reply is
  already in `reply`.
- `name_close()` closes the connection. That is what sends the server its
  `_PULSE_CODE_DISCONNECT`.

Both programs read the name from the `SHOUT_NAME` environment variable when it is set. You use it in
step 8, so that the test's server can't meet the one you run by hand.

Add the client to the end of `CMakeLists.txt`:

```cmake
add_executable(shout_client src/shout_client.c)
```

Build it, and send the server some text, in terminal 2:

```sh
cmake --build --preset qnx
qnx-mac run build/shout_client "hello, qnx"
```

```text
...
[ 75%] Building C object CMakeFiles/shout_client.dir/src/shout_client.c.o
[100%] Linking C executable shout_client
[100%] Built target shout_client
HELLO, QNX
qnx-mac: exit status 0 after 0.3s
```

Your client and your server just talked through the kernel. Run the client as often as you like:
each run is a new process, with a new connection.

## 5. See who waits for whom

`MsgSend()`, `MsgReceive()` and `MsgReply()` are **blocking** calls: a thread that calls one may
stop and wait, and QNX names the state it waits in.

- A server thread in `MsgReceive()` with no message to take is **RECEIVE-blocked**. Your server
  spends most of its life in this state.
- A client thread in `MsgSend()` whose message the server hasn't received yet is
  **SEND-blocked**.
- Once the server has received the message, the client is **REPLY-blocked** until the server calls
  `MsgReply()` or `MsgError()`.

To see the states, make the server slow. In `src/shout_server.c`, let `main()` take a delay in
seconds as its argument. Replace the first lines of `main()`:

```c
int main(void) {
    const char *name = getenv("SHOUT_NAME");
    if (name == NULL) name = SHOUT_NAME;
```

with:

```c
int main(int argc, char **argv) {
    const char *name = getenv("SHOUT_NAME");
    if (name == NULL) name = SHOUT_NAME;
    int delay = argc > 1 ? atoi(argv[1]) : 0;
```

and wait that long before the reply, just above the `MsgReply()` call:

```c
        if (delay > 0) sleep((unsigned)delay);
        // Copies the reply into the client's buffer and unblocks it.
        MsgReply(rcvid, EOK, &reply, sizeof reply);
```

You can also note the new argument in the comment at the top of the file:

```c
// shout_server: a QNX message-passing server. A client sends it text, and it replies with the
// text in capitals.
//
// Usage: shout_server [delay]
//   delay  seconds to wait before each reply (default 0), to watch clients block
```

Build it in terminal 2:

```sh
cmake --build --preset qnx
```

In terminal 1, press Ctrl-C to stop the server. `qnx-mac run` stops the program on QNX too:

```text
shout_server: serving shout
qnx-mac: interrupted
```

While no server runs, the name is gone, and the client says so:

```sh
qnx-mac run build/shout_client "hello, qnx"
```

```text
shout_client: can't find shout: No such file or directory
qnx-mac: exit status 1 after 0.3s
```

Start the server again in terminal 1, with a delay of 10 seconds:

```sh
qnx-mac run --timeout 3600 build/shout_server 10
```

In terminal 2, start two clients a second apart, then list the threads with QNX's `pidin`. Copy the
whole block: the parentheses run it as one command.

```sh
( qnx-mac run build/shout_client one &
  sleep 1
  qnx-mac run build/shout_client two &
  sleep 2
  qnx-mac vm shell -- pidin | grep -e STATE -e shout_
  wait )
```

```text
     pid tid name                         prio STATE          Blocked
 1171473   1 3b0291f54a7ad8a/shout_server  10r NANOSLEEP
 1245216   1 18c144b52c1bee0/shout_client  10r REPLY          1171473
 1306659   1 fe3df90b3344873/shout_client  10r SEND           1171473
ONE
qnx-mac: exit status 0 after 11.0s
TWO
qnx-mac: exit status 0 after 19.7s
```

Your pids will differ. Each `name` ends with the program's path on QNX: `qnx-mac run` copies each
program into a directory of its own there. Read the `STATE` column from the bottom up:

- The client that sent `two` is **SEND**-blocked on the server's pid (the `Blocked` column): its
  message is waiting, because the server isn't in `MsgReceive()`.
- The client that sent `one` is **REPLY**-blocked: the server received its message and hasn't
  replied yet.
- The server is in `NANOSLEEP`, the state of `sleep()`, working on `one`.

When the server replies to `one`, it calls `MsgReceive()` again and takes `two` at once. So `two`
waited about 20 seconds in all.

**Why there is no message queue.** A SEND-blocked client's message stays in the client's own
memory. Nothing copies it anywhere while it waits. When the server calls `MsgReceive()`, the kernel
copies the bytes from the client's buffer into the server's; `MsgReply()` copies the reply back.
The kernel keeps no queue of messages, so a message can never be lost because a queue was full.
The client can't change its message while it waits either: it is blocked. The server also takes
on the priority of the highest-priority client that sends to it, as soon as that client sends, so
a high-priority client isn't held up by programs of lower priority while the server works for it.

`pidin` shows these states on any QNX system, and they are the first thing to look at when
a program seems stuck: a thread that stays REPLY-blocked is waiting for a server that hasn't
answered.

## 6. Add a second message type, and errors

A server usually understands several requests. Give `shout` a second one, which asks for the
server's counters: how many texts it shouted, and how many messages it answered with an error.

In `include/shout.h`, add the new type to the `enum`:

```c
enum {
    SHOUT_MSG_UPPER = _IO_MAX + 1,  // reply with the text in capitals
    SHOUT_MSG_STATS,                // reply with the server's counters
};
```

and its reply after `struct shout_upper_reply`:

```c
struct shout_stats_reply {
    uint32_t shouts;  // SHOUT_MSG_UPPER messages answered
    uint32_t errors;  // messages answered with an error
};
```

The request is just a `struct shout_header`: it carries nothing but its type.

In `src/shout_server.c`, add the counters and a helper after the `union`:

```c
static uint32_t shouts, errors;

// Answers a message with an error: the client's MsgSend() returns -1 with errno set to `error`.
static void reply_error(rcvid_t rcvid, int error) {
    errors++;
    MsgError(rcvid, error);
}
```

Then replace everything in the loop after the pulse's `if` block, from `// info.msglen is how many
bytes the client sent.` down to the `MsgReply()` call, with a `switch` on the type:

```c
        switch (msg.header.type) {
        case SHOUT_MSG_UPPER: {
            // info.msglen is how many bytes the client sent.
            if (info.msglen < (ssize_t)sizeof msg.upper) {
                reply_error(rcvid, EBADMSG);
                break;
            }
            msg.upper.text[SHOUT_TEXT_MAX - 1] = '\0';
            if (msg.upper.text[0] == '\0') {
                reply_error(rcvid, EINVAL);  // nothing to shout
                break;
            }
            struct shout_upper_reply reply;
            for (int i = 0; i < SHOUT_TEXT_MAX; i++) {
                reply.text[i] = (char)toupper((unsigned char)msg.upper.text[i]);
            }
            if (delay > 0) sleep((unsigned)delay);
            shouts++;
            // Copies the reply into the client's buffer and unblocks it.
            MsgReply(rcvid, EOK, &reply, sizeof reply);
            break;
        }
        case SHOUT_MSG_STATS: {
            struct shout_stats_reply reply = {.shouts = shouts, .errors = errors};
            MsgReply(rcvid, EOK, &reply, sizeof reply);
            break;
        }
        default:
            reply_error(rcvid, ENOSYS);  // a type this server doesn't know
            break;
        }
```

Each `case` checks what it needs before it trusts the message: the client may have sent fewer bytes
than the structure (`EBADMSG`) or an empty text (`EINVAL`). A type the server doesn't know gets
`ENOSYS`. The error travels back through the kernel as the client's `errno`, just as an error from
`open()` or `read()` would.

In `src/shout_client.c`, change the usage line to:

```c
        fprintf(stderr, "usage: shout_client <text> | -s\n");
```

and replace the part from `struct shout_upper msg = ...` down to, but not including,
`name_close(coid);` with:

```c
    if (strcmp(argv[1], "-s") == 0) {
        struct shout_header msg = {.type = SHOUT_MSG_STATS};
        struct shout_stats_reply reply;
        if (MsgSend(coid, &msg, sizeof msg, &reply, sizeof reply) == -1) {
            fprintf(stderr, "shout_client: MsgSend: %s\n", strerror(errno));
            status = 1;
        } else {
            printf("%u shouts, %u errors\n", (unsigned)reply.shouts, (unsigned)reply.errors);
        }
    } else {
        struct shout_upper msg = {.header = {.type = SHOUT_MSG_UPPER}};
        snprintf(msg.text, sizeof msg.text, "%s", argv[1]);
        struct shout_upper_reply reply;
        // Sends the message and waits until the server replies; the reply lands in `reply`.
        if (MsgSend(coid, &msg, sizeof msg, &reply, sizeof reply) == -1) {
            fprintf(stderr, "shout_client: MsgSend: %s\n", strerror(errno));
            status = 1;
        } else {
            printf("%s\n", reply.text);
        }
    }
```

The reply buffer can be any size: `MsgSend()` copies at most as many bytes as the client's buffer
holds, so each request uses the reply structure that fits it.

Build both in terminal 2:

```sh
cmake --build --preset qnx
```

In terminal 1, press Ctrl-C, then start the server without a delay:

```sh
qnx-mac run --timeout 3600 build/shout_server
```

In terminal 2, shout something, send an empty text, and ask for the counters:

```sh
qnx-mac run build/shout_client "hello"
qnx-mac run build/shout_client ""
qnx-mac run build/shout_client -s
```

```text
HELLO
qnx-mac: exit status 0 after 0.3s
shout_client: MsgSend: Invalid argument
qnx-mac: exit status 1 after 0.3s
1 shouts, 1 errors
qnx-mac: exit status 0 after 0.3s
```

`Invalid argument` is `EINVAL`, the error the server chose.

## 7. Send a pulse

Some news needs no answer: "a button was pressed", "a timer fired", "reset your counters". For
those QNX has **pulses**: a code (a small number) and a value (an `int` or a pointer), sent with
`MsgSendPulse()`. The sender doesn't wait. The kernel puts the pulse in line on the channel, and the
server gets it from `MsgReceive()` like a message, with a receive ID of 0. Your server already
handles one pulse, the kernel's `_PULSE_CODE_DISCONNECT`. Now add your own.

In `include/shout.h`, after the `enum`, define its code. Codes from `_PULSE_CODE_MINAVAIL` to
`_PULSE_CODE_MAXAVAIL` are for programs; the kernel's own codes are negative.

```c
// Pulse codes. Programs use _PULSE_CODE_MINAVAIL to _PULSE_CODE_MAXAVAIL; the kernel's are below 0.
#define SHOUT_PULSE_RESET (_PULSE_CODE_MINAVAIL + 0)  // set the counters back to 0
```

In `src/shout_server.c`, add a function after `reply_error()` that handles every pulse:

```c
// A pulse carries a code and a value, and gets no reply.
static void handle_pulse(const struct _pulse *pulse) {
    switch (pulse->code) {
    case _PULSE_CODE_DISCONNECT:
        // A client closed its connection, or ended. Free our side of the connection.
        ConnectDetach(pulse->scoid);
        break;
    case SHOUT_PULSE_RESET:
        shouts = 0;
        errors = 0;
        printf("shout_server: counters reset by a pulse\n");
        break;
    default:
        break;  // other kernel pulses, which this server doesn't use
    }
}
```

and call it from the loop. Replace:

```c
        if (rcvid == 0) {
            // A client closed its connection, or ended. Free our side of the connection.
            if (msg.pulse.code == _PULSE_CODE_DISCONNECT) ConnectDetach(msg.pulse.scoid);
            continue;
        }
```

with:

```c
        if (rcvid == 0) {
            handle_pulse(&msg.pulse);
            continue;
        }
```

There is no `MsgReply()` for a pulse: nobody waits for one, and a receive ID of 0 names no client.

In `src/shout_client.c`, change the usage line again:

```c
        fprintf(stderr, "usage: shout_client <text> | -s | -r\n");
```

and add a `-r` branch between the `-s` branch and the final `else`:

```c
    } else if (strcmp(argv[1], "-r") == 0) {
        // Returns at once: a pulse doesn't wait for the server. -1: at this thread's priority.
        if (MsgSendPulse(coid, -1, SHOUT_PULSE_RESET, 0) == -1) {
            fprintf(stderr, "shout_client: MsgSendPulse: %s\n", strerror(errno));
            status = 1;
        } else {
            printf("sent a reset pulse\n");
        }
    } else {
```

The second argument of `MsgSendPulse()` is the pulse's priority; -1 sends it at the sender's own.
The last is its value, which this pulse doesn't use.

Build both in terminal 2:

```sh
cmake --build --preset qnx
```

In terminal 1, press Ctrl-C, then start the new server the same way as before:

```sh
qnx-mac run --timeout 3600 build/shout_server
```

Restart it after every build: the server that is running is the one you built last time. In
terminal 2, shout, ask for the counters, reset them with a pulse, and ask again:

```sh
qnx-mac run build/shout_client "again"
qnx-mac run build/shout_client -s
qnx-mac run build/shout_client -r
qnx-mac run build/shout_client -s
```

```text
AGAIN
qnx-mac: exit status 0 after 0.3s
1 shouts, 0 errors
qnx-mac: exit status 0 after 0.3s
sent a reset pulse
qnx-mac: exit status 0 after 0.3s
0 shouts, 0 errors
qnx-mac: exit status 0 after 0.3s
```

Terminal 1 shows the server's side:

```text
shout_server: serving shout
shout_server: counters reset by a pulse
```

Your code is now the same as the finished code in [message-passing/](message-passing/), apart from
the test you add next.

## 8. Test it with ctest

Running two terminals by hand doesn't scale. A test starts the server itself, talks to it as a
client would, and checks each answer. It runs on QNX, like the programs. Create
`tests/shout_test.c`:

```c
// shout_test: starts shout_server, talks to it as a client would, runs shout_client against it,
// and stops it. Prints "ok" or "not ok" for each check, and exits with the number of failures.
//
// qnx-mac run --file build/shout_server --file build/shout_client build/shout_test
#include <errno.h>
#include <libgen.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/dispatch.h>
#include <sys/neutrino.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "shout.h"

extern char **environ;
static int failures;

static void check(int ok, const char *what) {
    printf("%s - %s\n", ok ? "ok" : "not ok", what);
    if (!ok) failures++;
}

static void sleep_ms(long ms) {
    struct timespec t = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&t, NULL);
}

// Starts a program that is in the same directory as this one; returns its pid, or -1.
static pid_t start(const char *dir, const char *program, const char *arg) {
    char path[PATH_MAX];
    snprintf(path, sizeof path, "%s/%s", dir, program);
    char *argv[] = {path, (char *)arg, NULL};
    pid_t pid;
    return posix_spawn(&pid, path, NULL, NULL, argv, environ) == 0 ? pid : -1;
}

static int stats(int coid, struct shout_stats_reply *reply) {
    struct shout_header msg = {.type = SHOUT_MSG_STATS};
    return MsgSend(coid, &msg, sizeof msg, reply, sizeof *reply) == 0;
}

int main(int argc, char **argv) {
    (void)argc;
    setvbuf(stdout, NULL, _IOLBF, 0);
    char self[PATH_MAX];
    snprintf(self, sizeof self, "%s", argv[0]);
    const char *dir = dirname(self);

    // A name of the test's own, so that a server you left running doesn't answer instead.
    char name[64];
    snprintf(name, sizeof name, "shout-test-%d", (int)getpid());
    setenv("SHOUT_NAME", name, 1);

    pid_t server = start(dir, "shout_server", NULL);
    check(server != -1, "the server starts");
    // The name appears once the server has called name_attach().
    int coid = -1;
    for (int i = 0; i < 100 && (coid = name_open(name, 0)) == -1; i++) sleep_ms(50);
    check(coid != -1, "name_open() finds the server");
    if (coid == -1) {
        if (server != -1) kill(server, SIGTERM);
        return 1;
    }

    struct shout_upper msg = {.header = {.type = SHOUT_MSG_UPPER}, .text = "hello, qnx"};
    struct shout_upper_reply reply;
    check(MsgSend(coid, &msg, sizeof msg, &reply, sizeof reply) == 0 && strcmp(reply.text, "HELLO, QNX") == 0,
          "SHOUT_MSG_UPPER replies with the text in capitals");

    msg.text[0] = '\0';
    errno = 0;
    check(MsgSend(coid, &msg, sizeof msg, &reply, sizeof reply) == -1 && errno == EINVAL,
          "an empty text gives EINVAL");
    struct shout_header unknown = {.type = SHOUT_MSG_STATS + 1};
    errno = 0;
    check(MsgSend(coid, &unknown, sizeof unknown, NULL, 0) == -1 && errno == ENOSYS, "an unknown type gives ENOSYS");

    struct shout_stats_reply counters;
    check(stats(coid, &counters) && counters.shouts == 1 && counters.errors == 2,
          "SHOUT_MSG_STATS counts shouts and errors");

    check(MsgSendPulse(coid, -1, SHOUT_PULSE_RESET, 0) == 0, "MsgSendPulse() sends the reset pulse");
    // MsgSendPulse() doesn't wait for the server: ask until the counters are back to 0.
    int reset = 0;
    for (int i = 0; i < 100 && !reset; i++) {
        reset = stats(coid, &counters) && counters.shouts == 0 && counters.errors == 0;
        if (!reset) sleep_ms(50);
    }
    check(reset, "the pulse resets the counters");
    name_close(coid);

    pid_t client = start(dir, "shout_client", "from the test");
    int status = -1;
    check(client != -1 && waitpid(client, &status, 0) == client && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "shout_client talks to the server");

    kill(server, SIGTERM);
    check(waitpid(server, &status, 0) == server, "the server stops");
    printf("shout_test: %d failure%s\n", failures, failures == 1 ? "" : "s");
    return failures;
}
```

The test gives its server a name of its own through `SHOUT_NAME`, so it runs even while your server
from terminal 1 still has the name `shout`. It finds the server and the client next to itself:
`qnx-mac run --file` copies extra files into the same directory on QNX. A pulse arrives on the
server's own time, after `MsgSendPulse()` has returned, so the test asks for the counters until they
are 0, rather than once.

Add the test to the end of `CMakeLists.txt`. `QNX_MAC_COMMAND` is the `qnx-mac` that qnx-mac's
toolchain file found:

```cmake
add_executable(shout_test tests/shout_test.c)

# ctest runs the test on QNX with qnx-mac run, which copies the server and the client next to it.
enable_testing()
add_test(NAME shout_test
  COMMAND "${QNX_MAC_COMMAND}" run --timeout 300
    --file $<TARGET_FILE:shout_server> --file $<TARGET_FILE:shout_client> $<TARGET_FILE:shout_test>)
```

Build and run the tests:

```sh
cmake --build --preset qnx
ctest --preset qnx
```

```text
...
[100%] Built target shout_test
Test project ~/shout/build
    Start 1: shout_test
1/1 Test #1: shout_test .......................   Passed    0.98 sec

100% tests passed out of 1

Total Test time (real) =   0.99 sec
```

`ctest` shows a test's output only when it fails. To see each check, run the same command yourself:

```sh
qnx-mac run --file build/shout_server --file build/shout_client build/shout_test
```

```text
ok - the server starts
shout_server: serving shout-test-2605086
ok - name_open() finds the server
ok - SHOUT_MSG_UPPER replies with the text in capitals
ok - an empty text gives EINVAL
ok - an unknown type gives ENOSYS
ok - SHOUT_MSG_STATS counts shouts and errors
ok - MsgSendPulse() sends the reset pulse
shout_server: counters reset by a pulse
ok - the pulse resets the counters
FROM THE TEST
ok - shout_client talks to the server
ok - the server stops
shout_test: 0 failures
qnx-mac: exit status 0 after 0.3s
```

The server's and the client's lines appear among the test's, because the three programs share the
terminal.

**If it doesn't work.** A test that fails prints its output under `ctest`. `not ok - name_open()
finds the server` means the server didn't start: run the test with `qnx-mac run`, as above, to see
the server's error. Without the persistent VM, `ctest` still works, but each run boots QNX first and
takes about 8 seconds.

## 9. See the messages in a kernel trace

`qnx-mac trace` runs a program while QNX's kernel records what every thread does: each change of
state, each message and pulse, each kernel call. It turns the record into a file that
[Perfetto](https://ui.perfetto.dev) shows in your browser.

Make a moment worth tracing: one client waiting behind another. In terminal 1, press Ctrl-C and
start the server with a delay of 4 seconds:

```sh
qnx-mac run --timeout 3600 build/shout_server 4
```

In terminal 2, start a client that sends `first`, and a second later trace a client that sends
`second`:

```sh
( qnx-mac run build/shout_client first & sleep 1; qnx-mac trace build/shout_client second; wait )
```

```text
qnx-mac: recording a trace of shout_client
FIRST
qnx-mac: exit status 0 after 5.3s
SECOND
qnx-mac: decoding the trace (1.9 MB)
qnx-mac: converting the trace
qnx-mac: exit status 0 after 7.8s
qnx-mac: trace of 53067 events (6.9s, 2 CPUs) in shout_client-trace.json: open it in https://ui.perfetto.dev
qnx-mac: QEMU emulates the CPU: the trace shows order and priorities, not real-time durations
```

Open [ui.perfetto.dev](https://ui.perfetto.dev), choose **Open trace file** in the menu on the left
and pick `~/shout/shout_client-trace.json`. The file is read in your browser, not uploaded.

Each QNX process is a group of tracks, named with its pid. The traced program comes first; the
others follow, QNX's own processes among them, so scroll down to find the server and the other
client. Expand three of them: **shout_client** (the one that sent `second`, at the top),
**shout_server**, and the other **shout_client** (the one that sent `first`). Each has one thread,
`thread (tid 1)`. A short process named **exec of shout_client** is QNX's loader starting the
traced client; you can leave it closed. Each slice on a thread's track is a state and its
priority. Press `W` and `S` to zoom, `A` and `D` to move, and click a slice to see its details.

What you find, from left to right:

1. The server is in a long **`NANOSLEEP 10`** slice: it is working on `first`, in the `sleep()`
   before its reply. The `first` client is in **`REPLY 10`** all that time.
2. The traced client sends `second` and goes into **`SEND 10`**: the server isn't in `MsgReceive()`,
   so the message waits in the client's memory. That is step 5's SEND-blocked state.
3. The server replies to `first`. On the server's track that is an instant named **`MSG_REPLYV`**;
   click it, and its arguments show the reply's first bytes, `smsg[0]: FIRST`. The server calls
   `MsgReceive()` and takes `second` at once: an arrow named **message** leads from the client's
   send to the server's **receive**, and the client's `SEND 10` becomes **`REPLY 10`**.
4. The server sleeps 4 seconds again, then replies: `MSG_REPLYV` with `smsg[0]: SECOND`, and an
   arrow named **reply** back to the client, which leaves `REPLY 10` and runs.
5. Each client closes its connection as it ends. On the client's track that is **`snd_pulse_dis`**;
   on the server's, **`rec_pulse`**: the kernel's `_PULSE_CODE_DISCONNECT`, which `handle_pulse()`
   answers with `ConnectDetach()`. Then the server is back in **`RECEIVE 10`**, waiting.

The `10` in each name is the thread's priority, the default for programs `qnx-mac run` starts. You
will also see many short `REPLY` slices and message arrows to other processes, such as `procnto`
(pid 1, the kernel and process manager). Those are the C library's own messages: loading the
program, `name_open()` looking up the name, `printf()` writing its output. In QNX, nearly every
system call is a message to a server.

The trace runs in QEMU, which emulates the CPU, so its durations aren't real time; the order of
events and who waited for whom are.

**If it doesn't work.** No `SEND 10` slice on the traced client means its message arrived after the
server had already answered `first`, so it never had to wait: run the command again. `qnx-mac trace`
needs the persistent VM; without it, it exits with status 126 and says so.

When you are done, stop the server with Ctrl-C in terminal 1, and the VM:

```sh
qnx-mac vm stop
```

```text
qnx-mac: the persistent VM has been stopped
```

## 10. What you built

You wrote a QNX server and client from scratch and ran them on QNX 8.0:

- The server makes a **channel**, registers its name with `name_attach()`, and loops on
  `MsgReceive()`, answering each message with `MsgReply()` or `MsgError()`.
- The client finds it with `name_open()` and talks to it with `MsgSend()`, which waits for the
  reply.
- Messages are structures that start with a type. The kernel copies each one from the sender's
  memory to the receiver's, while the sender waits: SEND-blocked until the server receives
  it, then REPLY-blocked until it replies. There is no queue to fill.
- A **pulse** carries a code and a value, gets no reply, and doesn't make its sender wait. The
  kernel sends pulses too, such as `_PULSE_CODE_DISCONNECT`.
- A test on QNX checks it all with `ctest`, and a kernel trace shows each message, state and reply.

This is how QNX itself works: `open()`, `read()` and `write()` are messages like yours, sent to the
server that owns a path. A server that answers them is a **resource manager**: the
[resource manager codelab](resource-manager.md) builds one, so that `cat` and `echo` work on a device
of your own.

## Next steps

- [A QNX resource manager](resource-manager.md): the same message passing, behind `open()`,
  `read()` and `write()`.
- [Debug a QNX program](debugging.md), [Rust on QNX](rust.md), where a Rust program uses the same
  calls, and the [other codelabs](README.md).
- The README: [the persistent VM](../../README.md#the-persistent-vm),
  [tracing](../../README.md#tracing) (`--json`, `--seconds`, your own trace events),
  [debugging](../../README.md#debugging) with GDB in the terminal or VS Code,
  [crashes and core files](../../README.md#crashes-and-core-files), and `qnx-mac new msg`, a template
  with a fuller server ([Starting a project](../../README.md#starting-a-project)).
- QNX's documentation: [Interprocess Communication](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.sys_arch/topic/ipc.html)
  in the System Architecture guide, [Message Passing](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.getting_started/topic/s1_msg.html)
  in Getting Started with QNX, and the reference pages of
  [`name_attach()`](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/n/name_attach.html),
  [`MsgSend()`](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/m/msgsend.html),
  [`MsgError()`](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/m/msgerror.html),
  [`MsgSendPulse()`](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/m/msgsendpulse.html)
  and [`pidin`](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.utilities/topic/p/pidin.html).
- `qnx-mac run` runs programs as root. In the VM, an ordinary user's server can call
  `name_attach()` too. On your own target, check which of QNX's abilities your server needs, and
  keep only those: see
  [`procmgr_ability()`](https://www.qnx.com/developers/docs/8.0/com.qnx.doc.neutrino.lib_ref/topic/p/procmgr_ability.html).
