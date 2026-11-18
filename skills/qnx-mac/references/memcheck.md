# Memory errors and undefined behaviour

When a program corrupts memory, crashes in `free` or `malloc`, or may leak, run it with QNX's heap
checker. Build it with `-g -O0 -fno-builtin` first: `-g` for source lines in the stacks, and
`-fno-builtin` because the compiler writes a `memcpy` or `memset` of a constant size inline (even at
`-O0`), where librcheck can't see it. qnx-mac never adds the flag itself; a `report` run with no errors
says so in `memcheck.warning`.

```sh
qnx-mac run --json --memcheck <program> [args...]            # report every error and leak, let it run on
qnx-mac run --json --memcheck=leaks <program> [args...]      # leaks only, at about the program's own speed
qnx-mac run --json --memcheck=abort <program>                # stop at the first error; then qnx-mac core show <core.id>
qnx-mac run --json --memcheck --memcheck-stacks <program>    # also where each leak was allocated
```

Read `memcheck.errors` (the `function` given the bad pointer, the `block` and the `stack`: the first
frame in your own code is where to look) and `memcheck.leaks`. It finds overruns through calls to
`memset`, `memcpy`, `strcpy` and their kin, double and bad frees, a use after free through those
functions, `new[]` freed with `delete` for a type with a destructor, and leaks. It does **not** find
plain loads and stores (a use after free by one, or a store past a block, seen at best later in the
`free` of the block it damaged), stack and global overruns, leaked blocks of about 500 KB or more, or
a forked child's leaks, so a clean result doesn't rule those out. If the program crashes under
`--memcheck`, librcheck records the signal (code 15, listed first, with the line where it came) and
ends the program with SIGABRT: `exit_code` and `signal` are still the crash's (139, SIGSEGV), with
`signal_source` `"memcheck"`; leaks aren't looked for then (`complete` false, `incomplete_reason`).
Errors librcheck reports in its own unwinder or UBSan's runtime are left out (`internal_error_count`).
The exit status stays the program's; `--memcheck-status <n>` (1 to 123) makes a run with findings
exit `n` instead of 0, for CI. `memcheck.error` says why there is nothing to report (a report cut or
missing). `report` checks each call against every live block, so a program holding many blocks gets
far slower (a 20,000-node list: 16 s instead of 0.01 s): give it a longer `--timeout`, or use
`--memcheck=leaks` for its leaks. A one-shot run's timeout reports nothing (the persistent VM's
reports what came before it). `qnx-mac cargo --json --memcheck test` does the same for every Rust
test binary (`memcheck` sums them up).

For undefined behaviour (signed overflow, shifts, out-of-bounds indexes, null and misaligned
accesses; `unsigned-integer-overflow` and `float-divide-by-zero` on request, `object-size` from `-O1`),
build with `qnx-clang -g -O0 -fsanitize=undefined`: each bug prints `file:line:column:
runtime error: ...` on stderr, the program goes on, and `run --json`'s `ubsan` lists them; `run`
installs the runtime it needs on QNX itself. With `-fsanitize-trap=all` too, the first bug stops the
program with `SIGTRAP` (exit 133) and `qnx-mac core show --json` gives the check as `ubsan_check` on
the thread that crashed. AddressSanitizer isn't available for QNX with Clang; don't try to build it.

## The fields in `run --json`

| Field | Meaning |
| --- | --- |
| `memcheck` | With `--memcheck`: QNX's librcheck's `errors` (a crash's `signal` first) and `leaks` (each with a `stack` of `function`, `file`, `line`), `error_count`, `leak_count`, `leaked_bytes`, `complete` and `incomplete_reason`, `signal`, `internal_error_count` (librcheck's own, left out), `truncated`, `warning`, `error`; null without it |
| `ubsan` | UBSan's runtime reports, for a program (or `--file` library) that needs `libubsan.so.1`, built with `-fsanitize=undefined`: `file`, `line`, `column`, `message`; null when there were none |

`signal_source` is `"memcheck"` for a crash that librcheck caught under `--memcheck` (it ends the
program with SIGABRT; `signal` is the program's own). A crash's core file, and `qnx-mac core show`,
are in [debug-and-cores.md](debug-and-cores.md).
