# `qnx-mac new`: project templates

Status: **implemented**, with six templates (the five below and `sensor`, the owner's choice), the
MCP tools and `tests/new.sh`; see README's "Starting a project". Where the implementation differs from
this design:

- No `CMakeUserPresets.json`: a user preset can't redefine the project's `qnx` preset, so the
  preset's toolchain file is `cmake/qnx-mac.cmake`, which finds qnx-mac's from
  `QNX_MAC_CMAKE_TOOLCHAIN`, from the ignored `cmake/qnx-mac.local.cmake` that `new` writes, or from
  `qnx-mac` on `PATH`. The preset names no generator (CMake's default, or `CMAKE_GENERATOR`).
- The `timer` template measures how late each tick arrives instead of `timer_getoverrun()`: QNX
  queues pulses, so a timer that delivers them has no overruns (*Library: timer_getoverrun*).
- `--list --json` and failures carry `ok`; a project's JSON adds `editor_error`.
- The `sensor` template: a serial port read line by line, the latest line served by a resource
  manager, tested through a pseudo-terminal.

The design as written before the implementation follows. Size:
**medium** (five templates, each with a test that runs on QNX, plus the command and its tests).

`qnx-mac new <template> <name>` writes a small, working QNX project: CMake set up for qnx-mac, a
`.clangd` and VS Code's files (from `qnx-mac editor`), and a test that `ctest` runs on QNX with
`qnx-mac run`. The templates cover what a QNX program is usually made of: a resource manager, a
message-passing server and client, a periodic timer driven by pulses, and plain C and C++ apps. The
owner's next project, a positioning system that reads ESP32 sensors into a QNX program, would start
from them: a resource manager for the device, messages between its parts, a timer for the update
rate.

## Contents

- [Sources and labels](#sources-and-labels)
- [The templates](#the-templates)
- [What every project gets](#what-every-project-gets)
- [The spike: the resource manager](#the-spike-the-resource-manager)
- [Command line](#command-line)
- [JSON output](#json-output)
- [Where templates live, naming and versions](#where-templates-live-naming-and-versions)
- [Writing the templates](#writing-the-templates)
- [MCP tools](#mcp-tools)
- [Implementation](#implementation)
- [Tests](#tests)
- [Risks](#risks)
- [Decisions for the owner](#decisions-for-the-owner)
- [Not verified](#not-verified)

## Sources and labels

- **[tested]**: run on 2026-11-12 on this Mac (macOS 27.2.1, CMake 4.4.5, Ninja, Homebrew LLVM and
  clangd 23.1.5, QEMU 11.1.3) against QNX 8.0.0 in the persistent VM, with qnx-mac at `78e899d`.
- **[docs]**: the SDP's documentation in `$QNX_TARGET/usr/help/eclipse/plugins` (`Bundle-Version:
  8.0.0.20241204`): *Writing a Resource Manager* (`com.qnx.doc.neutrino.resmgr`), *Getting Started
  with the QNX OS* (`com.qnx.doc.neutrino.getting_started`: message passing, pulses, clocks and
  timers), the *C Library Reference* (`sigevent`, `timer_create`, `name_attach`, `devctl`).
- **[untested]**: designed, not run.

## The templates

| Template | What it makes | Its test on QNX |
| --- | --- | --- |
| `resmgr` | A resource manager serving `/dev/<name>`: `read` returns what the device holds, `write` replaces it, `devctl` has a get-statistics and a reset command, defined in a header clients include. One thread with `dispatch_block`/`dispatch_handler`; a comment says when to use a thread pool. | Starts the server on a path of its own, then reads, writes, sends both commands and an unknown one (`ENOTTY`), stops it and checks the path is gone. **Spiked.** |
| `msg` | A server and a client. The server `name_attach()`es a name, receives messages with a small header (`type`, `subtype`) and replies, handles pulses (a custom one, and `_PULSE_CODE_DISCONNECT` when a client goes away). The client `name_open()`s it, sends requests, and sends a pulse with `MsgSendPulse()`. Message types in a shared header. | Starts the server, runs the client's requests, checks replies and that the server saw the pulse and the disconnect, then stops it. |
| `timer` | A periodic timer that delivers a pulse to a channel (`timer_create` with `SIGEV_PULSE_INIT` at an explicit priority), a loop in `MsgReceivePulse()`, and a clean stop with a second pulse. Counts ticks and overruns (`timer_getoverrun`). | Runs 50 ticks of 10 ms and checks the count, that time went forward, and that no tick was lost to overruns. It checks neither jitter nor latency, which the VM can't show (see [trace.md](trace.md#what-qemus-timing-means-for-a-trace)). |
| `c` | A plain C11 program with a small library in `src/` and `main.c`. | A test program for the library's functions, and a run of the app whose output CTest matches. |
| `cpp` | The same in C++17. | The same. |

Two choices in the templates come from the spikes:

- The **timer's pulse has an explicit priority.** With `SIGEV_PULSE_PRIO_INHERIT` the receiving
  thread runs "at the initial priority of the process" (*Library: sigevent*) [docs]; in the trace
  spike that was 10, under SSH, and the receiver waited 100 ms while higher priorities held both CPUs
  [tested, [trace.md](trace.md#the-spike)]. The template uses a named constant (`TICK_PRIORITY`,
  default 20, above the 10 that ordinary threads run at) and says why in a comment.
- The **test servers attach a path of their own** (`/dev/<name>-test-<pid>`): two `ctest -j` runs, or
  a test and a server the user left running, then don't meet [tested for `resmgr`].

## What every project gets

```text
<name>/
  CMakeLists.txt          builds the program(s) and the test, and adds the test to CTest
  CMakePresets.json       a "qnx" preset: the toolchain from $QNX_MAC_CMAKE_TOOLCHAIN, Ninja, build/
  CMakeUserPresets.json   the same with this Mac's absolute toolchain path (ignored by git)
  include/<name>.h        what clients need (resmgr, msg)
  src/...                 the program
  tests/<name>_test.c     the test that runs on QNX
  README.md               build, run, test, debug, trace, in five commands
  .gitignore              build/, .clangd, CMakeUserPresets.json, .vscode/settings.json, .vscode/launch.json
  .qnx-mac-template       which template and version made the project
  .clangd, .vscode/       from qnx-mac editor --vscode (absolute paths, so ignored)
```

- **CMake**: the toolchain file as it is (`share/qnx-mac/qnx-mac.toolchain.cmake`). Each test is
  `add_test(NAME ... COMMAND "${QNX_MAC_COMMAND}" run --timeout 120 --file <server> <test>)`, where
  `QNX_MAC_COMMAND` is a new cache variable the toolchain file sets to its own checkout's
  `bin/qnx-mac` (the spike derived it from `CMAKE_C_COMPILER`'s directory, which works but is
  indirect). Not `CMAKE_CROSSCOMPILING_EMULATOR`: the tests need `--file` for the server, and an
  emulator set for the whole project would also run `try_run` checks on QNX, which the README makes
  opt-in.
- **Presets**: `cmake --preset qnx && cmake --build --preset qnx && ctest --preset qnx`. The
  committed `CMakePresets.json` has no absolute paths; the user preset, which CMake's convention keeps
  out of version control, has this Mac's.
- **Configure once**: `qnx-mac new` runs `cmake --preset qnx` when CMake is installed, so
  `build/compile_commands.json` exists before the editor opens. clangd then finds the project's own
  `include/`. Without it, clangd would report the project's header as not found until the first
  build.
- **Editors**: `qnx-mac new` runs the same code as `qnx-mac editor --vscode` in the new directory:
  `.clangd`, `.vscode/settings.json`, `extensions.json` and `launch.json`. `launch.json`'s "QNX: debug
  a program" prompt gets the project's program as its default (`build/<name>`), through a new
  `--program <path>` option of `qnx-mac editor`. With `--zed`, `.zed/debug.json` too.
- **README.md** for the project: `cmake --preset qnx`, `cmake --build --preset qnx`, `qnx-mac vm
  start`, `ctest --preset qnx`, `qnx-mac debug build/<name>`, and for `resmgr` how to try the device
  from `qnx-mac vm shell` (`echo ... > /dev/<name>; cat /dev/<name>`).

## The spike: the resource manager

The template, instantiated with the name `demo`, is in [spikes/resmgr-template/](spikes/resmgr-template/):
[include/demo.h](spikes/resmgr-template/include/demo.h), [src/demo.c](spikes/resmgr-template/src/demo.c),
[tests/demo_test.c](spikes/resmgr-template/tests/demo_test.c) and
[CMakeLists.txt](spikes/resmgr-template/CMakeLists.txt). It was written from the *Writing a Resource
Manager* guide and the library reference, in this project's words; nothing in it is copied from SDP
headers or QNX's examples.

[tested] With a scratch `QNX_MAC_HOME` and the persistent VM running:

```sh
cp -R docs/design/spikes/resmgr-template /tmp/demo && cd /tmp/demo
eval "$(qnx-mac env)"
cmake -S . -B build -G Ninja -DCMAKE_TOOLCHAIN_FILE="$QNX_MAC_CMAKE_TOOLCHAIN"
cmake --build build                      # [4/4] Linking C executable demo
ctest --test-dir build --output-on-failure
```

```text
1/1 Test #1: demo_test ........................   Passed    0.84 sec
100% tests passed out of 1
```

The test's own output (`qnx-mac run --file build/demo build/demo_test`):

```text
demo: serving /dev/demo-test-2486289
ok - the server starts
ok - the device appears
ok - it is a character device
ok - a new device reads as empty
ok - a write is taken whole
ok - a read returns what was written
ok - DCMD_DEMO_GET_STATS counts
ok - DCMD_DEMO_RESET
ok - an unknown command gives ENOTTY
ok - after a reset the device is empty
ok - the server stops
ok - the device goes away with its server
demo_test: 0 failures
qnx-mac: exit status 0 after 0.4s
```

A client reading it from QNX's shell:

```sh
qnx-mac vm shell -- /bin/sh -c '/tmp/spike/demo & p=$!; sleep 1; ls -l /dev/demo;
  echo "lat=43.65 lon=-79.38" > /dev/demo; cat /dev/demo; cat /dev/demo; kill $p; wait $p; ls /dev/demo'
```

```text
demo: serving /dev/demo
crw-rw-rw-  1 root root 0,   1 2026-11-12 05:57 /dev/demo
lat=43.65 lon=-79.38
lat=43.65 lon=-79.38
ls: /dev/demo: No such file or directory
```

The test catches a broken device: with the server's `default: return ENOTTY` changed to `return EOK`,
`ctest` failed with `not ok - an unknown command gives ENOTTY` [tested].

The editor: `qnx-mac editor --vscode` in the project wrote `.clangd` and the three `.vscode` files,
and `clangd --check=<file> --check-locations=false` (as `tests/editor.sh` runs it) found **0
errors** in `src/demo.c` and `tests/demo_test.c`, with `build/compile_commands.json` loaded [tested].
Before CMake had run, the same editor showed `'devctl.h' file not found` and the like for the
template's files: that is what the `.clangd` fixes, and why `new` configures once.

## Command line

```text
qnx-mac new [options] <template> <name> [<directory>]
                                 Write a QNX project from a template into <directory> (default:
                                 ./<name>), configured for qnx-mac: CMake, clangd, VS Code, and a
                                 test that ctest runs on QNX
qnx-mac new --list [--json]      List the templates
    --no-configure               Don't run cmake --preset qnx afterwards
    --no-editor                  Don't write .clangd and .vscode
    --zed                        Also write Zed's debug configuration
    --force                      Write into a directory that exists and isn't empty; never
                                 replaces a file that exists
    --json                       Print one JSON result
```

- `<name>`: 1 to 32 characters, a lowercase letter then lowercase letters, digits, `-` and `_`
  (`sensor`, `temp-logger`). It becomes the directory, the program, `/dev/<name>` for `resmgr`, the
  `name_attach()` name for `msg`, and, with `-` made `_`, the C identifiers and the header guard
  (`TEMP_LOGGER_H`). Anything else is refused with the rule.
- The directory must not exist, or be empty. With `--force` an existing directory is used, but
  every file that exists is left alone and listed (`qnx-mac: kept your CMakeLists.txt`), as `qnx-mac
  editor` treats files it didn't write.
- Output: the files written, then the next commands:

  ```text
  qnx-mac: wrote sensor/ from the resmgr template (version 1): 9 files
  qnx-mac: configured sensor/build with cmake --preset qnx
  qnx-mac: next: cd sensor && cmake --build --preset qnx && qnx-mac vm start && ctest --preset qnx
  ```

- Exit status: 0; 1 for a bad name, an unknown template or a directory in the way; 126 if writing
  failed. A failed configure (CMake missing or the toolchain not found) is a warning, and the
  project is still written.

## JSON output

`qnx-mac new --json resmgr sensor`:

```json
{"ok": true, "template": "resmgr", "template_version": 1, "name": "sensor",
 "directory": "/Users/you/src/sensor",
 "files": ["CMakeLists.txt", "CMakePresets.json", "CMakeUserPresets.json", "include/sensor.h",
           "src/sensor.c", "tests/sensor_test.c", "README.md", ".gitignore", ".qnx-mac-template"],
 "kept": [], "configured": true, "configure_error": null,
 "editor": {"clangd": true, "vscode": true, "zed": false},
 "next": ["cmake --build --preset qnx", "qnx-mac vm start", "ctest --preset qnx"]}
```

`qnx-mac new --list --json`: `{"templates": [{"name": "resmgr", "version": 1, "description": "..."}]}`.

A failure: `{"ok": false, "error": "..."}` with the exit status above.

## Where templates live, naming and versions

- **Where**: `share/qnx-mac/templates/<template>/` in the qnx-mac checkout, next to the toolchain
  file, as files that are already a project: `CMakeLists.txt`, `src/@name@.c`, and so on. A template
  is plain files rather than code in `bin/qnx-mac`, so it is read, built and tested as it is.
- **Placeholders**: `@name@` (as given), `@name_c@` (C identifier), `@NAME_C@` (upper case), in file
  names and contents. Substitution is a fixed list of literal replacements in Perl, never a shell or
  template language; a template's other `@` signs are left alone.
- **Testing the templates themselves**: the directory holds them with their placeholders, so a test
  can't build them in place. `tests/new.sh` runs `qnx-mac new` for each template with the name `probe`
  and builds the result; that is also the test of the command.
- **Manifest**: `share/qnx-mac/templates/<template>/template.json`: `{"version": 1, "description":
  "...", "programs": ["@name@"], "tests": ["@name@_test"]}`. The description is what `--list`
  prints.
- **Versions**: each template has an integer version, raised when what it generates changes in a way
  a user would care about. Templates are versioned with qnx-mac itself (they ship in its checkout),
  so there is no separate release. A generated project's `.qnx-mac-template` records
  `template=resmgr`, `version=1` and qnx-mac's commit (`git rev-parse --short HEAD` when the checkout
  is a git repository), so a later qnx-mac can tell what made it. Upgrading a generated project is out
  of scope: once written, it is the user's code.
- **Names**: the template names are short words, as in `cargo new --lib` or `dotnet new console`:
  `resmgr` and `msg` follow QNX's own terms, `timer`, `c` and `cpp` say what they are. `qnx-mac new
  --list` is the reference.

## Writing the templates

- From QNX's documentation, in this project's words, as the spike was. No text from SDP headers or
  QNX's example programs; the headers are only `#include`d. Comments explain the QNX concepts a
  reader needs (`_RESMGR_FLAG_*`, why `iofunc_*_verify`, what `devctl` directions mean, why a pulse's
  priority matters), at the level of the spike's.
- Every function a template calls is checked against the 8.0 headers by building it (`tests/new.sh`)
  and against clangd (`tests/editor.sh`'s method).
- The generated code compiles with `-Wall -Wextra` and no warnings.
- **License of the generated code**: templates are the user's starting point, so the files carry no
  license header, and the README states that what `qnx-mac new` writes may be used under any license
  ([decision 2](#decisions-for-the-owner)).

## MCP tools

Following [docs/mcp.md](../mcp.md#tool-conventions):

- **`qnx_project_templates`** (read-only, idempotent): `qnx-mac new --list --json`.
- **`qnx_project_new`** (not read-only, not destructive, not idempotent): `qnx-mac new --json
  <template> <name> <directory>`. Input: `template` (enum from the list), `name` (the rule above),
  `directory` (inside the roots; it must not exist or be empty, and `--force` isn't offered to
  models, so nothing of the user's is ever touched). Output: the JSON above.
- Generated projects build with CMake, which `qnx_build` doesn't run (it takes compiler arguments),
  so the tool's description names the CMake commands, and a model with a shell runs them. A later
  `qnx_cmake_build` tool (configure, build and `ctest` as a job) would close that loop for models
  without a shell; it is not part of this design.

## Implementation

| Change | Where |
| --- | --- |
| The five templates and their manifests | `share/qnx-mac/templates/` |
| `cmd_new`: name checks, copy and substitute, `.qnx-mac-template`, configure, editor files | `bin/qnx-mac`, with the substitution in `libexec/qnx-mac/new-project.pl` |
| `QNX_MAC_COMMAND` | `share/qnx-mac/qnx-mac.toolchain.cmake` |
| `editor --program <path>`, for `launch.json`'s default | `bin/qnx-mac` (`vscode_launch`) |
| `qnx_project_templates`, `qnx_project_new` | `mcp/src/tools/project.rs`, `docs/mcp.md` |
| Usage text, README ("Starting a project"), SKILL.md (`new` and its JSON) | as AGENTS.md asks |

## Tests

- `tests/new.sh` (no QNX, in the AGENTS.md list): for each template, `qnx-mac new` into a temporary
  directory whose path has a space and a `'`; the files and their substitutions; `--json`; names that
  are refused; an existing directory refused, and with `--force` its files kept; then `cmake --preset
  qnx` and a build with no warnings, and `clangd --check` with no errors on every source, as
  `tests/editor.sh` checks. Skipped where CMake isn't installed, as `tests/cmake.sh` is.
- `tests/new.sh --target` (from `tests/target-tests.sh`): `ctest --preset qnx` for every template,
  with and without the persistent VM. Each template's test is shown to fail with its device or
  server broken in one place, as the spike's `ENOTTY` check was.
- MCP: both tools against goldens; `qnx_project_new` refuses a directory outside the roots and a
  non-empty one.

## Risks

- **Template rot**: the templates are code that must keep building with the SDP; `tests/new.sh`
  builds them on every change, and `--target` runs them.
- **CMake versions**: the templates ask for 3.24, as `tests/cmake/` does, which reads every
  presets format version they need. Tested with 4.4.5 only.
- **One-shot runs in CTest**: without the persistent VM each test boots QNX (about 8 seconds), and
  `ctest -j` fails as busy (README, *CMake*). The project README says to start the VM first.
- **Root**: `resmgr_attach` and `name_attach` need root on QNX; `qnx-mac run` runs as root, so the
  tests pass, but the README says so for programs installed on a real target.

## Decisions for the owner

1. **Template set**: the five here, or also a combined `sensor` template (a resource manager whose
   device is fed by a timer, the shape of the positioning project)? Recommended: the five first.
2. **License of generated code**: "use it under any license" (recommended), or the repository's
   Apache-2.0?
3. **Configure on `new`** when CMake is installed (recommended, so clangd works at once), or leave
   it to the user?
4. **C++ in the system templates**: `resmgr`, `msg` and `timer` in C (recommended: QNX's APIs are C,
   and the C++ template shows the C++ side), or C++ versions too?

## Not verified

- The `msg`, `timer`, `c` and `cpp` templates: designed, not written.
- `CMakePresets.json` and `CMakeUserPresets.json`: not tried; the spike configured with `-D`.
- VS Code opening a generated project and debugging its program (the configuration is the one
  `qnx-mac editor --vscode` already writes and the README's steps cover).
- CTest with one-shot runs (the spike used the persistent VM).
