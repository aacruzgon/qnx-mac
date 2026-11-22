# Code coverage

To see which lines and functions a QNX program's tests reach, and which never run, use Clang's
source-based coverage. Build with the coverage flags, at compile **and** link (the link adds the
profile runtime), run with `--coverage`, then ask for the report:

```sh
qnx-clang -g -fprofile-instr-generate -fcoverage-mapping -fprofile-update=atomic main.c -o app
qnx-mac run --json --coverage <program> [args...]          # profiles into ./qnx-coverage
qnx-mac coverage report --format json                     # summary; per file uncovered ranges, functions' counts
qnx-mac coverage report --uncovered                       # file:first-last for each run of lines never run
```

- Use `-fprofile-update=atomic` for a threaded program: plain counters race and lose counts.
- `--coverage=<dir>` (or `QNX_MAC_COVERAGE`) picks the directory. `QNX_MAC_COVERAGE`, once
  exported, turns coverage on for every `qnx-mac run` from that shell (not for the MCP server's,
  which removes it): `unset QNX_MAC_COVERAGE` when the person is done. Runs into one directory
  accumulate, for each program's latest build: run each test, then report once. Programs of one name
  from different directories are kept apart (by build ID); one run through a link is the program it
  leads to. After a rebuild, the earlier build's profiles are left out, never added to the new
  counts, and `warning` says how many: run the tests again for the whole picture. `qnx-mac coverage
  clean [<dir>]` removes every profile, the new build's too, and `coverage.profdata`, to start over;
  the copies of each program's latest build stay. A test rebuilt but not run again ("`<path>` was
  rebuilt since it last ran: run it again"), or older than an edited source ("`<path>` is older than
  its source `<file>`: build it and run it again", such as an integration test after `cargo test
  --lib`), counts for nothing until it runs again: build and run all the tests before the report.
  Don't link with `-Wl,--build-id=none`: without a build ID a rebuilt program's counts add up with
  its earlier build's (the run warns that they are added together).
- Read `coverage` in the run's JSON: `complete` (false: the counts aren't whole), `error` (why there
  is no profile), `warning` (such as a profile left out because it can't be read: one from another
  LLVM's runtime means the program must be built again), and `summary.lines.percent`. The exit status stays the program's.
- `coverage report --format json` gives `files[]` with `uncovered` (`[[first, last]]` line ranges)
  and `functions[]` (`name`, `line`, `count`; 0 never ran): write tests for those. The SDP's headers
  and Rust's library are left out; `--ignore <regex>` leaves out more (such as test sources).

**When to use `--coverage-continuous`.** A program writes its profile only when it exits normally.
If it crashes, calls `abort()` or `_exit()`, is killed, stops (`raise(SIGSTOP)`: qnx-mac then ends
it, `signal_source` `"stop"`), times out, or never returns from `main` (a resource manager, a
server), plain mode brings back nothing: the result says so. Then build with
`-fprofile-continuous` too and run with `--coverage-continuous`: its counters are the profile file
itself, so a crash, a kill, a stop or a timeout keeps them. A timeout keeps them in the persistent VM only
(`qnx-mac vm start`): a one-shot run's profiles come back only after the program ends. Don't use it
for a program that forks: the parent's lines after `fork()` then show as never run (plain mode
counts the lines before a fork twice instead, but never hides a line that ran). A binary built
without `-fprofile-continuous` runs in plain mode, with a `warning`.

**Shared libraries**: build each with the same flags and install it with `--file`; it writes its own
profile and the report covers it. **gcov-style** `--coverage` is refused by qnx-clang: use the flags
above.

**Rust**: `qnx-mac cargo --json --coverage test` instruments the workspace's own crates and brings
every test binary's profile into `./qnx-coverage`; `coverage` in cargo's JSON sums them up, and
`qnx-mac coverage report` covers all of them. It needs a Rust toolchain whose LLVM has Homebrew's
major version (`rustc -vV`); another is refused (126) with the installed toolchains that would do.
There is no continuous mode for Rust.

**CMake** (projects from `qnx-mac new`): `cmake --preset qnx-coverage && cmake --build --preset
qnx-coverage && ctest --preset qnx-coverage`, then `qnx-mac coverage report build-coverage/coverage`.

The first link with `-fprofile-instr-generate` builds compiler-rt's profile runtime for QNX on the
Mac (a few seconds), fetching its sources once per LLVM version from GitHub. Without the network
that link fails with the reason; tell the person (they can set `QNX_MAC_COVERAGE_SOURCES` to an
llvm-project checkout). `qnx-mac coverage runtime` builds it ahead of time.

Over MCP: `qnx_run` and `qnx_cargo_test` take `coverage` (`qnx_run` also `coverage_dir` and
`coverage_continuous`), and `qnx_coverage_report` returns the summary and the files with the most
lines never run, with their ranges and the functions never run.
