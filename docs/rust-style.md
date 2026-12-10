# Rust house style

The house style for qnx-mac's Rust code: today that is the MCP server in `mcp/`, designed in
[mcp.md](mcp.md). It holds for any Rust crate added later. Reviews and audits check code against
these rules; a rule that turns out wrong is changed here first, in its own commit, with the reason.

The rules come from the owner's conventions for another project, adapted to an application crate
that runs on a Mac, starts child processes and speaks a protocol on its standard output. Each rule
says why it exists.

## Checks

Run these in `mcp/` before every commit that touches it. All of them must pass; a warning is an
error.

```sh
cargo fmt --check
cargo clippy --all-targets --all-features --locked -- -D warnings
cargo test --locked
RUSTDOCFLAGS="-D warnings" cargo doc --no-deps --locked
cargo +1.92 check --all-targets --locked   # the oldest supported Rust; skip if that toolchain isn't installed
```

`cargo test` runs the unit tests and the integration tests against the fake `qnx-mac`; they need no
QNX, no container and no network. The end-to-end tests on real QNX are run as
`QNX_MAC_MCP_E2E=1 cargo test --locked --test e2e -- --test-threads=1`, as `AGENTS.md` describes
for the other real-QNX checks.

## The crate

**1. One self-contained crate.** `mcp/` is a single package with its own `Cargo.toml`,
`Cargo.lock`, `clippy.toml` and `[lints]` table, and no workspace at the repository root. Why: the
rest of the repository is shell and Perl, and a workspace root would make every `cargo` command
there pick up settings meant for this crate. Clippy looks upward for `clippy.toml`, so there is none
above `mcp/`.

**2. A library with a thin binary.** Everything lives in `src/lib.rs` and its modules; `src/main.rs`
parses the command line, sets up logging and calls into the library. Why: the integration tests and
the MCP client test drive the library's types and the built binary, and private code in `main.rs`
can be tested by neither.

**3. No `unsafe`.** `unsafe_code = "forbid"`. Signals, process groups and file descriptors go
through `tokio`, `std` and, if one is ever needed, a safe wrapper crate such as `rustix`. Why: the
server has no reason for unsafe code, and a crate that forbids it needs no soundness review.

