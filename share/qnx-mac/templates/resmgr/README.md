# @name@

A QNX resource manager: a program that serves the device `/dev/@name@`. Clients use it with
`open()`, `read()`, `write()` and `devctl()`, as they would a driver's device. Written by
`qnx-mac new resmgr`.

- `write()` replaces what the device holds (up to 4 KiB; a write of nothing empties it), and `read()` returns it, so
  `cat /dev/@name@` prints it.
- `devctl()` has two commands of its own, in `include/@name@/@name@.h`: one returns counters (into a buffer
  big enough, else `EINVAL`), one empties the device (opened for writing, else `EBADF`). Any other
  gives `ENOTTY`.
- One thread answers every message. `src/@name@.c` explains the pieces (the dispatch layer, the
  default POSIX handlers, the open control block) and when to use a thread pool instead.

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
qnx-mac run --timeout 3600 build/@name@     # @name@: serving /dev/@name@
```

In another, use the device from QNX's shell:

```sh
qnx-mac vm shell -- sh -c 'echo "t=21.5" > /dev/@name@; cat /dev/@name@; ls -l /dev/@name@'
```

`build/@name@ -p /dev/other` serves another path, as the test does.

## Files

| File | What it is |
| --- | --- |
| `include/@name@/@name@.h` | What clients include: the path, the `devctl()` commands and their data |
| `src/@name@.c` | The resource manager |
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
