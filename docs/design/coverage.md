# Code coverage for QNX programs

Status: **built** on 2026-11-19, with the owner's seven decisions; where the build differs from this
design, and what it settled, is in [What the build changed](#what-the-build-changed). Size:
**medium** (a runtime built on the person's Mac in two seconds, the driver linking it, `run
--coverage` bringing the profiles back in both kinds of run, a `coverage report` command around
Homebrew's `llvm-cov`, `cargo --coverage`, the MCP fields). README's "Code coverage" is the user's
guide.

**Yes, it can be done, and done well.** Clang's source-based coverage works on QNX 8.0 with
compiler-rt's profile runtime built by `qnx-clang` from the llvm-project sources at Homebrew's
Clang's tag, with three small changes for QNX. A program built with it and run in qnx-mac's VM, in a
one-shot boot or the persistent VM, writes a profile that Homebrew's `llvm-profdata` and `llvm-cov`
read on the Mac, with the right count on every checked line, in C, in a shared library, and in
Rust's `cargo test`. What it can't do well is the same as on Linux: a program that crashes or is
killed keeps nothing unless it runs in continuous mode, threads lose counts unless the counters are
atomic, and `fork()` counts some lines twice (or, in continuous mode, misses the parent's lines
after it).

## Contents

- [Sources and labels](#sources-and-labels)
- [Results at a glance](#results-at-a-glance)
- [The runtime](#the-runtime)
- [Source-based coverage in C and C++](#source-based-coverage-in-c-and-c)
- [gcov-style coverage](#gcov-style-coverage)
- [The hard cases](#the-hard-cases)
- [Getting the files back](#getting-the-files-back)
- [Rust](#rust)
- [Cost](#cost)
- [Licensing and shipping](#licensing-and-shipping)
- [Design](#design)
  - [The runtime on the Mac](#the-runtime-on-the-mac)
  - [The drivers](#the-drivers)
  - [`run --coverage`](#run---coverage)
  - [`qnx-mac coverage`](#qnx-mac-coverage)
  - [`qnx-mac cargo --coverage`](#qnx-mac-cargo---coverage)
  - [CMake and `ctest`](#cmake-and-ctest)
  - [JSON output](#json-output)
  - [MCP](#mcp)
  - [What isn't offered](#what-isnt-offered)
- [Implementation](#implementation)
- [Tests](#tests)
- [Documentation changes](#documentation-changes)
- [Risks](#risks)
- [Decisions for the owner](#decisions-for-the-owner)
- [Not verified](#not-verified)
- [What the build changed](#what-the-build-changed)

## Sources and labels

- **[tested]**: run on 2026-11-15 on this Mac (macOS 27.2.1, Homebrew LLVM 23.1.5, QEMU 11.1.3,
  rustc 1.99.1 with LLVM 23.1.1), with qnx-mac at `dafd4ec`, in QNX 8.0.0: one-shot boots and a
  persistent VM, both under a scratch `QNX_MAC_HOME`. Commands are given;
  [spikes/coverage/reproduce.sh](spikes/coverage/reproduce.sh) `--vm --rust` runs all of them and
  checks every count (its last run: "all checks passed").
- **[docs]**: the llvm-project sources at `llvmorg-23.1.5` (compiler-rt's profile library and its
  `CMakeLists.txt`, and `llvm/lib/ProfileData/InstrProfReader.cpp`, read as data), `clang --help`,
  `rustc -C help` and `-Z help`, Rust's `library/profiler_builtins/build.rs` from the toolchain's
  `rust-src`, and qnx-mac's own code.
- **[untested]**: designed, not run.

Nothing from QNX was disassembled or decompiled. The QNX headers were only searched for the names
the runtime needs (`madvise`, `elf.h`, `ElfW`, `NT_GNU_BUILD_ID`); no header text is copied here.

The spike: [covspike.c](../../tests/coverage/covspike.c) (branches, the library, four threads, `fork()`,
and modes that crash, abort, `_exit`, hang, flush, or print their own profile),
[covlib.c](../../tests/coverage/covlib.c) (a shared library), [rust/](../../tests/coverage/rust) (a crate
with a unit test and an integration test with threads), [build-runtime.sh](spikes/coverage/build-runtime.sh)
and [qnx-profile-runtime.patch](spikes/coverage/qnx-profile-runtime.patch) (the runtime),
[check-counts.pl](../../tests/coverage/check-counts.pl) (compares llvm-cov's lcov with the `count:`
comments in the sources) and [gcov-lcov.pl](spikes/coverage/gcov-lcov.pl).

## Results at a glance

[tested] `covspike all` does known work: `classify()` 1000 times (500, 167 and 333 times down its
three paths), the library's loop 1000 times (200 and 800), four threads of 250,000 iterations, and a
child that runs a loop of 7. "exact" means every checked line had the count it should.

| Case | Source-based (`-fprofile-instr-generate -fcoverage-mapping`) | Source-based, continuous (`-fprofile-continuous`, `%c`) | gcov-style (`--coverage`) |
| --- | --- | --- | --- |
| A program that returns from `main` | exact | exact | exact |
| Its shared library, called before a `fork()` | in its own file with `%m`; counted twice, as the program's lines before the fork are | exact | counted twice |
| `fork()`, the child exits | lines before the fork counted twice; the rest exact | the parent's lines after `fork()` show **0** | the program exact; the library's lines before the fork twice |
| Four threads | counts lost (57% to 92% kept); with `-fprofile-update=atomic`, exact | lost | lost (56% to 65% kept) |
| A crash (`SIGSEGV`) | **nothing** written | **kept**, exact | nothing |
| `abort()`, `_exit()` | nothing | not run | not run |
| Killed at `run`'s timeout (`main` never returns) | nothing; kept if the program calls `__llvm_profile_write_file()` | **kept**, exact | not run |
| No `LLVM_PROFILE_FILE` | lost: `default.profraw` goes in the run's directory, which `run` removes | — | — |
| Profile back from a one-shot boot (console) | 1,128 bytes, 7 lines of base64 | — | — |
| Rust, `cargo test` (two test binaries) | exact | — | — |

## The runtime

Homebrew's LLVM ships compiler-rt's profile library for macOS only
(`lib/clang/23/lib/darwin/libclang_rt.profile_osx.a`); the target files have no runtime for either
kind of Clang coverage [tested: `find` in both]. Both kinds need it: source-based coverage for
writing `.profraw` files, gcov-style for its `llvm_gcda_*` functions, which are in the same library
(`GCDAProfiling.c`) [docs; tested: a `--coverage` link fails today with "undefined symbol:
llvm_gcda_start_file"].

**The SDP's `libgcov` doesn't help.** GCC 12's, in the container's host tree
(`usr/lib/gcc/aarch64-unknown-nto-qnx8.0.0/12.2.0/libgcov.a`), is for `qcc` builds: it defines GCC's
interface (`__gcov_init`, `__gcov_merge_add`, `__gcov_exit` ...) and none of Clang's [tested:
`ntoaarch64-nm`, the defined symbols only]. A Clang `--coverage` object linked against it by `qcc
-Vgcc_ntoaarch64le m.o -lgcov` fails with six undefined references: `llvm_gcda_start_file`,
`llvm_gcda_emit_function`, `llvm_gcda_emit_arcs`, `llvm_gcda_summary_info`, `llvm_gcda_end_file`,
`llvm_gcov_init` [tested].

**It builds with qnx-clang alone, in two seconds** [tested: `build-runtime.sh`]:

```text
Built build/coverage/runtime/libclang_rt.profile.a (151492 bytes) from llvmorg-23.1.5 in 2s
```

- **Sources**: a sparse, shallow clone of llvm-project at `llvmorg-<version>`, the version of
  `/opt/homebrew/opt/llvm/bin/clang --version`, with only `compiler-rt/lib/profile` (380 KB) and
  `compiler-rt/include/profile` (64 KB); the fetch took under 2 seconds, the clone is 28 MB with git's
  metadata [tested].
- **No CMake**: compiler-rt's `CMakeLists.txt` for the library is a list of 20 files and four
  checks that become definitions: atomics, `fcntl` locks, `flock` (used only without `fcntl` locks)
  and `uname` [docs]. The script compiles the 19 files that aren't for Windows with `qnx-clang -c -O2
  -fPIC -fno-exceptions -fno-rtti -DCOMPILER_RT_HAS_ATOMICS=1 -DCOMPILER_RT_HAS_FCNTL_LCK=1
  -DCOMPILER_RT_HAS_UNAME=1` and archives them with `qnx-ar` [tested].
- **What it needs on QNX**: libc only (`mmap`, `fcntl`, `ftruncate`, `fork`, `uname`, `posix_madvise`,
  stdio and the string functions); no libc++, no libm [tested: `llvm-nm -u`]. It is a static
  archive, as compiler-rt builds it everywhere: each module (the program, each shared library) links
  its own copy with hidden symbols, finds its own counters through its own `__start_`/`__stop_`
  section symbols, and writes its own profile [docs; tested]. A shared runtime would see only its
  own, empty, sections.

**The three changes QNX needs** ([qnx-profile-runtime.patch](spikes/coverage/qnx-profile-runtime.patch):
16 lines in, 2 out):

1. **`InstrProfilingPlatformLinux.c` and `InstrProfilingPlatformOther.c`: QNX is an ELF platform
   with linker-made section bounds.** The runtime has two ways to find the counters: `__start_`/
   `__stop_` symbols on ELF systems it knows (Linux, FreeBSD, Fuchsia ...), and a constructor in each
   object that registers its data on others. Clang, compiling for qnx-clang's
   `aarch64-unknown-none-elf`, emits no registration [tested: `llvm-nm` of an instrumented object:
   no `__llvm_profile_register_function`], and the runtime, on an unknown platform, expects it. Built
   without this change, the program writes a valid profile with **no functions in it**, silently
   [tested: `Total functions: 0`, 152 bytes, against 1,128 with the change].
2. **The same file: QNX's ELF headers.** There's no `<elf.h>` or `<link.h>`; `<sys/link.h>` brings
   the `Elf64_` types, but there's no `ElfW()` macro and `NT_GNU_BUILD_ID` isn't a macro (`#ifdef`
   fails). Without the change the file doesn't compile ("'elf.h' file not found") [tested]; with it,
   each profile carries the program's build ID [tested: `llvm-profdata show --binary-ids` gives the
   ID `llvm-readelf -n` gives].
