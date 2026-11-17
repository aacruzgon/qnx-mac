# Memory-error checking for QNX programs

Status: implemented (2026-11-15): `run --memcheck`, UBSan in the drivers, `cargo --memcheck`, the
MCP fields; README, "Finding memory errors". Revised the same day after an independent audit: see
[After the audit](#after-the-audit). Size: **medium** (QNX's librcheck behind `run
--memcheck` with its findings parsed and symbolised on the Mac, and UBSan in `qnx-clang`). This
document keeps the spike and the design; [What the implementation settled](#what-the-implementation-settled)
says where the implementation departs from it, and why.

A heap overrun, a double free or a leak in a QNX program shows up today, at best, as a crash and a
core. This document records what four tools do on QNX 8.0 in qnx-mac's VM, and designs around the two
that work with programs qnx-mac builds: **QNX's librcheck** and **Clang's UBSan**. **AddressSanitizer
doesn't work** with Clang-built code and the SDP's runtime, for a reason the spike pins down, and
neither Homebrew's LLVM nor Rust has a QNX runtime of its own.

## Contents

- [Sources and labels](#sources-and-labels)
- [Results at a glance](#results-at-a-glance)
- [librcheck](#librcheck)
- [AddressSanitizer](#addresssanitizer)
- [UBSan](#ubsan)
- [Rust](#rust)
- [Design](#design)
  - [`run --memcheck`](#run---memcheck)
  - [Findings: parsing and symbolising](#findings-parsing-and-symbolising)
  - [JSON output](#json-output)
  - [UBSan in the drivers](#ubsan-in-the-drivers)
  - [`qnx-mac cargo`](#qnx-mac-cargo)
  - [MCP](#mcp)
  - [What isn't offered: ASan](#what-isnt-offered-asan)
- [Implementation](#implementation)
- [Tests](#tests)
- [Documentation changes](#documentation-changes)
- [Risks](#risks)
- [Decisions for the owner](#decisions-for-the-owner)
- [Not verified](#not-verified)
- [What the implementation settled](#what-the-implementation-settled)
- [After the audit](#after-the-audit)

## Sources and labels

- **[tested]**: run on 2026-11-12 on this Mac (macOS 27.2.1, Homebrew LLVM 23.1.5, QEMU 11.1.3, rustc
  1.99.1), with qnx-mac at `ad2be77`, in QNX 8.0.0 (`2026/06/05-16:21:14EDT`): a persistent VM under a
  scratch `QNX_MAC_HOME` (1 GB, and 4 GB for ASan) and one-shot runs. Commands are given.
- **[docs]**: the SDP's documentation in `$QNX_TARGET/usr/help/eclipse/plugins` (`Bundle-Version:
  8.0.0.20241204`): *Programmer's Guide* (`com.qnx.doc.neutrino.prog`), pages *Using the librcheck
  library*, *Configuring librcheck for Memory Analysis*, *Controlling the level of checking*,
  *Specifying an error handler*, *Memory leaks*; and *System Security Guide*
  (`com.qnx.doc.security.system`), page *ASan and UBSan*. Also librcheck's own `MALLOC_HELP=1` output
  ("librcheck.so version 4.0.0") [tested], and Clang's command-line documentation for the flags used.
- **[search]**: a web search, 2026-11-12, summaries only.
- **[untested]**: designed, not run.

Nothing was disassembled or decompiled. The only look inside SDP binaries was their dynamic symbol
tables and `NEEDED` entries (`qnx-nm -D`, `qnx-readelf -d`), and assembly that `qcc -S` printed for
the spike's own source. No SDP header text is copied here.

The spike programs: [memerr.c](../../tests/memerr.c) (one heap, stack or global bug per mode; now in
`tests/`, with `realloc` and `threads` modes added), [ubcheck.c](../../tests/ubcheck.c) (one
undefined behaviour per mode; in `tests/` too) and [spikes/rmem.rs](spikes/rmem.rs) (the heap bugs in
unsafe Rust, and a leak; its leak is now a test in `tests/rust/tests/integration.rs`).

## Results at a glance

[tested] `memerr` built by `qnx-clang -g -O0`, unless the column says otherwise. "—" is a case not
run with that setting. The Clang ASan build was run in the `clean`, `overflow` and `uaf` modes; it
crashes in `main`'s prologue, before the mode is read, so the other rows follow from those.

| Bug | librcheck, preloaded only | librcheck with `MALLOC_CKACCESS=1 MALLOC_CKALLOC=1 MALLOC_DUMP_LEAKS=1` | ASan, SDP's GCC build | ASan, Clang build with the SDP's runtime |
| --- | --- | --- | --- | --- |
| overflow through `memset` (36 bytes into 32) | not reported | **reported at the `memset`**, with its stack | **heap-buffer-overflow**, with allocation stack | crashes before `main`'s first line |
| overflow by plain stores (16 bytes past 32) | — | reported late, at the next `free`, as a bad free, then `SIGABRT` | not run | crashes |
| write before a block (`p[-4]`) | — | librcheck's own `SIGSEGV` caught, reported, `SIGABRT` | not run | crashes |
| use after free (a read and a write) | not reported | **not reported** | **heap-use-after-free**, with free and allocation stacks | crashes |
| double free | `SIGABRT` (core kept) | **reported**, program continues | not run | crashes |
| free of an interior pointer | — | **reported**, and the block shows as a leak | not run | crashes |
| leak (3 blocks; a 4th still reachable) | not reported | **the 3 reported**, the reachable one not | not run | crashes |

UBSan (`ubcheck`, signed overflow, shift, null, out-of-bounds index, division by zero, misaligned
load): **all six caught** in trap mode (`SIGTRAP`, a core naming the check), and the five run in
runtime mode printed `file:line:col: runtime error: ...` with the SDP's `libubsan`.

Rust (`rmem`, built by `qnx-mac cargo build`): librcheck behaves as for C. ASan: rustc refuses the
target.

## librcheck

QNX's debug allocator, `librcheck.so`, is in the VM's image as `/system/lib/librcheck.so.1`, with the
`libunwind.so.8` it needs for stacks [tested: its load events name both]. It replaces `malloc` and
friends and the string and memory functions when preloaded [docs], so it needs no rebuild:

```sh
qnx-mac run --env LD_PRELOAD=librcheck.so --env MALLOC_FILE=- --env MALLOC_CKACCESS=1 \
  --env MALLOC_CKALLOC=1 --env MALLOC_DUMP_LEAKS=1 memerr double-free
```

```text
memerr: double-free
EV={9,1,2,0xd6b2,ERR,1441809,merrno=8,loc={fn=free,bt={0x3e48f65bf8,0x3e48f65a0c}},dh={uptr=0x595ae419f0}}
memerr: double-free: reached the end
qnx-mac: exit status 0 after 0.4s
```

**Options** [docs, and `MALLOC_HELP=1` tested]: `MALLOC_FILE` (a file, or `-` for standard output),
`MALLOC_CKACCESS` (check the pointers given to string and memory functions against heap blocks),
`MALLOC_CKALLOC` (check the pointers given to `free` and `realloc`), `MALLOC_DUMP_LEAKS` (find leaks at
exit by scanning memory for pointers, conservatively), `MALLOC_ACTION` (0 continue, the default; 1
abort; 2 exit; 3 core; 4 stop the thread), `MALLOC_START_TRACING` (log every allocation, which gives
leaks their allocation stack), `MALLOC_EVENTBTDEPTH` and `MALLOC_TRACEBTDEPTH` (stack depth, default
5), `MALLOC_VERBOSE`, `MALLOC_HELP`.

**Where reports go** [tested]: an event stream in the format QNX's IDE reads (`APPSTREAM={...}`, then
`EV={<seq>,...,<kind>,<pid>,<fields>}` lines, each followed by a line `E`), to `MALLOC_FILE`.

- `LIB` events give each module's load address and text size: `type=load,lib={file="/proc/boot/libc.so.6",text=0x3b5c6a4000,sz=682520}`.
- `ERR` events: `merrno=<n>`, the function (`fn=memset`), a stack of return addresses (`bt={...}`) and
  the block (`dh={uptr=...,fn=malloc,sz=40,usz=32,...}`: its allocator, its block and user sizes).
- `LEAK` events: the block; with `MALLOC_START_TRACING=1`, also its allocation stack.
- With `MALLOC_VERBOSE=1` each error also has `merrstr`, librcheck's own text: code 8 is "data area is
  not in use (can't be freed or realloced)", 10 "pointer points to heap but not to a user writable
  area". The codes aren't listed in the documentation; 13 (an interior pointer freed) and 15 (a
  signal inside librcheck) were seen without text.
- With `MALLOC_FILE=/data/rc.events` the program's standard output held only its own lines, and the
  file the events [tested]. But `MALLOC_VERBOSE=1` prints its settings (`MALLOC_VERBOSE=1`,
  `MALLOC_EVENTFILE="/data/rc.events"`, ...) to standard error at start, and `info: rcheck, dumping
  memory leaks...` at exit, whatever `MALLOC_FILE` says [tested].

**Stacks are symbolised on the Mac** [tested]: the `bt` addresses, minus the program's `text` base
from its `LIB` event, given to Homebrew's `llvm-symbolizer --obj=memerr`:

```text
0x2f1309bde8  write_past  memerr.c:16
0x2f1309bb10  main        memerr.c:28
0x2f1309ba0c  _start      .../lib/c/startup/aarch64/crt1.S:81
```

**The first error as a core** [tested]: with `MALLOC_ACTION=1` the overflow aborted at once, `run`
kept the core (`core.id` in its JSON), and `qnx-mac core show` gave the whole stack with source lines,
librcheck's frames included:

```text
  #4  _check_data_validity (data=..., len=36, ...) at .../lib/ptrcheck/memory.c:115
  #5  debug_memset (...) at .../lib/ptrcheck/debug_string_functions.c:447
  #6  memset (...) at .../lib/ptrcheck/string_wrappers.c:219
  #7  write_past (p=... "", n=36) at memerr.c:16
  #8  main (argc=2, argv=...) at memerr.c:28
```

`#2` names the error type, `RCHECK_ERROR_TYPE_OUT_OF_BOUNDS`.

**What it can't see** [tested]: a use after free; a plain store past a block until a later `free`
trips over the damage (then reported as a bad free, at the wrong place); anything on the stack or in
globals (it is a heap checker [docs]; not run). It checks blocks, not bytes: a block's slack (40
bytes for 32 asked) absorbs small overruns by stores.

