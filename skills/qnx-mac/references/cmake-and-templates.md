# CMake projects and qnx-mac new

## CMake

Configure with qnx-mac's toolchain file, which finds the drivers by itself; `qnx-mac env` prints its
path as `QNX_MAC_CMAKE_TOOLCHAIN`:

```sh
eval "$(qnx-mac env)"
cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE="$QNX_MAC_CMAKE_TOOLCHAIN" && cmake --build build
```

With the toolchain file, `find_library`, `find_path`, `find_package` and `pkg-config` search the
target files and never the Mac, `-lsocket` is linked only where used, and
`$<LINK_LIBRARY:WHOLE_ARCHIVE,lib>` works. `try_run` and `check_c_source_runs` stop configuration
unless you add `-DCMAKE_CROSSCOMPILING_EMULATOR="$(command -v qnx-mac);run"`, which runs them, and
`ctest`, on QNX (start `qnx-mac vm start` first to make that fast). For a compiler cache, export
`QNX_MAC_COMPILER_LAUNCHER=ccache` before configuring rather than setting
`CMAKE_<LANG>_COMPILER_LAUNCHER`, which would wrap the driver script instead of Clang: ccache would
then miss a `brew upgrade llvm`, and, with ccache's `hash_dir` off (to share a cache between
checkouts), give a second checkout the first one's `-g` objects, so that GDB looks for the sources
in the first checkout.

## Starting a project

To start a new QNX program, generate it rather than writing the boilerplate: `qnx-mac new` writes a
project that builds, opens in an editor and tests on QNX at once.

```sh
qnx-mac new --list                       # resmgr, msg, timer, sensor, c, cpp
qnx-mac new --json resmgr temp-logger    # into ./temp-logger; a third argument names another directory
cd temp-logger && cmake --build --preset qnx && qnx-mac vm start && ctest --preset qnx
```

| Template | What it makes |
| --- | --- |
| `resmgr` | A resource manager serving `/dev/<name>`: read, write, `devctl()` commands in a header |
| `msg` | A `name_attach()` server and `name_open()` client: typed messages, a pulse, disconnects |
| `timer` | A timer delivering pulses at an explicit priority, a `MsgReceivePulse()` loop, a clean stop |
| `sensor` | Reads lines from a serial port (`/dev/ser3`, where `vm serial attach` puts a board) and serves the latest at `/dev/<name>` |
| `c`, `cpp` | A plain C11 or C++17 program with a small library and its test |

`--json` prints `{"ok":true,"template","template_version","name","directory","files":[...],"kept":[],
"configured":true|false,"configure_error":null|"...","editor":{"clangd","vscode","zed","clangd_target",
"clangd_target_warning"},"editor_error",
"next":[...]}`, or `{"ok":false,"error":"..."}` with exit status 1 for a bad name (1 to 32
characters: a lowercase letter, then lowercase letters, digits, `-` and `_`), an unknown template or
a directory that exists and isn't empty, and 126 if the files couldn't be written. Run the commands
in `next` in `directory`. `editor.clangd_target` is false, with `clangd_target_warning` saying why,
when the target files' `.clangd` (for the SDP's headers) was left as it is; the project still works
(see editor.md). `new --list --json` gives `{"ok":true,"templates":[{"name","version",
"description","programs","tests"}]}`.

- The project has a `qnx` CMake preset (`cmake --preset qnx`, `cmake --build --preset qnx`, `ctest
  --preset qnx`); `new` configures it once when CMake is installed. Each test runs on QNX through
  `qnx-mac run`, and prints `ok`/`not ok` lines; start the VM first so each takes a second.
- Programs land in `build/`; run one with `qnx-mac run build/<name>`, debug with
  `qnx-mac debug build/<name>`. A server that must keep running (`resmgr`, `msg`, `sensor`) runs with
  `qnx-mac run --timeout 3600 build/<name>` while `qnx-mac vm shell` or another run uses it.
- `.clangd` and `.vscode/` are already written (`--no-editor` skips them, `--no-configure` skips
  CMake). Never pass `--force` unless the person asks: it writes into a directory with files, keeping
  every file already there.
- Generated code is under 0BSD: the person may use it under any license.
