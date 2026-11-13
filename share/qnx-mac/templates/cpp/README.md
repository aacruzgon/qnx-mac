# @name@

A C++17 program for QNX with a small library and its test. Written by `qnx-mac new cpp`.

The library keeps running statistics (count, minimum, maximum, mean, standard deviation) over a
series of numbers; the program prints them for the numbers it is given, or, with none, the system
it runs on. Replace both with your own code: the build, the tests and the editor set-up stay.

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
qnx-mac run build/@name@                    # Hello from QNX 8.0.0 on QEMU_virt
qnx-mac run build/@name@ 3 4 5              # n=3 min=3 max=5 mean=4 sd=1
```

`ctest` runs the library's test and both of these, matching their output.

## Files

| File | What it is |
| --- | --- |
| `include/@name@/@name@.hpp` | The library's interface |
| `src/@name@.cpp` | The library |
| `src/main.cpp` | The program |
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