**4. Dependencies are few, pinned and justified.** Each dependency has a line in the table in
[mcp.md](mcp.md#dependencies) saying why it is there; adding one adds a line. `rmcp` is pinned
exactly (`=3.13.0`), because it changes its API in minor releases; the others use caret
requirements, and `Cargo.lock` is committed and used with `--locked`. Features are the fewest that
build. Why: a small tree builds fast on a first `qnx-mac mcp build`, and a lock file makes that
build the one that was tested.

**5. The oldest supported Rust is 1.92.** `rust-version = "1.92"`, `edition = "2024"`. Why: rmcp
3.13.0 declares 1.88, but its dependency `uuid` 1.29 needs 1.89, and the whole tree was checked
with 1.92 (1.88 fails). Raise it only with a check on the new version.

## Lints

**6. The lint table and `clippy.toml` below are the crate's, verbatim.** Clippy's `pedantic` group
with the noisy lints turned off, plus restriction lints that catch what matters here: a panic in a
server, a narrowing cast, a print to the protocol stream, a blocking call on a runtime thread.

**7. A lint is silenced with `#[expect(lint, reason = "...")]`, never `#[allow]`.** The reason says
why this place is the exception. Why: an `expect` that no longer fires is itself reported, so
suppressions don't outlive their cause.

```toml
[lints.rust]
unsafe_code = "forbid"
missing_docs = "warn"
unreachable_pub = "warn"
missing_debug_implementations = "warn"
rust_2018_idioms = { level = "warn", priority = -1 }
unused_qualifications = "warn"

[lints.clippy]
pedantic = { level = "warn", priority = -1 }
# Noise for this crate (the owner's conventions turn these off too).
module_name_repetitions = "allow"
must_use_candidate = "allow"
missing_errors_doc = "allow"
missing_panics_doc = "allow"
needless_pass_by_value = "allow"   # rmcp passes tool parameters by value
similar_names = "allow"
too_many_lines = "allow"
unreadable_literal = "allow"
cast_precision_loss = "allow"      # elapsed seconds and progress are reported as f64
# rmcp's #[tool_handler] generates async trait methods without an await (rule 20).
unused_async_trait_impl = "allow"
use_self = "warn"
allow_attributes = "warn"
allow_attributes_without_reason = "warn"
undocumented_unsafe_blocks = "warn"
# No `as` at all (rule 11).
as_conversions = "warn"
# A server doesn't panic on input (rule 15).
unwrap_used = "warn"
expect_used = "warn"
panic = "warn"
todo = "warn"
unimplemented = "warn"
dbg_macro = "warn"
string_slice = "warn"
# Standard output is the protocol (rule 18).
print_stdout = "warn"
print_stderr = "warn"
# Cleanup must run (rules 21 and 24).
exit = "warn"
mem_forget = "warn"
let_underscore_must_use = "warn"
large_futures = "warn"
```

```toml
# mcp/clippy.toml
allow-unwrap-in-tests = true
allow-expect-in-tests = true
allow-panic-in-tests = true
allow-print-in-tests = true
doc-valid-idents = ["QNX", "QEMU", "GDB", "MCP", "SDP", "DAP", "OrbStack", "macOS", "..", "pdebug"]
disallowed-methods = [
  { path = "std::io::stdout", reason = "standard output is the MCP stream; only rmcp's stdio transport writes to it" },
  { path = "tokio::io::stdout", reason = "standard output is the MCP stream; only rmcp's stdio transport writes to it" },
  { path = "std::thread::sleep", reason = "blocks a runtime worker; use tokio::time::sleep" },
  { path = "std::process::Command::new", reason = "children start in the process module, with tokio::process and a process group of their own" },
  { path = "tokio::process::Command::new", reason = "children start in the process module, with a process group of their own and an owner that stops them" },
  { path = "std::process::exit", reason = "skips the shutdown that stops debug sessions and runs" },
  { path = "tokio::process::Child::kill", reason = "SIGKILL skips qnx-mac's cleanup traps; stop children through the process module" },
]
```

Both were checked with clippy 1.99 on a server built with rmcp 3.9.0's macros, and again with
clippy 1.100 and rmcp 3.13.0: the table names no
unknown lint, a clean server passes `-D warnings`, and each disallowed method is reported where it
is called. Clippy's `indexing_slicing` and `arithmetic_side_effects` stay off: they are too broad for
a parser that checks lengths first (rule 15 says how the parser avoids panics instead).

## Errors

**8. Errors are typed enums with meaning.** Each module that can fail has a `thiserror` enum.
Variants say what went wrong, never carry free text: no `Failed(String)`, no `reason: String`. Fields
hold data: a path, a session id, an exit status, GDB's own `msg` text, the tail of a child's
standard error. A wrapped error keeps its source (`#[source]`, or `#[error(transparent)]` for a
variant that only forwards), and `Display` doesn't repeat it. `Display` is lowercase with no
trailing period. Why: the tool layer matches on variants to choose what the model is told, and tests
match on them instead of on wording.

**9. The fix is added in one place, the tool layer.** A module's error says what happened ("no
persistent VM is running"); the function that turns errors into tool results adds what to do
("start one with qnx_vm_start") in a full sentence the model can act on. Why: the same error reaches
the model from several tools, and the advice must name the tool, not a command line, so it can only
be written where the tool is known.

**10. `anyhow` only in `main.rs` and the `install` command,** with `.context(...)` or
`.with_context(...)`, never `map_err(|e| anyhow!("{e}"))`. Why: those are the places where an error
ends in a message to a person, and context keeps the cause chain.

## Values and types

**11. No `as`.** Widen with `From`, narrow with `T::try_from(x)` and an error. A failed conversion
is never papered over with a substitute (`unwrap_or(u32::MAX)`); saturation is allowed only where it
is the meaning (a timeout clamped to the server's maximum), through a named helper with a comment.
`f64` values for reporting come from `Duration::as_secs_f64`, not casts. Why: a silent truncation
of a pid, a byte count or a timeout is a wrong answer that looks right.

**12. Time is a `Duration` or an `Instant` inside the server.** Seconds appear only at the
boundaries: tool parameters (`wait_seconds`, `timeout_seconds`), qnx-mac's JSON and command-line
options. They are converted once, where they enter, and checked against their range there. Why: a
bare integer of seconds next to one of milliseconds mixes units unnoticed.

**13. Misuse is a compile error.** `#[must_use]` on values whose drop loses information: parser
results, state machine actions, job outcomes, guards that report. No `bool` parameters; an enum
says what each case means (`Detach::Leave`, `Detach::Kill`). A state with more than two cases is an
enum. Fields tied by an invariant are private, or the invariant is in the type. Identifiers are
newtypes (`SessionId`, `JobId`, `MiToken`, `ThreadId`, `FrameLevel`), so a job id can't be passed
where a session id goes. Why: the session code juggles several kinds of id and state, and the type
checker is cheaper than a test for each mix-up.

**14. Closed string sets are strict serde enums; absence is an `Option`.** A value from a set that
qnx-mac or this server defines (a VM state, a job state, the `vm` field of a run result, a tool's
`action`) is an enum that refuses an unknown value. A set that another party owns and extends is an
enum with an `Other(String)` variant: GDB's stop reasons and signal names. Absence is `Option` or an
enum variant, never a sentinel: an exit code of `None`, not `-1`; a pid of `None`, not `0`; a JSON
`null` from qnx-mac becomes `None` where it is read. Why: a renamed value must fail a test, not pass
as a string that matches nothing.

**15. No panics on input.** `unwrap`, `expect` and `panic!` are for tests (the lints enforce it).
Bytes from GDB, from qnx-mac and from the client are read with `get`, iterators and `split_once`,
never by indexing a string at a byte offset (`string_slice`). The MI parser works on bytes and
returns an error for anything it doesn't understand. Why: a panic in a tool call ends a debug
session the user may have spent minutes setting up, and the input comes from programs the server
doesn't control.

## Protocol and processes

**16. Tool inputs are strict.** Every parameters struct has `#[serde(deny_unknown_fields)]`, a doc
comment on every field (the model reads them as the schema's descriptions), and explicit ranges
(`#[schemars(range(min = 1, max = 45))]`) that the code checks again. Output types are objects at the
root and contain no `$ref`: the schemas are generated with every nested type written in place
(`SchemaSettings::inline_subschemas`, in the `schema` module), and a test walks every published
schema and fails on `$ref`. Why: rmcp turns an unknown field into an in-band tool error the
model can correct (checked in a spike), clients differ in how well they resolve `$ref`, and the
2025-06-18 and 2025-11-25 revisions that clients negotiate require an object.

**17. Text from outside never becomes a command by formatting.** GDB/MI commands are built only by
the `mi::Command` builder, which quotes every argument as an MI c-string and refuses control
characters; commands on QNX are argument vectors passed to `qnx-mac vm shell --`; child processes
get argument vectors, never a shell string. Why: an expression or a breakpoint location comes from
the model, and a newline in it would start a second GDB command.

**18. Standard output belongs to rmcp.** Nothing else writes to it: no `print!`, no
`std::io::stdout` (lints and `clippy.toml`). Logs go through `tracing` to standard error, which
clients keep in their MCP logs. Children never inherit the server's standard output: each gets a
pipe or `/dev/null`. Why: one stray line on standard output breaks the client's JSON-RPC stream.

**19. Children start in one module, `process`.** It uses `tokio::process::Command` with
`process_group(0)`, explicit standard input, an explicit environment (the `PATH` fix-up in
[mcp.md](mcp.md#environment)), and returns an owner type. Stopping a child means closing its
standard input, then `SIGTERM` to its process group, waiting, and `SIGKILL` only after a deadline;
`kill_on_drop` is never the cleanup. Why: `qnx-mac` cleans up QEMU, containers and processes on QNX
in its signal traps, which `SIGKILL` skips; and a child in its own process group survives the
client killing the server's group, so its own cleanup can finish.

## Async

**20. Trait methods that return `impl Future` are written as `async fn`.** So the work runs when
the future is polled, not when it is made. `unused_async_trait_impl` is allowed for that reason and
because rmcp's macros generate such methods.

**21. Every task has an owner.** No bare `tokio::spawn` whose handle is dropped: tasks live in a
`JoinSet` or in a struct that aborts or awaits them on shutdown. A session's actor task owns its
child; a job's task owns its child. Why: a forgotten task holding a child is exactly the leftover
container or QNX process that this server must never leave.

**22. Tool futures are cancel-safe.** rmcp cancels a tool call by firing its cancellation token,
and the call may also simply be dropped. Dropping a tool future must not leave a half-written MI
command or a child without an owner: the future only sends a message to the owning actor and waits
for the reply. What a cancellation does (stop a run, or only stop waiting) is decided per tool in
[mcp.md](mcp.md#cancellation), and tested.

**23. No lock is held across `.await`; no blocking call runs on a runtime thread.** State shared
between tool calls is owned by an actor and reached through channels; a `std::sync::Mutex` is fine
for a quick update with no await inside. `std::thread::sleep` and `std::process::Command` are
disallowed; file reads larger than a small configuration file go through `tokio::fs` or
`spawn_blocking`. Why: the server serves several tool calls at once on a small runtime, and one
blocked worker stalls them all.

**24. Deadlines are computed once and carried.** An operation's deadline is an `Instant` made when
it starts. Retries and waits inside it use what is left, never a fresh timeout. An event ends only
the operation it belongs to: an MI result record is matched by its token, and a `*stopped` record by
the session's execution generation (the resume that it answers). Why: a deadline reset on each step
lets an operation run forever, and a stop that arrives late must not complete the next command.

**25. One shutdown path, with a budget.** End of standard input, `SIGTERM`, `SIGINT` and `SIGHUP`
all lead to the same `shutdown(deadline)`, which stops sessions and jobs in parallel (rule 19) and
returns when they are done or the budget is spent. `Drop` never blocks and never does the cleanup
alone. Why: clients give a server two seconds or less between `SIGTERM` and `SIGKILL` (Codex does,
in its source), and children must have been told to clean up before that.

## Design

**26. Procedures are sans-I/O state machines.** The GDB/MI parser and the debug session's state
machine take bytes, records, commands and `now: Instant`, and return actions (write this line, reply
to that call, report this stop, stop the child). They do no I/O and are tested without processes.
The tokio actor only feeds them and carries out their actions. The same goes for any other logic with
more than a couple of states, such as a job's lifecycle and output truncation. Why: the hard cases
(a stop during a command, GDB dying mid-reply, a timeout racing a stop) are then unit tests with
exact timing instead of flaky integration runs.

**27. Every buffer has a limit, and truncation is reported.** Limits live in one module, `limits`,
as named constants: program output kept per run, MI line length, values returned to the model,
memory read size, queued commands per session. When something is cut, the result says how much
(`omitted_bytes`), never silently. Why: a program can print gigabytes, and a model can't tell a
truncated value from a short one unless it is told.

**28. One name per concept.** A `Session` is a debug session, a `Job` is a background run, VM start
or build, and the names don't change between modules, schemas and docs. Don't reuse a dependency's
type name for something else (`Tool`, `Peer`, `Content`, `Service` are rmcp's). Why: rustdoc search
and `use` lists stay unambiguous, and the docs, schemas and code can be read side by side.

## Tests

**29. Tests prove what they claim.** A negative test shows that its stimulus arrived and was judged
bad: a path refused outside the roots is accepted inside them in the same test; a cancellation test
shows the fake `qnx-mac` got `SIGTERM` (its marker file), and that the same call completes without
the cancellation. A "nothing is left behind" check first sees the thing while it exists (the
container is listed while the session runs), then sees it gone. A test of a setting uses a value
other than the default. A new behaviour or a fixed bug gets a test that fails without the change, as
`AGENTS.md` requires.

**30. Cross-language JSON has goldens.** The JSON that `bin/qnx-mac` prints and the server parses
(`doctor`, `build`, `run`, `vm start|stop|status`) has golden files in `mcp/tests/golden/`, written by
the shell tests from the real script (with fake docker, QEMU and ssh) and parsed by the Rust tests.
Why: a renamed or retyped field must fail a test on one side, not reach a user as a parse error.

## Not adopted

From the owner's conventions, these don't apply to an application crate on the Mac and were left
out: `no_std` and microcontroller targets, hardware traits, randomness traits, radio
protocol and wire-code rules, board and live-protocol test rules, statistical tests, bit identity across targets,
and the library publishing and provenance rules. Their reasons don't arise here. The lints they
turned off as noise are off here too.
