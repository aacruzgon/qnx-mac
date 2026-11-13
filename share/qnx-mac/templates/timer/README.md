# @name@

A QNX program that does a task at a fixed rate, driven by a periodic timer that delivers pulses to
a channel. Written by `qnx-mac new timer`.

- `src/ticker.c` sets up the timer (`timer_create()` with a pulse event), waits for its pulses with
  `MsgReceivePulse()`, and stops cleanly when another thread or a signal handler sends a stop pulse.
- The pulses carry an explicit priority, `@NAME_C@_TICK_PRIORITY` in `include/@name@/@name@.h` (20, above
  the 10 that ordinary threads run at), so that a tick isn't held up behind other programs' work.
  The header says how to choose it.
- `src/@name@.c` is the program: replace its `tick()` with your task.
- The ticker measures how late each tick arrived. Pulses are queued, never dropped, so a busy system
  makes ticks late rather than lost.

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

```sh
qnx-mac run build/@name@ -p 10 -n 300       # 300 ticks of 10 ms, a line a second, then a summary
```

The test checks the count and that time went forward as it should, not each tick's jitter or
latency: QEMU emulates the CPU, so those measure the Mac as much as QNX. Measure them on hardware.

## Files

| File | What it is |
| --- | --- |
| `include/@name@/@name@.h` | The ticker's interface and the tick priority |
| `src/ticker.c` | The ticker: the timer, its pulses, the stop pulse |
| `src/@name@.c` | The program, with the periodic task |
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
