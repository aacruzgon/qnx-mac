# Upstream report: Rust backtraces on QNX SDP 8.0

Status: **draft, not posted.** The owner reviews it, and decides whether and where to post it.
Nothing has been posted, forked or pushed.

What it reports: on `aarch64-unknown-qnx` (QNX SDP 8.0) std's backtraces unwind, but every frame
prints as `<unknown>`. The cause and the evidence are in [rust.md](rust.md#backtraces-on-qnx-80).

## Before posting

- **Where the fix goes.** In rust-lang/rust, std's `library/backtrace` is a git submodule of
  rust-lang/backtrace-rs. rust-lang/rust's `CONTRIBUTING.md` says "For submodules, changes need to
  be made against the repository corresponding to the submodule". So the pull request goes to
  backtrace-rs. std picks it up when rust-lang/rust's `library/backtrace` submodule is next
  updated. That is a separate rust-lang/rust pull request, usually opened by the backtrace-rs
  maintainers. rust-lang/rust `main` (`ee8268e`, 2026-11-11) still pins backtrace-rs `d902726`,
  from 2026-06-11.
- **An issue is optional.** backtrace-rs#648 (QNX 7.x, `"nto"`) was a pull request with no issue,
  so the pull request alone is likely enough. The issue text is below in case the owner wants one,
  in backtrace-rs, or in rust-lang/rust, where users would search for it.
- **Contributing guides.** backtrace-rs has no `CONTRIBUTING.md`, no `.github` templates and no LLM
  policy of its own; its README only states the dual MIT/Apache-2.0 licence for contributions.
  rust-lang/rust's guide links its [LLM usage policy](https://forge.rust-lang.org/policies/llm-usage.html).
  That policy bans issue bodies and PR descriptions "originally created by an LLM posted from a
  personal user account", and requires disclosure even for a trivial change. Its scope covers
  rust-lang/rust, cargo, clippy, rustfmt, mdBook and rustlings. It excludes "Other repositories in
  `rust-lang`" and "Submodules", so backtrace-rs isn't bound by it. **This draft was written with an
  LLM.** Before posting it in rust-lang/rust, the owner must rewrite it in their own words; in
  backtrace-rs, the honest course is to disclose that or rewrite it. The brief asked for no AI
  attribution, so the text below has none: that is the owner's decision.
- **Searched for duplicates on 2026-11-12** (`gh search issues` and `gh search prs` with
  `qnx backtrace`, `target_os qnx`, `aarch64-unknown-qnx`, `qnx dl_iterate_phdr` and
  `__my_thread_exit`, in both repositories): nothing reports this. Related:
  - rust-lang/rust#158449 (merged 2026-11-03) changed SDP 8.0's `target_os` to `"qnx"`, and says
    "`libc`, `backtrace` and `cc-rs` can be updated to match". libc (#5241) and cc-rs (#1775) have
    been; backtrace-rs hasn't.
  - backtrace-rs#648 (merged 2024-08) added `"nto"` at the same place.
  - rust-lang/rust#144354 limited std's `__my_thread_exit` check to QNX 7.x.
- **Not run: backtrace-rs's own test suite on QNX.** It needs crates fetched from crates.io and the
  cloned repository's build scripts run on the Mac, which this session's permissions didn't allow.
  The owner can run it, with the persistent VM up, in a backtrace-rs checkout with the patch:

  ```sh
  CARGO_TARGET_AARCH64_UNKNOWN_QNX_LINKER=<qnx-mac>/bin/qnx-clang \
  CARGO_TARGET_AARCH64_UNKNOWN_QNX_RUNNER="<qnx-mac>/bin/qnx-mac run --" \
  CC_aarch64_unknown_qnx=<qnx-mac>/bin/qnx-clang AR_aarch64_unknown_qnx=<qnx-mac>/bin/qnx-ar CRATE_CC_NO_DEFAULTS=1 \
  cargo +nightly-2026-11-06 test -Zbuild-std=std,panic_unwind --target aarch64-unknown-qnx --no-fail-fast
  ```

  The tests that load the `dylib-dep` crate will probably need its library copied to QNX with
  `--file` (not tried). If the owner runs it, the
  results go in the pull request's testing section.

## Pull request (rust-lang/backtrace-rs)

**Title:** Symbolize on QNX SDP 8.0 (`target_os = "qnx"`)

**Body:**

> rust-lang/rust#158449 renamed the QNX SDP 8.0 targets to `aarch64-unknown-qnx` and
> `x86_64-pc-qnx` and changed their `target_os` from `"nto"` to `"qnx"`. `src/symbolize/gimli.rs`
> finds loaded objects with `dl_iterate_phdr` on `target_os = "nto"` (#648) but not on `"qnx"`, so
> on SDP 8.0 `native_libraries()` returns nothing and every frame is printed as `<unknown>`.
>
> This adds `target_os = "qnx"` next to `"nto"`. libc provides `dl_iterate_phdr` for
> `target_os = "qnx"` (0.2.191, the version in `Cargo.lock` and in std's vendored copy).
>
> Before, `RUST_BACKTRACE=1`, a program whose `main` calls `fail()`, which panics:
>
> ```text
> thread 'main' (1) panicked at src/main.rs:3:5:
> boom
> stack backtrace:
> note: Some details are omitted, run with `RUST_BACKTRACE=full` for a verbose backtrace.
> ```
>
> With `RUST_BACKTRACE=full`, 34 frames, all of them `<unknown>`:
>
> ```text
> stack backtrace:
>    0:       0x3e986f2aa0 - <unknown>
>    1:       0x3e986b030c - <unknown>
>    2:       0x3e986b0dcc - <unknown>
> [...]
>   33:       0x3e9864f7cc - <unknown>
> ```
>
> After, `RUST_BACKTRACE=1`:
>
> ```text
> thread 'main' (1) panicked at src/main.rs:3:5:
> boom
> stack backtrace:
>    0: __rustc::rust_begin_unwind
>              at <rust-src>/library/std/src/panicking.rs:676:5
>    1: core::panicking::panic_fmt
>              at <rust-src>/library/core/src/panicking.rs:80:14
>    2: repro::fail
>              at <project>/src/main.rs:3:5
>    3: repro::main
>              at <project>/src/main.rs:7:5
>    4: <fn() as core::ops::function::FnOnce<()>>::call_once
>              at <rust-src>/library/core/src/ops/function.rs:250:5
> note: Some details are omitted, run with `RUST_BACKTRACE=full` for a verbose backtrace.
> ```
>
> And `RUST_BACKTRACE=full`, 35 frames, from
> `std::backtrace_rs::backtrace::libunwind::trace` to `_start`, all named:
>
> ```text
>   15:       0x15840b31d8 - core[95e4bfb6d7487ea]::panicking::panic_fmt
>                                at <rust-src>/library/core/src/panicking.rs:80:14
>   16:       0x1583fb6744 - repro[922d911fc8a13d68]::fail
>                                at <project>/src/main.rs:3:5
>   17:       0x1583fb674c - repro[922d911fc8a13d68]::main
>                                at <project>/src/main.rs:7:5
> [...]
>   33:       0x1583fb6780 - main
>   34:       0x1583fb666c - _start
> ```
>
> **Testing.** QNX SDP 8.0 is tier 3 with no CI, so I tested by hand. I built std with
> `-Zbuild-std=std,panic_unwind` for `aarch64-unknown-qnx` from `nightly-2026-11-06`'s `rust-src`,
> once as shipped and once with this change applied to `library/backtrace`. I ran both on QNX 8.0.0
> (aarch64le, in QEMU) with `RUST_BACKTRACE=1` and `full`. The build environment was qnx-mac
> (Homebrew Clang and lld against the SDP 8.0 target files). With the change:
>
> - panics and `Backtrace::force_capture()`, on the main thread and on a spawned thread, give names
>   and file:line in a debug build, and names only in a release build;
> - a frame in a C shared library loaded with `dlopen` is named, with its file and line;
> - frames in libraries in the QNX boot image (`/proc/boot/libc.so.6`) stay `<unknown>`. The image
>   tools strip those files down to four or five section headers, with no `.symtab` or `.dynsym`
>   section, and `Object::parse` finds symbols through section headers. That is independent of this
>   change.
>
> On QNX 8.0 `/proc/self/maps` doesn't exist, so `parse_maps()` fails and the main program's name
> comes from `env::current_exe()` (`/proc/self/exefile`). `dl_iterate_phdr` gives the main program
> and each library a full path anyway.
>
> I haven't run this crate's test suite on the target.

**Patch** (against backtrace-rs `main` at `148c9de`, 2026-10-28):

```diff
diff --git a/src/symbolize/gimli.rs b/src/symbolize/gimli.rs
index 6fbe71e..28d9aec 100644
--- a/src/symbolize/gimli.rs
+++ b/src/symbolize/gimli.rs
@@ -230,6 +230,7 @@ cfg_if::cfg_if! {
             target_os = "openbsd",
             target_os = "netbsd",
             target_os = "nto",
+            target_os = "qnx",
             target_os = "android",
         ),
         not(target_env = "uclibc"),
```

The same line applies unchanged to the copy in `nightly-2026-11-06`'s `rust-src`, at line 232.

## Issue (optional)

**Title:** Backtraces are not symbolized on QNX SDP 8.0 (`aarch64-unknown-qnx`)

**Body:**

> On `aarch64-unknown-qnx` (QNX SDP 8.0), backtraces unwind, but no frame is symbolized:
> `RUST_BACKTRACE=1` prints no frames, and `RUST_BACKTRACE=full` prints every frame as
> `<unknown>`.
>
> ```rust
> #[inline(never)]
> fn fail() {
>     panic!("boom");
> }
>
> fn main() {
>     fail();
> }
> ```
>
> Built with `cargo +nightly-2026-11-06 build -Zbuild-std=std,panic_unwind --target
> aarch64-unknown-qnx` and run on QNX 8.0.0 (aarch64le, in QEMU):
>
> ```text
> $ RUST_BACKTRACE=1 ./repro
>
> thread 'main' (1) panicked at src/main.rs:3:5:
> boom
> stack backtrace:
> note: Some details are omitted, run with `RUST_BACKTRACE=full` for a verbose backtrace.
> $ RUST_BACKTRACE=full ./repro
> [...]
> stack backtrace:
>    0:       0x3e986f2aa0 - <unknown>
> [... 34 frames, all <unknown>]
> ```
>
> Since rust-lang/rust#158449 the SDP 8.0 targets have `target_os = "qnx"`. backtrace-rs's
> `src/symbolize/gimli.rs` lists `target_os = "nto"` (SDP 7.x) among the platforms that use
> `dl_iterate_phdr`, but not `"qnx"`, so SDP 8.0 falls through to the fallback that returns no
> libraries. Adding `target_os = "qnx"` to that list fixes it; I tested that by building std from a
> patched `rust-src` (output with the change: frames named, with file and line).
