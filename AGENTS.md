# AGENTS.md

Instructions for coding agents working on qnx-mac itself. To *use* qnx-mac to build and run a QNX
program, read [skills/qnx-mac/SKILL.md](skills/qnx-mac/SKILL.md) instead. [README.md](README.md)
is the reference for users.

## Project

qnx-mac builds QNX 8.0 aarch64le programs natively on Apple Silicon Macs. Stock Homebrew Clang and
lld compile and link against target files copied from the user's licensed SDP. The SDP's x86-64
host tools (Software Center, mkifs, mkqnximage, qcc) run in a `linux/amd64` container, and QEMU
runs QNX.

| Path | What it is |
| --- | --- |
| `bin/qnx-mac` | The CLI: `doctor`, `setup`, `build`, `run`, `editor`, `container`, `env` |
| `bin/qnx-clang`, `bin/qnx-clang++` | Symlinks to `libexec/qnx-mac/qnx-clang`, the gcc-style compiler driver (mode from the name) |
| `bin/qnx-{ar,ranlib,strip,nm,objcopy,objdump,readelf}` | Symlinks to `libexec/qnx-mac/qnx-llvm-tool`, which runs the LLVM tool |
| `libexec/qnx-mac/config.sh` | Settings shared by every script, each one overridable from the environment |
| `libexec/qnx-mac/watch-console.pl` | Follows QEMU's console log during `qnx-mac run` and prints the result |
| `share/qnx-mac/include/aarch64/atomic.h` | qnx-mac's replacement for the one SDP header Clang can't compile; the only file in that directory |
| `share/qnx-mac/qnx-mac.toolchain.cmake` | CMake toolchain file; `qnx-mac env` prints its path |
| `container/` | The tools image (`Dockerfile`), the SDP install (`install-sdp.sh`) and the target-file copy (`sync-target.sh`) |
| `tests/` | Test scripts, the `gonogo` programs that run on QNX (`gonogo.c`, `gonogo.cpp`, `gonogo-shared.*`, `gonogo-atomic.c`), and `fake-docker` |
| `tests/editor/` | Programs that `tests/editor.sh` checks with clangd: a pulse, a resource manager, ABI checks |
| `tests/cmake/` | The project `tests/cmake.sh` builds with the toolchain file |
| `examples/hello/` | A small program and Makefile |
| `skills/qnx-mac/` | The Agent Skill for using qnx-mac; `.claude/skills/` and `.agents/skills/` link to it |

For clangd in your editor while working on this repository, run `bin/qnx-mac editor` at its root
once. The `.clangd` it writes holds paths to your target files, so `.gitignore` keeps it out.

## Rules

- **Never run `qnx-mac setup`** unless the person asks, and then only with `--sync-only`. A full
  setup asks for the person's myQNX email and password. Never ask for, type or handle those
  credentials or a license key. If a task needs a fresh SDP install, tell the person to run it.
- **No QNX software goes in this repository**: no SDP headers, libraries or binaries, no target
  files from `~/.qnx-mac/qnx800`, no license serials or keys, and no setup logs. Don't look inside
  the license files in the `qnx-mac-sdp` volume (`/home/qnxdev/.qnx` in the container).
- **Don't disassemble, patch or decompile QNX binaries** (qcc, mkifs, the libraries). The QNX
  license forbids it. Match qcc's behaviour by comparing outputs (`qcc -v`, `qcc -dM -E`), as
  `tests/abi-check.sh` does.
- Scripts run under macOS's `/bin/bash` 3.2, not a newer Homebrew bash:
  - no associative arrays, `mapfile`, `${var,,}` or `|&`;
  - under `set -u`, expand an array that may be empty as `${arr[@]+"${arr[@]}"}`;
  - `source <(...)` doesn't work; write to a file or use `eval`;
  - quotes inside `${var//pattern/replacement}` behave differently from bash 4 and later, so test
    the result or use `sed`.
- macOS ships BSD tools: `sed -i ''` edits in place, and there's no GNU `timeout`. When bash isn't
  enough, use Perl, as the existing scripts do.
- Under `set -o pipefail`, don't pipe into `grep -q` (it exits early and the writer fails with
  SIGPIPE). Capture the output in a variable first.
- Every script passes `shellcheck` with the repository's `.shellcheckrc`.

## Checks

Run these before you finish a change. All take a few seconds except `target-tests.sh`.

```sh
shellcheck bin/qnx-mac libexec/qnx-mac/qnx-clang libexec/qnx-mac/qnx-llvm-tool \
  libexec/qnx-mac/config.sh container/*.sh tests/*.sh
perl -c libexec/qnx-mac/watch-console.pl
/bin/bash tests/driver-args.sh   # driver argument handling; needs LLVM and the target files
/bin/bash tests/cli.sh           # setup, build, container with a fake docker
/bin/bash tests/run-host.sh      # qnx-mac run with fake docker and QEMU
/bin/bash tests/editor.sh        # qnx-mac editor: clangd --check finds no errors; needs the target files
/bin/bash tests/cmake.sh         # the CMake toolchain file; skipped if cmake isn't installed
```

These need the installed SDP (`bin/qnx-mac doctor` shows all `ok`). Run them when you change the
drivers, `qnx-mac run`, the container or the image:

```sh
/bin/bash tests/abi-check.sh     # every ABI macro matches qcc's, for C and C++
/bin/bash tests/target-tests.sh  # the gonogo programs pass on QNX in QEMU, about four minutes
make -C examples/hello && bin/qnx-mac run examples/hello/hello
```

Only one QNX virtual machine runs at a time. If `qnx-mac run` says the VM is busy, wait for the
other run to finish; don't kill its QEMU.

When a test fails, fix the code, not the test, unless the test is wrong. A new behaviour or a fixed
bug gets a case in the matching test script. Check that the case fails without the change.

## Changing behaviour

- When you change a command, option, exit status or JSON field, update the usage text in
  `bin/qnx-mac`, the tables in `README.md` and `skills/qnx-mac/SKILL.md` in the same change.
- `--json` output is an interface for scripts and agents: add fields rather than renaming or
  removing them. It must stay valid JSON for any program output, including invalid UTF-8 and
  control characters.
- `qnx-mac run` exits with the program's status, or 124 (timeout), 125 (QEMU stopped) or 126
  (qnx-mac couldn't run the program). Keep those three meanings.
- `qnx-mac editor` takes the compile flags from `qnx-clang --print-compile-flags`, so a flag added to
  the driver reaches editors without other changes; users run `qnx-mac editor --force` again to
  pick it up. Keep that mode printing every flag the driver compiles with.

## Commits and pull requests

- `main` takes changes only through pull requests, merged with a merge commit. Every commit must be
  signed.
- Commit subjects use a type and an optional scope: `feat(run): ...`, `fix(driver): ...`,
  `test: ...`, `docs: ...`. Say why in the body.
- Don't add AI attribution: no `Co-Authored-By` trailer for an agent, no "Generated with" footer.