**It works in both kinds of run** [tested]: a one-shot boot's image has it too (a double free
reported the same way).

## AddressSanitizer

**The SDP has an ASan runtime, from GCC 12** [tested]: `aarch64le/lib/libasan.so.8` (also
`liblsan.so.0`, `libubsan.so.1`, and static copies under `lib/gcc/12.2.0`). It needs
`libstdc++.so.6`, `libm.so.3`, `libc.so.6` and `libgcc_s.so.1` (`qnx-readelf -d`). Neither it nor
`libstdc++.so.6` is in the VM's image.

**The SDP's own way works**, with conditions [tested]:

- `ntoaarch64-gcc -fsanitize=address` (in the container) links it; `qcc -Vgcc_ntoaarch64le
  -fsanitize=address` didn't (`undefined reference to '__asan_init'`) until given `-lasan`, although
  the *ASan and UBSan* page says it links automatically.
- In a 1 GB VM it stops at once: "This sanitizer needs at least 3G of RAM." In a 4 GB VM (QNX saw
  `FreeMem:3887MB/4096MB`; QEMU's process stayed under 400 MB resident on the Mac): "This sanitizer is
  not compatible with enabled ASLR. To disable ASLR, please try "on -ad <program>"".
- Under `on -ad`, with the two libraries copied to `/data/lib` and `LD_LIBRARY_PATH=/data/lib`, it
  reported the overflow and the use after free fully, with allocation and free stacks, as
  module-and-offset frames (`(/data/memerr-gcc-asan+0x1340)`): there is no symbolizer on QNX, so they
  need symbolising on the Mac as librcheck's do.

**Clang's code can't use that runtime** [tested]:

- Clang refuses ASan for QNX targets: `--target=aarch64-unknown-qnx` (and `aarch64-unknown-nto-qnx800`)
  gives "unsupported option '-fsanitize=address' for target".
- qnx-clang compiles with `--target=aarch64-unknown-none-elf`, for which Clang accepts
  `-fsanitize=address`, with the generic AArch64 layout: shadow memory at `addr >> 3` plus
  `0x1000000000` (`mov x8, #68719476736` in `clang -S`).
- QNX's GCC uses `0x300000000` (`mov x2, 12884901888` in `qcc -S` of the same file), and the runtime
  agrees: the overflow's shadow bytes were at `0x3025c0170` for heap address `0x12e00ba0`.
- Both use the same entry points (`__asan_init`, `__asan_version_mismatch_check_v8`,
  `__asan_register_elf_globals`, `__asan_report_load4` are all in `libasan.so.8`'s dynamic symbols), so
  a Clang object links with `-lasan` without complaint. Run under `on -ad` in the 4 GB VM, it died
  in every mode, `clean` included: "AddressSanitizer: SEGV on unknown address 0x00100001036c" at
  `memerr.c:21`, `main`'s first line. That address is the stack pointer `0x81b60` shifted by 3, plus
  Clang's `0x1000000000`: `main` poisoning its stack frame's shadow where the runtime mapped none.
- `-fsanitize-address-outline-instrumentation` (documented) turns the loads and stores into calls,
  which use the runtime's own layout, but the stack poisoning stays inline with Clang's offset
  (`clang -S`: one `0x1000000000` left, in `main`'s prologue), and it crashed the same way.
- Making Clang use `0x300000000` would take an internal LLVM option (`-mllvm`), which the
  documentation doesn't describe. Not tried, by the rules of this spike.

**Homebrew's LLVM has no QNX runtime** [tested]: `lib/clang/23/lib/` holds only `darwin/`
(`libclang_rt.asan_osx_dynamic.dylib` and others). A QNX runtime would have to be built from
compiler-rt's sources against the SDP; a search found no QNX port in compiler-rt's
`sanitizer_common` [search, inconclusive]. That build was not attempted: it is a download of LLVM's
sources and likely a port, not a configuration.

So: **ASan is possible only for programs built by the SDP's GCC**, in a VM of at least 3 GB, with ASLR
off and two libraries deployed. qnx-mac builds with Clang, so this design doesn't offer it
([decision 3](#decisions-for-the-owner)).

## UBSan

**Trap mode needs no runtime** [tested]. Compiled with qnx-clang's flags plus `-fsanitize=undefined
-fsanitize-trap=all` (by calling Clang with `qnx-clang --print-compile-flags`, since the driver
refuses the flag today: "qnx-clang: -fsanitize=undefined is not supported yet"), and linked by
`qnx-clang`: no `__ubsan_` symbol is undefined, and the six bugs each ended with `SIGTRAP` (133) and a
kept core; `clean` exited 0. `core show` names the check:

```text
  #0  __clang_trap_msg$Undefined Behavior Sanitizer$Array index out of bounds () at ubcheck.c:22
  #1  main (argc=2, argv=...) at ubcheck.c:22
```

At `-O0` the line is exact. At `-O1` the check's name was right but the line wasn't (24 for the
bug on 22), with or without `-fno-sanitize-merge`. It costs little: `ubcheck.o` at `-O2` grew from 634
to 850 bytes of text.

**Runtime mode works with the SDP's `libubsan`** [tested]: Clang's `-fsanitize=undefined` calls seven
`__ubsan_handle_*` functions here, all in GCC 12's `libubsan.so.1`; linked with `-lubsan` and run
with `libubsan.so.1` and `libstdc++.so.6` beside it:

```text
ubcheck.c:19:54: runtime error: signed integer overflow: 2147483647 + 1 cannot be represented in type 'int'
ubcheck.c:22:46: runtime error: index 4 out of bounds for type 'int[4]'
ubcheck.c:24:84: runtime error: load of misaligned address 0x003b34045c01 for type 'int', which requires 4 byte alignment
```

The program carries on after each (exit 0). `qnx-mac run --file libubsan.so.1 --file libstdc++.so.6
ubcheck-rt shift` delivered the libraries in the persistent VM (2.7 s with the 18.6 MB
`libstdc++.so.6`) and in a one-shot boot.

C++ (`vptr`, `function`) was not tried; Clang's checks that need type information use the C++
runtime's, and GCC's `libubsan` expects libstdc++'s while qnx-mac programs use libc++.

## Rust

[tested] `qnx-mac cargo build` of [spikes/rmem.rs](spikes/rmem.rs) (10 s), then `run` with librcheck
as above:

- `std::ptr::write_bytes` 36 bytes into a 32-byte allocation: reported at `memset` (merrno 10).
- A double `dealloc`: reported (merrno 8).
- Three `Vec`s passed to `mem::forget`: three leaks, from `calloc` and `malloc`.
- A write after `dealloc`: not reported, as in C.
- Stacks were one frame deep for Rust code (C's had two or three).

Rust's allocator calls the C library's `malloc`, which is why preloading works. ASan:
`RUSTC_BOOTSTRAP=1 rustc -Zsanitizer=address --target aarch64-unknown-qnx` says "address sanitizer is
not supported for this target"; the target's specification lists no sanitizers. UBSan has no Rust
equivalent (debug builds check overflow themselves). C code in a Rust crate, built by the `cc` crate
through qnx-clang, would get UBSan from the same driver flags [untested].

## Design

### `run --memcheck`

```text
qnx-mac run --memcheck[=report|abort] [--memcheck-stacks] [options] <program> [args...]
```

`--memcheck` (= `report`) runs the program with librcheck and reports what it found after the
program ends. qnx-mac sets, on QNX only:

| Variable | Value | Why |
| --- | --- | --- |
| `LD_PRELOAD` | `librcheck.so`, before any `LD_PRELOAD` the user gave with `--env` | the checker |
| `MALLOC_FILE` | `<the run's directory>/memcheck.events` | keeps the program's output clean |
| `MALLOC_CKACCESS`, `MALLOC_CKALLOC` | `1` | the overruns through string functions and bad frees |
| `MALLOC_DUMP_LEAKS` | `1` | leaks at exit |
| `MALLOC_VERBOSE` | `1` | the error texts (`merrstr`) |
| `MALLOC_ACTION` | `0`, or `1` with `--memcheck=abort` | `abort` stops at the first error, leaving a core whose stack `core show` gives in full |

- `--memcheck-stacks` adds `MALLOC_START_TRACING=1`, for leaks' allocation stacks. Not the default:
  it logs every allocation (47 lines for the 4-allocation spike), which grows with the program.
- The user's own `--env MALLOC_...` wins over qnx-mac's.
- librcheck's verbose lines on standard error (the settings at start, `info: rcheck, dumping memory
  leaks...` at exit) are removed from `stderr` by exact match, so that the program's own error output
  is what is shown ([risk](#risks)).
- After the program ends, the events file comes back to the Mac: over the run's SSH connection in the
  persistent VM, as cores do; over the console in a one-shot boot, as cores do, capped at 1 MB.
- The exit status is the program's, as always. `--memcheck-status <n>` (an idea from Valgrind's
  `--error-exitcode`) makes a run with findings, whose program exited 0, exit `n` instead, for CI
  ([decision 2](#decisions-for-the-owner)).

Output after the usual status line:

```text
qnx-mac: exit status 0 after 0.7s
qnx-mac: memcheck found 1 error and 3 leaks (303 bytes)
  error: memset past the end of a 32-byte block from malloc: pointer points to heap but not to a user writable area
    #0 write_past at memerr.c:16
    #1 main at memerr.c:28
  leak: 100 bytes from malloc (no stack: use --memcheck-stacks)
  ...
```

### Findings: parsing and symbolising

`libexec/qnx-mac/memcheck.pl` [untested]:

1. Reads `EV={...}` lines; keeps `LIB` loads (module path, text base, size), `ERR` and `LEAK`.
2. Maps each stack address to a module by the text ranges, and the module to a file on the Mac: the
   program (and `--file` libraries) from the run, QNX's libraries by name from the target files
   (`/proc/boot/libc.so.6` → `aarch64le/lib/libc.so.6`), as `core` already does for GDB.
3. Runs one Homebrew `llvm-symbolizer` per module for all its addresses (return addresses minus one,
   so a frame names the call's line), with inlined frames.
4. Drops librcheck's own frames.

### JSON output

`run --json` gains `memcheck` (null without `--memcheck`):

```json
"memcheck": {
  "tool": "librcheck", "mode": "report",
  "errors": [{
    "code": 10, "message": "pointer points to heap but not to a user writable area",
    "function": "memset",
    "block": {"address": "0x3b5c7519f0", "bytes": 32, "allocated_by": "malloc"},
    "stack": [{"address": "0x2f1309bde8", "function": "write_past", "file": "memerr.c", "line": 16,
               "library": null}]
  }],
  "leaks": [{"address": "0x262b1499f0", "bytes": 100, "allocated_by": "malloc", "stack": []}],
  "error_count": 1, "leak_count": 3, "leaked_bytes": 303,
  "events_omitted": 0, "error": null
}
```

- `bytes` is the size asked for (`usz`), not the block's.
- At most 100 errors and 100 leaks are listed; `events_omitted` counts the rest.
- `error` says why there is nothing to report when the events couldn't be read (the program was
  killed, the file was over the cap).
- With `--memcheck=abort`, `core` is set as for any crash.

UBSan's runtime-mode lines on standard error become `ubsan` (null when there are none):
`[{"file":"ubcheck.c","line":19,"column":54,"message":"signed integer overflow: ..."}]`. A trap shows
in `core show --json` as `ubsan_check` on the faulting thread (`"Array index out of bounds"`), from the
`__clang_trap_msg$...` frame.

### UBSan in the drivers

- `qnx-clang` and `qnx-clang++` accept `-fsanitize=` with `undefined` and its documented checks
  (Clang's list: `alignment`, `bool`, `bounds`, `enum`, `float-cast-overflow`,
  `integer-divide-by-zero`, `nonnull-attribute`, `null`, `pointer-overflow`, `return`,
  `returns-nonnull-attribute`, `shift`, `signed-integer-overflow`, `unreachable`, `vla-bound`, and
  the groups that contain only these), `-fno-sanitize=`, `-fsanitize-trap=`, `-fsanitize-recover=`,
  `-fno-sanitize-recover=`, `-fsanitize-merge`, `-fno-sanitize-merge`.
- Without `-fsanitize-trap`, a link adds `-lubsan` (the SDP's), as the QNX page says `qcc` does; with
  `-fsanitize-trap=all`, nothing.
- `vptr` and `function` are refused for now ("not supported with QNX's libubsan, which expects
  libstdc++"), until tried; `-fsanitize=undefined` in C++ leaves them out rather than failing.
- `-fsanitize=address`, `thread`, `memory`, `leak`, `hwaddress` are refused with the reason and the
  way out: "AddressSanitizer isn't available for programs built with Clang for QNX (QNX's runtime
  uses a different shadow layout); use qnx-mac run --memcheck, QNX's heap checker".
- `--print-compile-flags` is unchanged (the flags are the user's, not the driver's).
- `qnx-mac run`, seeing `libubsan.so.1` in the program's `NEEDED`, copies it and `libstdc++.so.6` from
  the target files with the program, as `--file` does. In the persistent VM it keeps them in
  `/data/qnx-mac/lib`, keyed by checksum, so the 18.6 MB isn't copied on every run; a version is
  removed once it has gone unused for 30 days, as the log's reader is (docs/design/log.md).
- The CMake toolchain file and `qnx-mac cargo` need nothing: the flags pass through.

### `qnx-mac cargo`

`qnx-mac cargo run|test --memcheck[=...]` passes the option to the runner, which passes it to every
`run`; `--json`'s per-run results carry `memcheck`. A test binary with findings is a failure only with
`--memcheck-status`. ASan isn't offered (rustc refuses the target).

### MCP

No new tools; fields on existing ones, as [docs/mcp.md](../mcp.md) prefers:

- `qnx_run`, `qnx_cargo_test`: `memcheck?` (`off`, the default; `report`; `abort`) and
  `memcheck_stacks?`; the result carries `memcheck` and `ubsan`. The description says what librcheck
  can't see (use after free, plain stores), so a clean result isn't read as proof.
- `qnx_build`: the UBSan flags above join the [allowlist](../mcp.md#build-arguments).
- `qnx_core_show`: `ubsan_check`.
- Not opt-in: they change how a program the model may already run is run.

### What isn't offered: ASan

Not in this design, with the evidence [above](#addresssanitizer). It would become possible if:

1. LLVM learned QNX's shadow layout for AArch64 (an upstream change to Clang's driver and
   AddressSanitizer pass), after which Clang's code could use the SDP's `libasan.so.8`; or
2. a compiler-rt built for QNX existed (a port, as far as the search shows).

Separately, qnx-mac could **run** programs that the SDP's GCC built with ASan
([decision 3](#decisions-for-the-owner)): `run` would deploy `libasan.so.8` and `libstdc++.so.6`, start
the program under `on -ad`, and need a VM of at least 3 GB (`vm start --memory 4G`, a new option;
QEMU's `-m` is fixed at 1 GB today), then symbolise the module-and-offset frames as for librcheck.

## Implementation

- `bin/qnx-mac`: `--memcheck`, `--memcheck-stacks`, `--memcheck-status` in `run` (both back ends), the
  environment, fetching the events file, the stderr filter, `memcheck` and `ubsan` in the result,
  usage text; the sanitizer libraries' deployment.
- `libexec/qnx-mac/vm-run.pl` and `watch-console.pl`: bring the events file back.
- `libexec/qnx-mac/memcheck.pl` (or a module, `Memcheck.pm`, shared by both back ends like
  `RunResult.pm`): parsing, symbolising, JSON.
- `libexec/qnx-mac/qnx-clang`: the sanitizer flags, `-lubsan`, the refusals.
- `CoreStore.pm`/`core-store.pl`: `ubsan_check`.
- `cargo-runner`, `cargo-summary.pl`: pass `--memcheck`, report it.
- MCP: the fields, goldens, `docs/mcp.md`.

## Tests

On the host [untested]:

- `tests/driver-args.sh`: `-fsanitize=undefined` (and a sub-check, and `-fsanitize-trap=all`) is
  accepted; trap mode leaves no undefined `__ubsan_` symbol; runtime mode's binary needs
  `libubsan.so.1`; `address`, `thread`, `vptr` are refused with their messages; `--print-compile-flags`
  unchanged. Each case fails against today's driver, which refuses every `-fsanitize`.
- A parser test with recorded event text (the spike's, which holds only addresses, sizes and QNX
  library paths) and a program built by the test with `qnx-clang -g`: errors, leaks, stacks
  symbolised to the test program's lines, librcheck frames dropped, the 100-entry cap, a truncated
  file.
- `tests/run-host.sh`: with fake ssh and QEMU, `--memcheck` sets the variables (recorded by the fake),
  keeps a user's `LD_PRELOAD` after `librcheck.so`, fetches the events file, filters the verbose
  lines and nothing else, gives the JSON; `--memcheck-status`.

On QNX, in `tests/target-tests.sh` [untested]: `memerr.c` and `ubcheck.c` moved to `tests/`; in
both kinds of run, `--memcheck` reports the `memset` overflow, the double free and three leaks with
symbolised stacks, and nothing for `clean`; `--memcheck=abort` leaves a core whose `core show` reaches
`write_past`; UBSan trap and runtime modes report each bug. `tests/rust` gains a leak test run with
`qnx-mac cargo test --memcheck`. MCP end-to-end: one `qnx_run` with `memcheck: report`.

## Documentation changes

- `README.md`: Commands (`run --memcheck`), a section "Finding memory errors" (librcheck's reach and
  limits, UBSan's two modes, why there's no ASan), the driver flags under "Compiler drivers".
- `skills/qnx-mac/SKILL.md`: when to use `--memcheck` and UBSan, and that a clean librcheck run
  doesn't rule out a use after free.
- `AGENTS.md`: the new files; that `memcheck` and `ubsan` are interfaces like the rest of `run
  --json`; that the events file, like a core, may hold the program's data and isn't kept.
- `docs/mcp.md`: the fields.

## Risks

- **librcheck's event format is the IDE's, not documented** for other readers; an SDP update could
  change it. The parser should keep unknown events and fields, and fall back to reporting the raw
  lines in `error`.
- **The stderr filter** removes exact lines librcheck prints; a program printing the same line would
  lose it. Without `MALLOC_VERBOSE`, there is no filter but no error text either.
- **librcheck changes the program**: its allocator's checks are slow ("too great ... for a production
  system" [docs]), and timing-sensitive code may behave differently.
- **False comfort**: librcheck misses use after free and late-reports plain overruns; the output and
  the docs must say so.
- **`libstdc++.so.6` is 18.6 MB**, copied once per VM for UBSan's runtime mode, and into each
  one-shot image that needs it.

## Decisions for the owner

1. **Default `--memcheck` mode**: `report` (continue, find everything, recommended) or `abort` (stop
   at the first error with a core).
2. **Findings and the exit status**: the program's status always, with an opt-in `--memcheck-status
   <n>` (recommended), or a non-zero status whenever there are findings.
3. **ASan**: not offered (recommended); or support running programs built with the SDP's GCC and
   ASan (`vm start --memory`, `on -ad`, the libraries), a small addition that qnx-mac can't build for
   itself; or invest in an upstream LLVM change for QNX's shadow layout.
4. **UBSan's default**: runtime mode, as `qcc` does, with messages and the program continuing
   (recommended); or trap mode, which needs no 18.6 MB library.

## Not verified

Settled by the implementation, on 2026-11-14 and 15 in QNX 8.0.0 (persistent VM and one-shot runs, a
scratch `QNX_MAC_HOME`), with Homebrew LLVM 23.1.5 and rustc 1.99.1 [tested]:

- Every design element above: `tests/memcheck.sh`, `tests/run-host.sh`, `tests/driver-args.sh`,
  `tests/cargo.sh`, the MCP tests, and `tests/memcheck.sh --target` on QNX in both kinds of run.
- **Stack and global bugs**: `memerr stack` and `memerr global` under `--memcheck`: nothing reported,
  as expected of a heap checker.
- **`realloc` errors**: a `realloc` of a freed block is code 8 in `realloc`; of an interior pointer,
  code 13 (and the block shows as a leak); an overrun through `memset` of a block from `realloc`
  names `realloc` as its allocator.
- **Threads**: an overrun in each of 3 (and 4) threads, each reported with its thread number (the
  event's second field) and its stack through `__thread_entry`; leaks from threads are found.
- **C++ `new`/`delete` mismatches**: for `int`, **not reported**: `new[]` freed with `delete`,
  `malloc` with `delete`, `new[]` with `free` all pass, since they reach the same `malloc` and `free`.
  For a type with a destructor, `new[]` freed with `delete` **is** reported (the audit found it, and
  it was run again): the array's count comes first, so `delete` frees a pointer into the block (code
  13), and the block shows as a leak. A double `delete` is reported, as a double free; leaks from
  `new` are reported, allocated by `malloc`.
- **UBSan with C++**: runtime mode reports in C++ as in C (`tests/ubcheck.c` built as C++). `vptr`
  stays refused. `function` turned out to be the C problem too (below).
- **UBSan through Rust's `cc` crate**: `CFLAGS_aarch64_unknown_qnx="-fsanitize=undefined
  -fsanitize-trap=all"` builds and runs as is; runtime mode also needs `RUSTFLAGS="-C
  link-arg=-lubsan"`, because rustc links with `-nodefaultlibs`, under which the driver, like QNX's
  GCC (compared: `ntoaarch64-gcc -v -fsanitize=undefined -nodefaultlibs` links no `-lubsan`), adds
  no runtime. The program then ran on QNX with the runtime installed by `run`.
- **librcheck's overhead**: a loop of `malloc`, `memset`, `free` and `snprintf` took 0.017 s for
  10,000 rounds without librcheck and 19 s with `--memcheck` (about 1,000 times); `MALLOC_CKACCESS=0`
  brought it to 0.034 s for 2,000 rounds against 0.011 s (3 times). 200,000 rounds didn't finish in
  300 s. "The other settings cost nothing measurable" held only for that loop's few live blocks: the
  audit showed that `MALLOC_CKALLOC` costs as much, and that both grow with the number of live blocks
  ([After the audit](#after-the-audit)). (QEMU emulates the CPU, so these are ratios, not
  real-hardware times.)

Still not verified:

- GCC-built ASan's double free, leaks (LeakSanitizer), stack and global modes: only the overflow and
  use after free were run.
- Whether compiler-rt has any QNX support upstream: the search was inconclusive.

## What the implementation settled

Where the implementation departs from the design above, and why [tested]:

- **`MALLOC_ACTION` is set only for `--memcheck=abort`.** With it set, to any value, 0 (the default)
  included, librcheck leaves the `bt` stacks out of its `ERR` events, and prints `MALLOC_WARN=<n>`
  and `MALLOC_FATAL=<n>` among its settings. So report mode leaves it unset, and abort mode's errors
  have no stack in the events: the core's stack (`core show`) is the stack there.
- **The per-call events are left out on QNX.** With `MALLOC_START_TRACING=1` librcheck logs an
  `ALLOC` or `FREE` event per call; a `LEAK` event then carries its own allocation stack, so the
  run's script drops those, and the `E` lines, with `grep` before the file travels. The cap is on
  what remains: 1 MB over the console in a one-shot boot, as designed, and 16 MB over SSH in the
  persistent VM (the design gave none there; SSH is fast, but the parser holds the file in memory). A
  cut file still gives the findings of its part, with `truncated` and `error` saying so.
- **The events file sits next to the run's directory** (`/tmp/<token>.memcheck`), not in it: the run's
  command removes its directory when the program ends, before `vm-run.pl` copies the file. A timeout
  keeps it, so the errors found until then are reported; an interrupt removes it.
- **The variables are the program's alone.** In a one-shot boot they are set by `/system/bin/env` as
  the shell becomes the program (the process id, which names a core, stays), so that the shell that
  records the process id doesn't load librcheck; in the persistent VM, assignments before the command.
- **The stderr filter's lines are computed from the settings**: `NAME=value` for each `MALLOC_`
  setting, `MALLOC_EVENTFILE="<file>"` and `MALLOC_TRACEFILE="<file>"` for `MALLOC_FILE`,
  `MALLOC_TRACING=1` for `MALLOC_START_TRACING=1`, `MALLOC_WARN` and `MALLOC_FATAL` for
  `MALLOC_ACTION`, and `info: rcheck, dumping memory leaks...`. librcheck prints its settings in
  every process that loads it (a child started with `system()` printed them twice more), so the
  lines are removed wherever they come, not only at the start. In a one-shot run without `--json`,
  standard output shares the console with standard error and is filtered too.
- **`-fsanitize=undefined` leaves out `function`, in C as in C++.** Clang 23's undefined group has
  `function` for C too; its handler, `__ubsan_handle_function_type_mismatch`, isn't in GCC 12's
  `libubsan` (which has only the `_v1` variant), so any program with an indirect call failed to link.
  The driver adds `-fno-sanitize=function` after the user's flags and refuses `-fsanitize=function`.
  `vptr` isn't in the group for this target at all; it is refused when named. `builtin` and
  `local-bounds` join the accepted checks (both in Clang's group; `local-bounds` always traps).
- **UBSan's reports are coloured on a terminal**, a one-shot run's console: the parser takes the
  escape sequences out before reading them.
- **More fields** than the design's JSON: on errors `signal` (for librcheck's code 15, a signal
  inside it), `pid` and `thread`; on the object `stacks`, `complete` (whether the program exited
  normally, so that leaks were looked for), `truncated`, `unparsed_events` and `status_applied`.
- **`cargo` passes a failing test binary's status through**: with `--memcheck-status 7`, `cargo test`
  exits 7, not 101.
- **MCP**: `qnx_build`'s allowlist already took `-fsanitize=` lists; it gains the bare
  `-fsanitize-trap`, `-fsanitize-recover` and `-fsanitize-merge`.

## After the audit

An independent audit of the branch (2026-11-15) ran its own programs on QNX in both kinds of run and
found where the implementation said untrue things. What changed, each run again on QNX 8.0 [tested]
unless marked:

- **A crash under `--memcheck`** (a null dereference, `raise(SIGSEGV)`): librcheck's handler records
  the signal as an error (code 15, `signal received`, with `signo` and the stack where it came, from
  libc's signal stub), closes its events with `ENDAPPSTREAM` without looking for leaks, and ends the
  program with `SIGABRT`, so a run said 134. While it walks the stack, librcheck also checks its own
  unwinder, libunwind, and reported 53 errors (code 3, in `strlen`, `strcmp`, `memcpy`, with stacks
  through `elf_map_image`, `_Uelf64_load_debuginfo` and `dl_iterate_phdr`) for a null dereference and
  81 for `raise`; the real one came last, past the 10 the text shows, and `complete` was true. Now:
  - the run reports the program's own signal: when the program ended by `SIGABRT` and the first
    process's events have a code-15 error with another signal, the status is 128 + that signal (139),
    `signal` its name, `signal_source` `memcheck`, and `memcheck.signal` and `ended_by_signal`
    (`SIGABRT`) say so; the status line reads `exit status 139 (SIGSEGV, caught by librcheck, which
    ended the program with SIGABRT)`. A program's own `abort()` stays 134;
  - an error whose stack reaches libunwind or `libubsan.so.1` before any frame of the program or its
    `--file` files (QNX's libc, the dynamic linker and librcheck are passed over) is left out of
    `errors` and `error_count`, and counted in `internal_error_count`; a signal is always kept;
  - signal errors are listed first, `complete` is false after one, and `incomplete_reason` says why;
  - the signal's stack starts at libc's signal stub, the handler's return address; the next address
    is the interrupted instruction, now looked up as it is (the first was, before);
  - after `raise`, librcheck's unwinder fails and it prints `error: rcheck, in backtrace_populate:
    unw_backtrace failed ... with errno (2) - assuming no unwind tables and disabling backtracing`,
    `MALLOC_TRACEBTDEPTH=0` and `MALLOC_EVENTBTDEPTH=0`: the stderr filter takes those out, the first
    by a pattern that allows any errno, the others exactly. That stack is then empty.
- **UBSan with `--memcheck`**: libubsan's search for the program's binary (`FindPathToBinary`,
  `internal_open`) gave 4 errors of the same kind; left out the same way.
- **Stack depth**: librcheck's default of 5 frames often stopped in Rust's allocator or in libc's
  `free`. qnx-mac sets `MALLOC_EVENTBTDEPTH=20` and `MALLOC_TRACEBTDEPTH=20` (a user's `--env` wins):
  a Rust leak's stack reaches `integration.rs:13` at frame 11, and the underflow found in `free`
  reaches `main`. The text shows 8 frames; when the first frame of the person's own code is further in
  (past frames whose file is under a Rust toolchain's `library/`, or whose function is `std::`,
  `alloc::`, `core::` or `__rustc::`'s), the frames before it are left out but the first two.
- **`--memcheck=leaks`** (the owner's decision): `MALLOC_CKACCESS=0` and `MALLOC_CKALLOC=0`. librcheck
  then still finds leaks, but nothing else: a double free went to QNX's allocator, which aborted the
  program (134, no error reported). In QEMU, a 10,000-node list took 0.005 s plain, 0.033 s with
  `leaks` and 2.1 s with `report`. The audit's measurements, which the README quotes, show why:
  both checks look through every live block on each call, so a program holding many blocks becomes
  quadratic (a list of 5,000, 10,000 and 20,000 nodes: 0.56, 3.2 and 16 s; 0.093 s for 20,000 with
  both off). `report` stays the default, with both checks on.
- **Inlined memory functions** (the owner's decision): Clang writes a `memcpy` or `memset` of a
  constant size inline even at `-O0`, and librcheck sees only calls: `memcpy(p, "...", 16)` into a
  10-byte block was found only with `-fno-builtin`. The docs say to build with it; a `report` run that
  found no errors prints a one-line `hint` and sets `memcheck.warning` (the trace summary's `warning`
  is the pattern). Build flags are never changed.
- **`ubsan` only for UBSan programs**: a program's own `file:line:col: runtime error:` line became an
  `ubsan` report. The reports are now read only when the program or a `--file` file has `NEEDED
  libubsan.so.1` (`RUNTIME_UBSAN` from `runtime_libraries`, `QNX_MAC_UBSAN` for the helpers).
- **The table of what librcheck finds** was corrected: inlined `memcpy`/`memset` aren't seen; a
  leaked block of about 500 KB or more isn't reported (600,000 bytes wasn't; the audit saw 250,000
  reported and 500,000, 1 MB and 50 MB not); a plain store past a block is seen at best at a later
  `free` (16 bytes past a 32-byte block were found at the next block's `free`; the audit's 32 stores
  past a 32-byte block, then `free`, gave nothing) and may never be; a use after free through
  `memset` is found (`data area is not in use`); `new[]` freed with `delete` is found for a type with
  a destructor; a one-shot run's timeout reports nothing, since its events come only after the
  program ends.
- **MCP**: `memcheck` was returned whole, up to 87 KB for a crash, past the clients' limits. The
  server now lists at most 16 errors and leaks together, errors first, 8 frames per stack, under 32
  KiB in the worst case, with `server_omitted` saying what it left out; the counts stay those of all.
- **Smaller ones**: a `LEAK` event with neither size nor allocator, which librcheck gives for a block
  whose header an overrun damaged, is an error (`a damaged block`, code null), not a leak of 0 bytes
  [the audit saw it; not reproduced here in four tries, so the parser's case is a recorded leak with
  those fields taken out]; a forked child's errors are symbolised with the program's modules (it has
  no `LIB` events of its own), and its leaks, which librcheck doesn't report (55 bytes leaked in the
  child: none), are documented; `--memcheck=abort --no-core` no longer mentions a core; file and
  function names are printed with control characters escaped; "and 110 leaks more" reads "and 110
  more leaks"; `object-size` (in Clang's undefined group from `-O1`), `unsigned-integer-overflow` and
  `float-divide-by-zero` are accepted, each reported on QNX in runtime mode and trapping in trap mode,
  and the refusal of an untried check says that it hasn't been tried; Clang's trap message for both
  shift checks names the exponent, so `ubsan_check` names both.
- **Test gaps** the audit's deliberate breaks showed, now covered (each new case was checked to fail
  with its fix reverted): the gzip size check of the events over the console, the removal of the
  events file after a failed copy over SSH, a user's own `--file libubsan.so.1` winning (by its
  content), `complete` taken from the program's process, not a child's; and a crash, a fork and UBSan
  under `--memcheck`, on QNX in both kinds of run.
