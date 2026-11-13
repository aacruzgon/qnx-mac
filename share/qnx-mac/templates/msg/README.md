# @name@

A QNX message-passing server and its client. Written by `qnx-mac new msg`.

Message passing is how QNX programs talk to each other and to the OS: a client's `MsgSend()`
blocks until the server has received the message (`MsgReceive()`) and answered it (`MsgReply()`).

- The server, `build/@name@`, puts its name in the path space with `name_attach()`. It keeps a
  running total: `@NAME_C@_MSG_ADD` adds to it, `@NAME_C@_MSG_STATS` returns its counters, and the
  pulse `@NAME_C@_PULSE_RESET` sets it back to 0. It handles the kernel's pulses too, among them
  `_PULSE_CODE_DISCONNECT` when a client goes away.
- The client, `build/@name@_client`, finds the server with `name_open()`, sends it requests, and
  sends a pulse with `MsgSendPulse()`.
- The messages are structures in `include/@name@/@name@.h`, which both sides include.

## Build, test, debug

```sh
cmake --preset qnx              # configure for QNX 8.0 aarch64le (qnx-mac new did it once)
cmake --build --preset qnx      # build into build/
qnx-mac vm start                # optional: tests then take a second each instead of a boot
ctest --preset qnx              # run the tests on QNX, through qnx-mac run
qnx-mac debug build/@name@      # debug it on QNX with GDB, stopped at main (needs the VM)
```

The build needs CMake 3.24 or later (`brew install cmake`). If `qnx-mac` isn't on your `PATH`, `eval "$(<your qnx-mac checkout>/bin/qnx-mac env)"` puts it
there. `cmake/qnx-mac.cmake` finds qnx-mac's toolchain file: from `QNX_MAC_CMAKE_TOOLCHAIN` (which
that command sets), from `cmake/qnx-mac.local.cmake` (the qnx-mac that made the project), or from
`qnx-mac` on your `PATH`. The build type is Debug, so programs carry debug information.

## Try it

In one terminal, run the server in the persistent VM until Ctrl-C:

```sh
qnx-mac vm start
qnx-mac run --timeout 3600 build/@name@     # @name@: serving @name@
```

In another, run the client, as many times as you like:

```sh
qnx-mac run build/@name@_client 5 7         # added 5: total 5 ... sent a reset pulse
```

Both take `-n <name>` for another name, as the test does.

## Files

| File | What it is |
| --- | --- |
| `include/@name@/@name@.h` | The messages, the pulse code, and the name |
| `src/@name@.c` | The server |
| `src/@name@_client.c` | The client |
| `tests/` | The test that `ctest` runs on QNX: one `ok` or `not ok` line per check, and the number of failures as its exit status |
| `CMakeLists.txt`, `CMakePresets.json` | The build, and the `qnx` preset for configure, build and test |
| `cmake/qnx-mac.cmake` | Finds qnx-mac's toolchain file |
| `.qnx-mac-template` | The template and version this project started from |

## Editors

`qnx-mac new` wrote a `.clangd` file and VS Code's settings (`.vscode/`), so that clangd reads the
code as qnx-clang compiles it, and `build/compile_commands.json` gives it the project's own flags.
In VS Code, "QNX: debug a program" (Run and Debug) debugs a program on QNX through `qnx-mac debug`;
start the persistent VM first. These files hold paths on this Mac, so `.gitignore` keeps them out of
version control; on another Mac, `qnx-mac editor --vscode --program build/@name@` writes them again.

## On a real target

`qnx-mac run` runs programs as root. On a target, a public channel such as the one `name_attach()`
creates needs root or the `PROCMGR_AID_PUBLIC_CHANNEL` ability: see `procmgr_ability()` in QNX's C
library reference to give the server only what it needs.

## License

The files that `qnx-mac new` wrote are yours to use under any license, including none. qnx-mac
gives them to you under the 0BSD license:

> Permission to use, copy, modify, and/or distribute this software for any purpose with or without
> fee is hereby granted.
>
> THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH REGARD TO THIS
> SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE
> AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
> WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT,
> NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF
> THIS SOFTWARE.