3. **`InstrProfilingUtil.c`: `posix_madvise()`.** QNX has no `madvise()`; without the change the file
   doesn't compile [tested]. It only returns counter pages to the system after continuous mode maps
   the file over them, so the advisory POSIX call does.

Nothing else differed: the merge pool's file locking (`fcntl`), `mmap` of the profile in continuous
mode, the creation of the profile's directory, `%p`, `%m` and `%c` all worked as on Linux [tested].
The changes are small enough to offer upstream (see [Decisions](#decisions-for-the-owner)).

## Source-based coverage in C and C++

**Building** [tested]: compile with `-fprofile-instr-generate -fcoverage-mapping`, link each module
with the archive and `-u __llvm_profile_runtime` (Clang's driver adds both for Linux [tested: `clang
--target=aarch64-unknown-linux-gnu -fprofile-instr-generate -###`]; qnx-clang runs lld itself, so it
has to):

```sh
qnx-clang -g -fprofile-instr-generate -fcoverage-mapping -fPIC -shared covlib.c -o libcovlib.so \
  libclang_rt.profile.a -u __llvm_profile_runtime
qnx-clang -g -fprofile-instr-generate -fcoverage-mapping covspike.c -o covspike -L. -lcovlib \
  libclang_rt.profile.a -u __llvm_profile_runtime
```

**Today, without the runtime, the link succeeds and the program writes nothing** [tested: `qnx-clang
-fprofile-instr-generate -fcoverage-mapping m.c -o m` links, with `__llvm_profile_runtime` left
undefined and hidden]. The driver has to add the runtime, or refuse.

**Running** [tested], in the persistent VM:

```sh
qnx-mac run --file libcovlib.so --env 'LLVM_PROFILE_FILE=/data/cov/%m.profraw' covspike all
qnx-mac vm shell -- tar cf - -C /data/cov . > cov.tar
```

**Reporting on the Mac** with Homebrew's tools, the binaries as built (unstripped) [tested]:

```sh
llvm-profdata merge -o cov.profdata *.profraw
llvm-cov report covspike -object libcovlib.so -instr-profile=cov.profdata            # per file
llvm-cov report -show-functions covspike -instr-profile=cov.profdata covspike.c      # per function
llvm-cov export -format=lcov covspike -object libcovlib.so -instr-profile=cov.profdata > cov.lcov
llvm-cov export -format=text -summary-only covspike -instr-profile=cov.profdata      # JSON
llvm-cov show -format=html -output-dir=html -show-branches=count covspike -instr-profile=cov.profdata
```

Text, per function, lcov, JSON and HTML (64 KB for the two files) all came out; the report gives
lines, functions, regions and branches. The counts matched on every checked line (`check-counts.pl`
over the lcov). A C++ program, `tests/gonogo.cpp` (libc++, threads, exceptions), built `-O2` and run
the same way, reported 95.86% of 169 lines and all 18 functions [tested].

## gcov-style coverage

`--coverage` works too, with three costs that make it the weaker choice [tested]:

- **The notes file**: Clang writes `<object>.gcno` next to the object at compile time. In a one-step
  `qnx-clang --coverage m.c -o m`, the object is in qnx-clang's temporary directory, so the `.gcno`
  is deleted with it [tested]. Separate `-c` compiles, as CMake does, keep it.
- **The data file's path**: each object writes `<the object's path on the Mac>.gcda` at exit, which
  doesn't exist on QNX; `GCOV_PREFIX=/data/cov/m` and `GCOV_PREFIX_STRIP=<directories in the path>`
  put it elsewhere [tested]. The `.gcda` files then have to come back next to the `.gcno` files.
- **The report**: `llvm-cov gcov` writes `.gcov` text files only; lcov or HTML would need `lcov`,
  `genhtml` or `gcovr` (none is installed here), or a converter (`gcov-lcov.pl` is the spike's).
  Source-based coverage gives all formats from `llvm-cov`.

What it does better: Clang replaces `fork()` with its `__gcov_fork()` [tested: `llvm-nm`], which
resets the child's counters [docs: `GCDAProfiling.c`], so the forking module's counts were exact (the
library's, with its own runtime copy, were doubled) [tested]. gcov counts arcs between blocks, and a
call ends a block, so the code after `fork()` is counted in each process. It doesn't survive a crash
either [tested], and has no continuous mode.

**Recommendation: offer source-based coverage only**, and make `--coverage` an error that says so
(decision 1).

## The hard cases

[tested], each in the persistent VM with `--no-core`, checked by `reproduce.sh --vm`.

- **`fork()`**: the child inherits the parent's counters and writes them again at its exit, so
  everything that ran before the fork is counted once per process (`classify()` 1000 times, not
  500), whatever the file name (`%p`: the runtime fills the name in when the program starts, so the
  child kept its parent's, and the program, its library and the child appended four profiles to one
  file, which `llvm-profdata` reads as such; `%m`: one file per module, merged under a lock).
  Every line that ran still shows as covered, and the lines after the fork are exact. Resetting the
  child's counters at the fork wouldn't fix it: source-based coverage derives some counts by
  subtraction (the code after an `if` is "the count before it minus the `if`'s body"), and with the
  child counting only from the fork, the parent's code after it would come out as 0 — which is what
  continuous mode shows, below.
- **Continuous mode and `fork()`**: with `%c`, the counters are the file itself, shared by both
  processes, so nothing is counted twice, but the parent's `waitpid()` after the fork shows **0**:
  the region before it was entered once (one process called `fork()`) and the child's branch once, and
  one minus one is nothing. A line that ran shows as not covered: the one result here that misleads.
- **Threads**: the counters are plain increments, and four threads on QEMU's two vCPUs lost 8% to
  43% of them (572,229 to 919,117 of 1,000,000 over four runs). With `-fprofile-update=atomic`
  the count was exactly 1,000,000. A lost increment never turns a count that should be positive into
  0 (each store writes at least 1), so "covered" stays right, but derived counts could, in principle,
  come out low or 0 [untested].
- **A crash, `abort()`, `_exit()`, a timeout**: the profile is written by an `atexit` handler, so a
  signal, `_exit()` or the kill at `run`'s timeout leaves nothing (the runtime had already made
  the profile's directory, empty). In continuous mode the counters live in the `mmap`ped file, and a
  crash and a timeout kept exact counts. A program that never returns from `main` (a resource
  manager) can call `__llvm_profile_write_file()` itself, say on a `devctl()` or a pulse it handles (not
  from a signal handler: it uses stdio and `malloc`): `covspike flush` did, then was killed, and its
  counts were exact.
- **Shared libraries**: each library carries its own runtime and writes its own profile; `llvm-cov`
  takes the program and the libraries (`-object`) and reports them together. With neither `%m` nor
  `%p` they would share `default.profraw`; with `%p` alone, the program's and the library's
  profiles were appended to one file and read back correctly [tested].
- **No `LLVM_PROFILE_FILE`**: `default.profraw` goes in the working directory, which `run` removes
  after the program, so it is lost [tested]. `run --coverage` must always set it.

## Getting the files back

- **Persistent VM** [tested]: the profiles in a directory of the run's own under `/data`, then
  `tar` over SSH, as `run` brings cores and librcheck's events back. 16 cases' files came back as one
  38,912-byte tar.
- **One-shot boot** [tested]: the console, gzipped and in base64 between markers, as `--memcheck`
  does (`Memcheck.pm`'s one-shot script, `watch-console.pl`). `covspike dump` wrote its profile with
  `__llvm_profile_write_file()` and printed it that way: 1,128 bytes became 7 lines of base64, and the
  decoded file gave exact counts. For the product, the run's shell script does it after the program,
  as for librcheck's events, so the program needs nothing [untested].
- **Sizes** [tested: the files, and the sections of `gonogo.cpp`'s binary]: a raw profile is a
  header (about 100 bytes), 72 bytes per function, 8 bytes per counter and the compressed names:
  1,128 bytes for `covspike` (8 functions), 384 for its library, 2,328 for `gonogo.cpp` (18
  functions), 784 and 512 for the Rust test binaries. A program of 3,000 functions and 30,000
  counters would write about 470 KB, mostly zeros that gzip shrinks [untested estimate], well inside
  what qnx-mac already carries: librcheck's events, 1 MB over the console (about 6 seconds) and 16 MB
  over SSH, and a gzipped core, 16 MB over the console (about 90 seconds at its 190 KB/s) [docs:
  `bin/qnx-mac`].
- **The binaries**: `llvm-cov` reads the coverage mapping from the binaries as built on the Mac,
  never from QNX. `run` already has the program and its `--file` files; the report needs the same
  paths.

## Rust

**`cargo test` with coverage works**, through four settings that `qnx-mac cargo` doesn't make today
[tested: `reproduce.sh --vm --rust`; the counts of both test binaries, merged, were exact]:

1. **`profiler_builtins` in `build-std`**: `build-std = ["std", "panic_unwind", "panic_abort",
   "profiler_builtins"]`, with `build-std-features = ["panic-unwind", "profiler"]`. The `profiler`
   feature alone builds nothing ("can't find crate for `profiler_builtins`") [tested].
2. **The runtime, prebuilt**: `profiler_builtins`'s build script links `LLVM_PROFILER_RT_LIB` as is
   when it's set [docs: `build.rs`]: `LLVM_PROFILER_RT_LIB=<the archive>` [tested]. Otherwise it
   compiles compiler-rt's sources from `RUST_COMPILER_RT_FOR_PROFILER`, which `rust-src` doesn't
   ship (only `src/llvm-project/libunwind`): without either, "profiler runtime source directory not
   found"; with the unpatched sources, the `madvise` error; with the patched ones, it builds [tested;
   that build wasn't run on QNX].
3. **Coverage for the project's crates only**: `-C instrument-coverage` in `RUSTFLAGS` reaches the
   `core` that `build-std` compiles, which can't be instrumented ("can't find crate for
   `profiler_builtins`" in `core`) [tested]. Per-package `rustflags` (`[profile.dev.package.<name>]`,
   unstable `profile-rustflags`) worked [tested]; `RUSTC_WORKSPACE_WRAPPER`, which cargo runs for
   workspace members only, would do it on stable cargo for every package and profile at once
   [docs; untested].
4. **`LLVM_PROFILE_FILE` on QNX**: `qnx-mac cargo --env` passes it to each test binary already
   [tested].

Building `profiler_builtins` makes cargo download the `cc` crate (1.2.0, the version in `rust-src`'s
`Cargo.lock`) from crates.io, once, for its build script [tested: "Downloaded cc v1.2.0"]; nothing
else is fetched.

With a `--config 'profile.dev.package.covspike.rustflags=[...]'` given after the cargo command,
the build came out for the Mac (Mach-O), not QNX [tested]; `qnx-mac cargo --coverage` has to put its
settings in its own configuration.

**The LLVM version has to match.** A raw profile's format is versioned (`INSTR_PROF_RAW_VERSION`, 11
at 23.1.5), and `llvm-profdata` reads only its own version ("Profile uses raw profile format version
= ...; expected version = ...") [docs: `llvm/lib/ProfileData/InstrProfReader.cpp`]. rustc 1.99.1
uses LLVM 23.1.1, so Homebrew's 23.1.5 runtime and tools worked [tested]; the toolchain 1.92 here
uses LLVM 21.1.3, which would need a runtime from `llvmorg-21.1.3` and rustup's `llvm-tools`
(installed here for stable) to read it [untested]. Rust's counters aren't atomic: rustc has no
option for it (`rustc -C help`, `-Z help`: `instrument-coverage`, `coverage-options`) [tested].

## Cost

[tested] Sizes from `reproduce.sh` and of `tests/gonogo.cpp`, `-O2`; the programs stripped with
`qnx-strip`, the library not:

| Build | `covspike`, stripped | `libcovlib.so` | `gonogo.cpp`, stripped |
| --- | --- | --- | --- |
| Uninstrumented | 6,800 bytes | 4,792 | 18,856 |
| Source-based | 70,632 | 80,152 | 84,232 |
| gcov-style | 22,256 | 22,632 | 80,064 |

Each source-based module carries its copy of the runtime: for `gonogo`, 38 KB more text and 27 KB
more data; the coverage mapping stays in the unstripped binary on the Mac. The runtime is the
fixed part: a program of thousands of functions grows by its counters (8 bytes each) and data
(72 bytes a function). gcov's `.gcno` for `gonogo.cpp` was 273 KB, on the Mac.

Run time, `covspike bench 100000` (100 million calls of `classify()`) in the persistent VM, `run
--json`'s `run_seconds`, three runs each, the same each time to 0.1 s [tested; the `-O2` rows by
`reproduce.sh`, the `-O0` rows by hand the same way]:

| Build | Time |
| --- | --- |
| `-O2`, uninstrumented | 0.5 s |
| `-O2`, source-based | 0.6 s |
| `-O2`, gcov-style | 0.7 s |
| `-O0`, uninstrumented | 2.3 s |
| `-O0`, source-based | 2.0 s |
| `-O0`, source-based, `-fprofile-update=atomic` | 4.8 s |

These are QEMU's TCG (an emulated CPU), not hardware, and `-O0` instrumented was faster than `-O0`
plain, which only emulation explains: the order of the costs at `-O2` holds, about 20% for
source-based and 40% for gcov-style; atomic counters cost most. A coverage run isn't a timing run.

## Licensing and shipping

compiler-rt is Apache-2.0 with the LLVM exception (`compiler-rt/LICENSE.TXT`) [docs]. The built
archive is compiled against the SDP's headers, so it belongs with the person's target files, like
everything else built here, and never in the repository or a bottle.

| Option | What it needs | For | Against |
| --- | --- | --- | --- |
| **Build on first use** (recommended), into `$QNX_MAC_HOME/coverage/runtime/<llvm version>/` | git, the network once per LLVM version, 2 s | always matches Homebrew's Clang; `brew upgrade llvm` just builds a new one | the first `--coverage` needs the network |
| Build at `setup --sync-only` time | the same | ready before it's needed | every person pays for a feature few use; still rebuilt after an LLVM upgrade |
| Vendor the profile library's sources (444 KB) in the repository, patched | nothing at run time | offline | must follow Homebrew's LLVM: a format change makes profiles unreadable until qnx-mac is updated |
| Ship the built archive | an SDP to build it | nothing for the person | not possible: built from SDP headers |

The patch goes in the repository as data, applied at build time; with the license file copied next
to the archive. CMake isn't needed by any option.

## Design

### The runtime on the Mac

`libexec/qnx-mac/coverage-runtime` (bash) builds the archive as `build-runtime.sh` does, into
`$QNX_MAC_HOME/coverage/runtime/<llvm version>/libclang_rt.profile.a`, with `VERSION`, `LICENSE.TXT`
and the patch's checksum, under a lock; the sources are kept in `$QNX_MAC_HOME/coverage/src/<tag>`.
It runs when a link asks for coverage and the archive for the current version is missing, and from
`qnx-mac coverage runtime` (build now, `--json` with the path). It says what it fetches and why on
standard error, and fails with a clear message and status when git, the network or the tag is
missing (an LLVM built from a commit has no tag: the message says so). `doctor` reports it as
optional: "coverage runtime: built for 23.1.5", or "not built (built on first use)".

### The drivers

- `qnx-clang -fprofile-instr-generate -fcoverage-mapping` (Clang's own flags, which CMake and
  editors know) works: at a link that has `-fprofile-instr-generate` on its command line (as a CMake
  link does, which passes the compile flags), the driver adds the archive and `-u
  __llvm_profile_runtime`, building the archive first if needed. `-fprofile-update=atomic`,
  `-fprofile-continuous`, `-fcoverage-mcdc` and `-fprofile-instr-generate=<file>` pass through.
- `--coverage`, `-fprofile-arcs` and `-ftest-coverage` are refused, with the reason and the flags to
  use instead (decision 1).
- `--print-compile-flags` stays without coverage flags: an editor needs none.

### `run --coverage`

`qnx-mac run --coverage[=<dir>] [--coverage-continuous]`:

- Sets `LLVM_PROFILE_FILE` for the program (`/data/qnx-mac/coverage/<token>/%m-%p.profraw` in the
  persistent VM, `/tmp/<token>.coverage/...` in a one-shot boot), with `%c` for
  `--coverage-continuous`, unless the person's `--env LLVM_PROFILE_FILE` wins, as their `MALLOC_`
  settings do for `--memcheck`.
- After the program, however it ended, brings every file back (SSH: `tar`; console: gzip and base64
  between `<token> coverage` markers, at most `QNX_MAC_COVERAGE_CONSOLE_MAX`, 16 MB), removes them
  from QNX, and writes them to `<dir>` (default: `./qnx-coverage/`, next to the program a person
  builds) as `<program>-<epoch>-<pid>.profraw`, never overwriting one. A cut or missing file goes in
  `coverage.error`, never fatal, as for `--memcheck`.
- Merges them into `<dir>/<program>.profdata` (the runs in that directory accumulate, which is what
  `ctest` and `cargo test` need) and prints a one-line summary on standard error: "coverage: 81.25%
  of 16 lines, 2 of 3 functions; report with qnx-mac coverage report <dir>".
- Checks the program first: one without `__llvm_prf_data` gives a warning and `coverage.error` ("not
  built with coverage: build with -fprofile-instr-generate -fcoverage-mapping"); the exit status stays
  the program's, as with `--memcheck`.
- After a crash or a timeout without `--coverage-continuous`, says that the counts were lost and that
  `--coverage-continuous` keeps them.

### `qnx-mac coverage`

- `qnx-mac coverage report [<dir>] [--format text|functions|lcov|html|json] [--output <path>]
  [--uncovered] [--object <file>...] [--ignore <regex>]`: `llvm-cov` on the directory's profile and the
  binaries it recorded (`<dir>/binaries`, written by `run`), with the person's `--object`s added.
  `text` is `llvm-cov report`, `functions` its `-show-functions`, `html` writes `<dir>/html`,
  `--uncovered` lists the lines never run, as `file:line-line` ranges.
- `qnx-mac coverage clean [<dir>]`: removes the profiles, not the binaries.
- `qnx-mac coverage runtime [--json]`: builds the runtime now.
- Exits 0, 1 (no profile in the directory, a binary missing), 2 (usage), 126 (no runtime could be
  built).

### `qnx-mac cargo --coverage`

Adds `profiler_builtins` to `build-std` with the `profiler` feature, `LLVM_PROFILER_RT_LIB`, `-C
instrument-coverage` for the workspace's crates only (`RUSTC_WORKSPACE_WRAPPER`, if it tests well;
otherwise `profile-rustflags` for each member from `cargo metadata --no-deps`), and `--coverage` on
each run. It refuses (126) when rustc's LLVM major version differs from Homebrew's and no runtime for
it can be built, naming the toolchain that would work. `--json` gets `coverage` with the summary over
every test binary.

### CMake and `ctest`

A `qnx-coverage` configure preset in the templates' `CMakePresets.json`, inheriting `qnx`, adding
`-fprofile-instr-generate -fcoverage-mapping -fprofile-update=atomic` to `CMAKE_C_FLAGS` and
`CMAKE_CXX_FLAGS`, with `binaryDir` `build-coverage`, and a matching test preset whose environment
sets `QNX_MAC_COVERAGE=<binaryDir>/coverage`, which `run` reads as `--coverage=<dir>`. `ctest
--preset qnx-coverage` then runs each test with coverage into one directory, and `qnx-mac coverage
report build-coverage/coverage` reports on all of them [untested].

### JSON output

`run --json` gets `coverage`, `null` without `--coverage`:

```json
"coverage": {
  "dir": "/Users/you/app/qnx-coverage",
  "profiles": ["/Users/you/app/qnx-coverage/app-1763221000-806929.profraw"],
  "profdata": "/Users/you/app/qnx-coverage/app.profdata",
  "continuous": false,
  "complete": true,
  "error": null,
  "summary": {
    "lines": {"count": 118, "covered": 62, "percent": 52.54},
    "functions": {"count": 8, "covered": 7, "percent": 87.5},
    "regions": {"count": 103, "covered": 56, "percent": 54.37},
    "branches": {"count": 52, "covered": 22, "percent": 42.31}
  }
}
```

`complete` is false when the program crashed or timed out without continuous mode, or a file came
back cut. `coverage report --format json` adds `files`: each file's summary and `uncovered`, its
uncovered line ranges (`[[60, 62], [101, 104]]`), and `functions` with their counts. The numbers are
`llvm-cov export -summary-only`'s, rounded to two places.

### MCP

`qnx_run` and `qnx_cargo_test` get a `coverage` parameter (boolean) and return `coverage` as above. A
new `qnx_coverage_report` tool takes the directory and returns the summary, then the files sorted
by uncovered lines, each with its uncovered ranges: at most `limits::COVERAGE_FILES_MAX` files (16)
and `COVERAGE_RANGES_MAX` ranges each (32), saying how many it left out, as `memcheck` does. Files
under the toolchain's `rustlib` and the SDP are left out unless asked.

### What isn't offered

- gcov-style coverage (`--coverage`) (decision 1).
- MC/DC (`-fcoverage-mcdc`) is passed through but not tested or reported specially.
- Coverage of QNX's own libraries: they aren't built with it.
- A profile that survives `fork()` exactly: no mode does it (the hard cases).

## Implementation

| Part | Where | Lines (estimate) |
| --- | --- | --- |
| The runtime build and its lock | `libexec/qnx-mac/coverage-runtime`, `share/qnx-mac/coverage/qnx-profile-runtime.patch` | 150 |
| The drivers: add the runtime, refuse gcov | `libexec/qnx-mac/qnx-clang` | 50 |
| `run --coverage` in both back ends | `bin/qnx-mac`, `vm-run.pl`, `watch-console.pl`, a `Coverage.pm` beside `Memcheck.pm` | 350 |
| `qnx-mac coverage` | `bin/qnx-mac`, `Coverage.pm` | 250 |
| `cargo --coverage` | `bin/qnx-mac`, `cargo-runner`, `cargo-summary.pl` | 120 |
| CMake preset | `share/qnx-mac/templates/common/CMakePresets.json` | 30 |
| MCP | `mcp/src/` and `docs/mcp.md` | 350 |
| Tests | below | 500 |
| Docs | README, SKILL.md, usage | 150 |

About 1,900 lines: **medium**, the size of `--memcheck`.

## Tests

- `tests/coverage.sh` (Mac; needs LLVM and the target files): the runtime built from a checkout
  given by `QNX_MAC_COVERAGE_SOURCES` (skipped without one, so the checks need no network): the
  archive's members and undefined symbols; the driver adds it at a link with
  `-fprofile-instr-generate` and not otherwise, refuses `--coverage` with its reason; the patch
  applies to the tag; `coverage report` on a profile of the same test program built for macOS by
  Homebrew's Clang (whose macOS runtime it ships) and run on the Mac, so no QNX is needed: each
  format, `--uncovered`, the exit statuses.
- `tests/coverage.sh --target` (QNX, both kinds of run, like `memcheck.sh --target`): `covspike`'s
  checks as `reproduce.sh` makes them, `run --coverage` with no `--env`, a crash with and without
  `--coverage-continuous`, a timeout, a program not built with coverage.
- `tests/run-host.sh`: the console markers with fake QEMU (a cut file, a file over the limit, none),
  the SSH path with fake ssh, the JSON with odd file names, interrupts leaving nothing on QNX.
- `tests/cargo.sh`: `--coverage --print-config` (`profiler_builtins`, the wrapper), the refusal for
  another LLVM; with rustup, a real `cargo test` built with it.
- `tests/cmake.sh`: the `qnx-coverage` preset configures and builds.
- `tests/mcp-golden.sh` and the MCP tests: the new fields and tool, the caps.
- Each case is checked to fail without its change, as `AGENTS.md` asks.

## Documentation changes

README: a "Code coverage" section (build flags, `run --coverage`, the report, Rust, CMake, what is
lost on a crash and with `fork()`, continuous mode), the commands table, `run`'s options and JSON
fields. SKILL.md: the same in short, and when an agent should use `--coverage-continuous`. The usage
text in `bin/qnx-mac`. `docs/mcp.md`: the parameters, the tool and its caps. `AGENTS.md`: the new
files, and that the runtime and profiles never go in the repository.

## Risks

- **A Homebrew LLVM upgrade** changes the version: the runtime is rebuilt (2 s and a fetch), and
  profiles made before it may not merge with later ones. `run` records the version in the directory
  and `coverage report` says when they differ.
- **A Homebrew LLVM without a tag** (built from a commit): no sources to fetch; the error says so.
- **Upstream changes to the profile library** could break the patch: it changes 18 lines;
  `coverage.sh` applies it to the current tag, and an upstream patch would remove it.
- **Rust toolchains with an older LLVM** need their own runtime and rustup's `llvm-tools`; refused
  until that is built.
- **The patch could be wrong in a way the spike didn't reach**: value profiling (PGO, not coverage),
  the counter relocation that continuous mode uses on ELF (tested), and `lprofReleaseMemoryPagesToOS`
  (advisory) are the QNX-specific paths.
- **Licensing**: compiler-rt's license allows all of this, and its text goes next to the archive. No
  QNX file enters the repository; profiles hold counts, build IDs and function names (a static
  function's with its file's name).

## Decisions for the owner

1. **Which coverage**: source-based only, with `--coverage` refused with a pointer to the flags
   (recommended: one runtime, every report format from `llvm-cov`, continuous mode, Rust's coverage
   is the same kind); or also gcov-style, for projects whose CMake already adds `--coverage` and
   tools like `gcovr` (needs `.gcno` handling in one-step builds, `GCOV_PREFIX`, a converter).
2. **How the runtime gets onto the Mac**: built on first use from the matching llvm-project tag
   (recommended); at `setup --sync-only`; or from sources vendored in the repository.
3. **Upstreaming**: offer the three changes to LLVM as a patch from the owner (recommended: they are
   small and make QNX a known ELF platform for the runtime), or keep them only in qnx-mac.
4. **Crashes and timeouts**: plain mode by default, with `--coverage-continuous` for programs that
   crash, are killed or never return (recommended: after a `fork()`, plain mode over-counts but never
   shows a line that ran as not run); or continuous
   by default, which keeps counts through a crash but shows a forking parent's later lines as never
   run.
5. **Atomic counters in qnx-mac's presets**: `-fprofile-update=atomic` in the `qnx-coverage` CMake
   preset (recommended: QNX programs are threaded, and exact counts are what an agent reads; it is
   slower only in hot loops); or Clang's default, plain counters.
6. **Where profiles go**: `./qnx-coverage/` by default (recommended: next to the build, like a
   compiler's output, and what `ctest` and `cargo` need to accumulate); or under `$QNX_MAC_HOME`
   with a list command, like cores.
7. **Rust with another LLVM**: refuse with the toolchain that matches (recommended for the first
   version), or build a runtime per rustc LLVM version and read with rustup's `llvm-tools`.

## Not verified

- A one-shot run bringing a profile back through `run`'s own script after the program, rather than
  from the program (`covspike dump`); the transport itself was tested.
- Profiles larger than a few kilobytes, and the size estimate for a large program.
- `RUSTC_WORKSPACE_WRAPPER` for Rust; `profile-rustflags` was tested.
- `profiler_builtins` built from the patched sources (`RUST_COMPILER_RT_FOR_PROFILER`) run on QNX;
  only the build was.
- A Rust toolchain with an LLVM other than 23.
- The `qnx-coverage` CMake preset and `ctest`.
- MC/DC (`-fcoverage-mcdc`), and branch counts beyond `llvm-cov report`'s columns.
- Whether racing counters can make a derived count 0 for a line that ran.
- Timing on real hardware: the numbers are QEMU's.

## What the build changed

Built on `main` after `3992834` (2026-11-19), against llvm-project `llvmorg-23.1.5` and QNX 8.0.0 in
QEMU, in both kinds of run. Each difference from the design above, and why:

- **The patch is the owner's upstream version**, not the spike's: the C hunks of the change offered
  to LLVM, byte for byte (`share/qnx-mac/coverage/qnx-profile-runtime.patch`, 19 lines in, 2 out;
  `NT_GNU_BUILD_ID` accepted as QNX's enumerator rather than defined). Its two CMake hunks are left
  out, since the build passes the checks' results itself; the runtime's own check is that
  `InstrProfilingUtil.o` calls `fcntl()`, without which `%m`'s merging silently takes no lock. A tag
  that already has the change (`git apply --reverse --check`) is built as it is. The C files compile
  in Clang's default GNU mode, where QNX declares `fcntl()`.
- **Sources** come from compiler-rt's `PROFILE_SOURCES` lists in its `CMakeLists.txt` (20 files),
  not a glob. **The archive's key** (the patch, the build script, qnx-clang, Clang's version, the
  SDP's) rebuilds it when one changes, in the same `runtime/<version>` directory. Two settings were
  added: `QNX_MAC_COVERAGE_RUNTIME`, an archive to use as it is (for an LLVM that isn't a release,
  and for tests), and the driver links the runtime for `-fprofile-generate` and
  `-fcs-profile-generate` too, which need the same one.
- **`LLVM_PROFILE_FILE` is `%m.profraw`** (`%c%m.profraw` in continuous mode), not `%m-%p`: one file
  per module, the processes of each merged on QNX under the runtime's `fcntl()` lock, so a forking
  test brings back as many files as it has modules. 16 processes merging at once lost nothing in 9
  rounds [tested: `covspike merge 16`, `tests/coverage.sh --target`, 6 rounds in the persistent VM,
  3 in one-shot runs]. A user's `--env LLVM_PROFILE_FILE` that is a file name alone (`%p.profraw`)
  goes in the run's directory and still comes back.
- **The directory on QNX** is next to the run's (`/tmp/<token>.coverage`) in the persistent VM, and
  `/tmp/.qnx-mac-coverage` in a one-shot boot, as `--memcheck`'s events are; continuous mode's `mmap`
  worked in both [tested].
- **One transport for both kinds of run**: each file gzipped and in base64 between `<token>
  coverage-file` and `coverage-file-end`, over SSH too rather than `tar`, so that one reader checks
  every file (the raw profile's magic number, the transport's announced sizes, a name of letters,
  digits and `._%+-`, no links, a cap: 16 MB over the console, `QNX_MAC_COVERAGE_CONSOLE_MAX` in
  megabytes, 256 MB over SSH). The raw header's own sizes aren't checked here: the audit's fixes
  below add its version, and leave the rest to `llvm-profdata`, whose rejections are now said.
- **One merged file per directory**, `coverage.profdata`, not `<program>.profdata`: `ctest` runs
  several programs into one directory, and `coverage report` reports on all of them; the run's
  summary is the directory's. The directory gets a `.qnx-coverage` marker (with the LLVM version),
  without which `coverage clean` removes nothing.
- **Continuous mode needs the build**: QNX's runtime, given `%c` for a binary built without
  `-fprofile-continuous`, says "Neither `__llvm_profile_counter_bias` nor
  `__llvm_profile_bitmap_bias` is defined" and writes nothing at all, even at a normal exit [tested].
  `run --coverage-continuous` reads whether each binary was built for it (its default profile name
  starts with `%c`) and runs one that wasn't in plain mode, with a warning; it implies `--coverage`.
- **A timeout in a one-shot run keeps nothing**, continuous mode or not: the watcher ends QEMU, and
  the console has no way back to QNX to send the file first, as with `--memcheck`'s events. In the
  persistent VM continuous mode keeps a timed-out program's counts [tested].
- **Before the run**, `run` reads each binary (counters, mapping, runtime, continuous build) without
  dumping it: a Rust test binary of 21 MB took more than half an hour through `llvm-objdump -s` and a
  regular expression, and takes a fraction of a second read from its sections [tested: `cargo.sh`].
  A program with no counters gets `error` and nothing is collected; one linked without the runtime
  too.
- **The JSON** adds `warning` to `run --json`'s `coverage` (a profile left out, a rebuilt binary,
  llvm-cov's "functions have mismatched data", plain mode instead of continuous), and `profiles`
  and `warning` to `coverage report --format json`'s. `complete` is true for a continuous run's
  timeout, whose counts are whole up to the kill. `coverage report` adds `--all-files` (the SDP's
  headers and Rust's library are left out by default, in the run's summary too); its regular
  expressions are POSIX extended ones, which is what `llvm-cov` reads.
- **`cargo --coverage`** puts the wrapper in cargo's configuration (`build.rustc-workspace-wrapper`,
  `libexec/qnx-mac/coverage-rustc`, which adds `-C instrument-coverage` only for crates built for
  QNX): it instrumented the crate's own sources and not std's [tested]. `build-std-features` is
  cargo's default set (`panic-unwind`, `backtrace`, `default`) and `profiler`. Rust has no continuous
  mode here (refused). The refusal of another LLVM names the installed toolchains whose LLVM would
  do, from `rustc -vV`. `--json`'s `coverage` adds `runs` and `programs_without_profile`.
- **MCP**: `qnx_run` also takes `coverage_continuous` and `coverage_dir` (a root's path; by default
  `qnx-coverage` next to the program, since qnx-mac's default would be the server's working
  directory); `qnx_coverage_report` returns each file's `functions_not_run` too, and takes
  `include_system`; it isn't read-only, since it writes the merged profile.
- **doctor** has a `coverage-runtime` check, always `ok` (it is optional): built, or built on first
  use; since the audit, also "out of date" when `coverage-runtime --check` finds the built one stale.
- **Found on the way**, fixed in `qnx-clang` first, each with a test: a bare `-rpath <dir>`, `-dumpdir
  <prefix>` in a link, and a one-step build's auxiliary files (`.dwo`, `-ftime-trace`, gcov's notes),
  which went to the driver's temporary directory and were removed (now `-dumpdir <output>-`, as
  Clang does).

**After the audit** (2026-11-19, at `c4b11c8`), each departure from the design above and from the
first build, and why [tested: `tests/coverage.sh`, with and without the sources, and `--target` in
both kinds of run; `tests/run-host.sh`, `tests/cargo.sh`, `tests/driver-args.sh`, the MCP client tests]:

- **The runtime's lock** is the `flock` Perl takes, kept across its `exec` of the script (its
  close-on-exec flag cleared): before, it went at the `exec`, and of four first links at once three
  failed. Under the lock, what a build killed outright left (`runtime/.build.<pid>`) goes.
- **The runtime's key** leaves out where the sources came from: `VERSION` keeps a checksum of the
  sources it was built from, compared only when `QNX_MAC_COVERAGE_SOURCES` is set, so a runtime built
  from it stays current once it is unset, offline too. A checkout that isn't at the tag is refused
  when its `InstrProfData.inc` writes another raw format than Homebrew's LLVM reads, and used with a
  warning otherwise.
- **Binaries are kept by build ID** (`binaries/<build ID>/<name>`), which each raw profile names
  (`llvm-profdata show --binary-ids`, the same as `llvm-readelf -n`), not by name: two `unit_tests`
  from two directories in one folder replaced each other. **A rebuilt program**: a program is the path
  it ran from (`.qnx-coverage-builds` records each path's builds), `coverage.profdata` holds only
  the profiles of each program's latest build, and an earlier build's are kept, left out and said
  ("N profiles from an earlier build of X were left out; qnx-mac coverage clean removes them"); its
  copy goes. The design's "the runs in that directory accumulate" now holds per build: a rebuild
  with a condition changed (`i % 3` to `i % 5`) kept its function's hash, and the old counts were
  added to the new ones under a warning that said they weren't. A profile whose binary isn't in
  `binaries/` fails `coverage report` (exit 1, naming it and its build ID), as the design said; a run
  warns. Functions of one name and structure in two programs (two tests' `main`) still share one
  count: an indexed profile keys a function by its name and hash.
- **Profiles that can't be read** are said, not dropped: the receiver checks the raw header's
  version against Homebrew's `INSTR_PROF_RAW_VERSION`, and before each merge each profile is read
  with `llvm-profdata show` (kept in `.qnx-coverage-profiles`), so one from another LLVM or a damaged
  one is named in `warning` with why, and makes its run not `complete`; `llvm-profdata merge`'s own
  warnings are kept too.
- **The markers carry a nonce** that the run's script makes after the program's group is killed
  (`<token> coverage-begin <nonce>`, then `<token>.<nonce> ...`): a child that called `setsid()`
  can read the token in the script, and its fake markers made the real profiles be ignored. A second
  `coverage-begin` leaves the run's profiles out, with a warning.
- **Nothing is written on QNX while sending**: each file is gzipped twice (its size, then its data)
  instead of into `.qnx-mac-z` in the folder, where the program could leave a link.
- **The copy over SSH** lasts as long as its data keeps coming (60 s with nothing new,
  `QNX_MAC_COVERAGE_SSH_IDLE`, or an hour), not 120 s: QNX's `base64` sends about 0.4 MB of gzipped
  data a second, so 256 MB take about 11 minutes [tested: 20 MB in 108 s, 40 MB in 208 s, which
  failed before]. Files of at most 1 MB go first, and a copy that stops keeps the files that came
  whole.
- **Profile folders a daemon wrote again** are removed by the next run in the persistent VM, unless
  their run is still going (its token in `run.*/token` on the Mac), and by `vm start`.
- **Before the run**, a person's `LLVM_PROFILE_FILE` name that couldn't come back (another character,
  a leading dot, more than 255 bytes filled in, `%t`) and a coverage folder that can't be written are
  refused with 126, and the VM doesn't boot.
- **`cargo --json`'s `coverage.warning`** holds each run's warning, after its test binary's name.
- **The MCP server** removes `QNX_MAC_COVERAGE` from the environment of each `qnx-mac` it runs:
  exported, it turned coverage on for every `qnx_run`.

**After the re-audit** (2026-11-19, at `7ca090d`), what changed again, and why [tested: the same
suites, and `tests/cargo.sh --target`]:

- **A program's latest build is the file on disk**, not the last build that ran. At each merge (a
  run's, `coverage report`), each recorded program whose file is still there is read: another build
  ID than its latest recorded one (rebuilt, not run again: `make` rebuilt three tests that share a
  source and `ctest -R` ran one, whose shared function counted 10 new and 50 old), or older than one
  of its build's sources (`binaries/<build ID>/.sources`, from the copy's mapping: after an edit of
  the library, `cargo test --lib` rebuilds only the unit tests, and the integration test, not
  rebuilt, kept the old library's counts), leaves its profiles out, named with its path ("`<path>` was
  rebuilt since it last ran: run it again (or `qnx-mac coverage clean`)", "`<path>` is older than its
  source `<file>`: build it and run it again"), until it runs again. The owner chose the build-ID rule;
  the build ID alone can't see the Rust case, whose binary is the one that ran, so the sources' times
  are read too (make's rule). A program whose file is gone keeps its latest build. A program is its
  file's real path, links resolved: one binary run through a link and by its own path counted as two.
- **A binary without a build ID** (`-Wl,--build-id=none` overrides `qnx-clang`'s `--build-id=md5`)
  writes profiles that name no build, which are always merged: when a build of it replaces another,
  the run warns that their counts are added together and that the earlier copy was replaced.
- **After forged markers** the real collection's lines, whose nonce isn't the first begin's, fell
  through to the program's output: a one-shot run's `stdout` held the profiles in base64 (a daemon's
  begin always came first: the collection waits until the daemon closes the stderr it inherited).
  Every `<token>.<nonce> coverage-...` line, and the base64 lines of a file one announces, are now
  the collection's, whatever the nonce.
- **The nonce's limit**: a root process reads it. On QNX 8.0 in the persistent VM, a program (uid 0,
  as every program runs) spawned a shell that made a nonce as `collect_script` does and found it in
  that shell's memory through `/proc/<pid>/as` (`DCMD_PROC_MAPINFO`, then `pread`) [tested]. A
  daemon the program left can so forge markers that pass. Its impact is the program's own counts: the
  person's program under test can lie about its coverage, which it could also do by writing its
  counters itself; a forged profile is still checked (header, sizes, cap, names) and only written,
  never over another, into the coverage directory. Not redesigned, as the owner decided.
- **`cargo --json`'s `coverage.warning`** said the directory's messages two or three times: each
  run's warning ends with what its merge said of the directory, then the summary's said it again.
  `cargo-runner` now runs each program with `QNX_MAC_COVERAGE_SUMMARY_WARNING=0` (only with
  `--results`, cargo `--json`), which leaves the directory's summary out of the run's warning: the
  directory changes with each run, and cargo's summary says its state once, after the last.
- **Runs at once into one folder** (`ctest -j`): a run wrote its profiles, then recorded its
  binaries, and a merge read the builds file, then listed the profiles. Another run's merge in
  between took the new build's profile for one of a build no run recorded, which fails `coverage
  report`: a merge looping beside 60 runs of new builds saw 59 of them so [tested]. A run now records
  its binaries first, and a merge lists the profiles before it reads the builds: 0 of 120.
- **doctor's `coverage-runtime` line** said "built again at the next link" of a runtime that the
  next link couldn't build: offline with no sources here, or with `QNX_MAC_COVERAGE_SOURCES` in a raw
  format the build refuses (126). `coverage-runtime --check` now prints what a build would take
  (`build`, `fetch`, or `refused: <why>`), and doctor says that: the fetch from GitHub and what to set
  offline, or why the sources are refused.

What the build settled from [Not verified](#not-verified): a one-shot run brings the profiles back
through its own script after the program; `cargo test` through the wrapper, run on QNX, gave every
marked line's count (`even` 520, `odd-three` 175, `other` 345, `unused` 0); the `qnx-coverage`
preset configures and builds (`tests/cmake.sh`). Still not verified: profiles of more than a few
kilobytes, a Rust toolchain with another LLVM (refused), MC/DC, racing counters making a derived
count 0, real hardware.

