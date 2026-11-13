# @name@

A QNX program that reads a sensor's lines from a serial port and serves the latest one at
`/dev/@name@`, for any program on QNX to read. Written by `qnx-mac new sensor`.

- It knows nothing about the device or what its lines mean: each non-empty line is a reading
  (`t=21.5`, `42,17,-3`, a line of JSON). Parsing the reading, keeping a history, or serving several
  values are the places to make it yours.
- A reader thread reads the port in raw mode and keeps the last complete line; the main thread is a
  resource manager, as in the `resmgr` template. Each `open()` gets one reading, the latest when
  its first `read()` comes, served by offset however small the reader's buffer, then end of file;
  so `cat /dev/@name@` prints one. `devctl()` returns counters (`include/@name@/@name@.h`).
- When it opens the port it drops what the device sent before, so a reading is never older than
  the server. If a read ends or fails, the reader opens the port again a second later, and the
  last reading stays. A read ends when a FIFO's writer goes away (`-d` takes a FIFO too, and the
  device appears before anything writes to it), or fails when the device goes away. A terminal
  port is opened with `CLOCAL`, so that a port without a carrier signal works; a hang-up then
  doesn't end the read, which waits for more data. In the VM that is what you want: when a board
  bridged with `vm serial attach` is unplugged, the bridge on the Mac waits for it and the port in
  QNX stays open.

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

## Run it with a board

`qnx-mac vm serial attach` bridges a serial device plugged into the Mac to a port in the
persistent VM; the first one it attaches is `/dev/ser3`, which `@name@` reads by default.

```sh
qnx-mac vm start
qnx-mac vm serial list                                   # the Mac's /dev/cu.* devices
qnx-mac vm serial attach /dev/cu.usbserial-XXXX --baud 115200
qnx-mac run --timeout 3600 build/@name@                  # @name@: reading /dev/ser3, serving /dev/@name@
```

In another terminal:

```sh
qnx-mac vm shell -- cat /dev/@name@                      # the latest line the board sent
qnx-mac vm serial detach --all                           # when you are done
```

The baud rate is set on the Mac by `attach --baud`; `@name@ -b <rate>` sets it on a real QNX
target's UART. `-d <device>` reads another port, `-p <path>` serves another path.

## Run it without a board

Record the board once, then play the recording into the port as often as you like, the same way
every time:

```sh
qnx-mac serial record /dev/cu.usbserial-XXXX --baud 115200 --output board.pcapng --duration 30
qnx-mac vm serial replay board.pcapng --port 3 --loop    # into /dev/ser3, in real time, until detached
qnx-mac run --timeout 3600 build/@name@
```

A bare file name such as `board.pcapng` goes in `~/.qnx-mac/recordings/`. `--speed`, `--max` and
`--step` play it faster or a packet at a time.

The test needs neither: it opens a pseudo-terminal, a pair of devices in which what is written to
one end arrives at the other as if a serial device had sent it, runs `@name@` on the other end,
and writes lines into it as a board would.

## Files

| File | What it is |
| --- | --- |
| `include/@name@/@name@.h` | The default port and path, the longest reading, and the `devctl()` command |
| `src/@name@.c` | The reader thread and the resource manager |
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

`qnx-mac run` runs programs as root. On a target, attaching a path with `resmgr_attach()` needs
root or the `PROCMGR_AID_PATHSPACE` ability: see `procmgr_ability()` in QNX's C library reference
to give the server only what it needs.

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
