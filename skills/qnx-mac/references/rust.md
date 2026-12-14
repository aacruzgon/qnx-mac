# Rust: qnx-mac cargo

For a cargo project, use `qnx-mac cargo` with cargo's own command and arguments; qnx-mac's options
come first:

```sh
qnx-mac cargo --json build --release
qnx-mac cargo --json --env RUST_BACKTRACE=1 run -- arg1 arg2   # runs on QNX
qnx-mac cargo --json --timeout 600 test                        # each test binary and doctest on QNX
```

It builds Rust's `aarch64-unknown-qnx` target with `std` built from source, so the toolchain needs
`rust-src` (`rustup component add rust-src`); on a release toolchain it sets `RUSTC_BOOTSTRAP=1` and
says so on stderr, which is expected. With rustup installed (on `PATH`, in `$CARGO_HOME/bin` or in
`~/.cargo/bin`), it runs rustup's cargo and rustc whatever comes first on `PATH` (Homebrew's `rust` puts its own
in `/opt/homebrew/bin`; Homebrew's `rustup` links its `rustup` there too, and qnx-mac follows the link to
its keg), so `+<toolchain>` works, and refuses (126) a `rustc` beside rustup that isn't the toolchain's; without rustup it runs the first cargo on `PATH`,
names it on stderr, and refuses `+<toolchain>` (126). It also records std's sources at `/rustc/<commit>/library`
(`--remap-path-prefix`, as profile rustflags beside any of the user's: `RUSTFLAGS`,
`CARGO_ENCODED_RUSTFLAGS`, `[build]` and `[target]` rustflags and `.cargo/config.toml`'s and
`CARGO_PROFILE_<NAME>_RUSTFLAGS`' profile rustflags all stay), without which QNX's GDB names no thread
of a program built with Rust 1.100 or later; `qnx-mac debug` maps the path back to the toolchain's
`rust-src`. The exceptions are rustflags in the workspace's `Cargo.toml` (`cargo-features =
["profile-rustflags"]`). In `[profile.dev]` or `[profile.release]` the remapping would replace them, so
`qnx-mac cargo` leaves it out of that profile and keeps the project's flags; in `[profile.test]`,
`[profile.bench]`, a custom profile or `[profile.<name>.package."*"]` they replace the remapping for
what they cover (std included). Either way it warns on stderr, only for the profiles the command
builds. If the person will debug the program, suggest moving `[profile.dev]` or `[profile.release]`
rustflags to the same table in the project's `.cargo/config.toml`, where cargo adds qnx-mac's to them;
for the other tables, adding the warning's `--remap-path-prefix=...` flag is the only way, and that
path is the toolchain's on this Mac (it changes with `rustup update`), so it doesn't belong in a shared
`Cargo.toml`. The result has `ok`, `exit_code` (cargo's: the program's for
`run`, 101 for failed tests), `artifacts` (each program with `path`, `kind`, `machine`, `needed`),
`diagnostics` (cargo's messages: read it on a failure), and for `run` and `test` `runs` (each
program's `qnx-mac run` result) and `tests` (per test binary `passed`, `failed`, `ignored`, then
doctests). Exit status 126 with an `error` means qnx-mac refused before cargo ran: no toolchain, no
`rust-src` (the error gives the `rustup` command for the person to run), or another `--target` (or a
`--config` that sets `build.target` to one).
Don't install toolchains or components yourself unless the person asks. Start the persistent VM
first for `test`: without it each test binary boots QNX. The program is an ordinary QNX program for
`qnx-mac run` and `qnx-mac debug`. On QNX 8.0, Rust's backtraces show no symbols yet: use
`qnx-mac debug` and `bt` for a stack; build with full debug information (the dev profile's
default, not `debug = "line-tables-only"`), or GDB shows a closure as `{closure#1}` and a `Vec` without
its type. Tests that open files by `CARGO_MANIFEST_DIR` fail on QNX
(a Mac path): pass the file with `--file` and open it next to `std::env::current_exe()`.

```sh
qnx-mac vm start                                       # first, so each test binary doesn't boot QNX
qnx-mac cargo --json --memcheck test                   # every test binary under QNX's heap checker
qnx-mac cargo --json --memcheck --memcheck-status 1 test   # and a test binary with findings fails
```

`--timeout`, `--env`, `--file` and the `--memcheck` options (`--memcheck[=report|leaks|abort]`,
`--memcheck-stacks`, `--memcheck-status <n>`) go to `qnx-mac run` for each program cargo runs on QNX;
`--max-output <bytes>` works as for `qnx-mac run`. Under `--memcheck`, the result's `memcheck` sums up
every test binary's findings; [memcheck.md](memcheck.md) says what the heap checker finds and how to
build for it. `--coverage` builds the workspace's own crates with code coverage and brings back each
test binary's profile: [coverage.md](coverage.md). `--print-config` prints the same settings as a
`.cargo/config.toml`, for plain cargo.
A `--config` of the project's own goes after the cargo command (`qnx-mac cargo build --config
'env.FOO="1"'`) and adds to qnx-mac's settings, which qnx-mac gives cargo as `--config` right after the
command: an array joins qnx-mac's (`unstable.build-std`, profile rustflags), and any other value it
sets replaces qnx-mac's, the runner too (cargo never joins runners: the project's runs the programs in
place of `qnx-mac run`). After a command's own subcommand (`config get`) a `--config` replaces all of
qnx-mac's: put it before `get`. `cargo clippy` gets them too, and so does an alias (the project's,
or `b`, `rm` and cargo's others), which qnx-mac follows to the command it stands for, as cargo would,
an alias of `clippy` included; other `cargo-<name>` programs (`cargo nextest`) get none from cargo
and build for the Mac, unless the project's `.cargo/config.toml` holds `--print-config`'s settings.
`qnx-mac cargo --help` (also `qnx-mac cargo +nightly --help`, before any cargo command) prints the
command's usage; cargo's own help comes after the cargo command (`qnx-mac cargo build --help`), and
the program's after cargo's `--` (`qnx-mac cargo run -- --help`).
