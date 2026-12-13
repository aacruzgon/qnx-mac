//! Running `bin/qnx-mac` and reading its `--json` output into typed results.
//!
//! These types are the server's side of an interface whose other side is the shell script: the
//! golden files in `mcp/tests/golden/`, written from the real `bin/qnx-mac`, are parsed with them,
//! so a renamed or retyped field fails a test (docs/rust-style.md, rule 30). Fields qnx-mac may add
//! later are ignored; a value outside a set qnx-mac defines (a VM state, a check status) is an
//! error, so that a renamed value fails too.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::limits;
use crate::process::{Environment, Overflow, Spawn, Tail, read_capped, read_tail};

/// A qnx-mac command that couldn't be carried out or read.
#[derive(Debug, thiserror::Error)]
pub enum CliError {
    /// qnx-mac couldn't be started.
    #[error("couldn't run {path}")]
    Start {
        /// The `bin/qnx-mac` path.
        path: PathBuf,
        /// Why.
        #[source]
        source: std::io::Error,
    },
    /// It didn't finish in time.
    #[error("qnx-mac {command} didn't finish within {seconds} seconds")]
    TimedOut {
        /// The subcommand.
        command: &'static str,
        /// The limit.
        seconds: u64,
    },
    /// It printed no JSON.
    #[error("qnx-mac {command} printed no result (exit status {status:?}): {stderr_tail}")]
    NoResult {
        /// The subcommand.
        command: &'static str,
        /// Its exit status.
        status: Option<i32>,
        /// The end of its standard error.
        stderr_tail: String,
    },
    /// Its JSON doesn't match what the server expects.
    #[error("qnx-mac {command} printed a result the server can't read")]
    BadResult {
        /// The subcommand.
        command: &'static str,
        /// The parse error.
        #[source]
        source: serde_json::Error,
    },
    /// Its output was over the limit the server reads.
    #[error("qnx-mac {command} printed more than {max} bytes")]
    TooLarge {
        /// The subcommand.
        command: &'static str,
        /// The limit.
        max: usize,
    },
    /// Reading its output failed.
    #[error("couldn't read qnx-mac {command}'s output")]
    Read {
        /// The subcommand.
        command: &'static str,
        /// Why.
        #[source]
        source: std::io::Error,
    },
}

// --------------------------------------------------------------------------------------- doctor

/// A check's result.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum CheckStatus {
    /// Fine.
    Ok,
    /// Broken: qnx-mac can't work until it is fixed.
    Fail,
    /// Works, but something is missing or old.
    Warn,
    /// Not checked, because an earlier check failed.
    Skip,
}

/// One of `qnx-mac doctor`'s checks.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct DoctorCheck {
    /// What is checked, such as `container-runtime`.
    pub name: String,
    /// The result.
    pub status: CheckStatus,
    /// What was found.
    pub detail: String,
    /// What fixes it; `qnx-mac setup` is for the user to run, never the model.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fix: Option<String>,
}

/// `qnx-mac doctor --json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct DoctorReport {
    /// Whether no check failed.
    pub ok: bool,
    /// qnx-mac's version, as `qnx-mac --version` gives it (`0.1.0`, or in a checkout what git
    /// describe says); absent from a qnx-mac older than 0.1.0.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// The checks.
    pub checks: Vec<DoctorCheck>,
}

// ---------------------------------------------------------------------------------------- build

/// `qnx-mac build --json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct BuildReport {
    /// Whether the compiler succeeded.
    pub ok: bool,
    /// The compiler's exit status.
    pub exit_code: i32,
    /// How long the build took.
    pub seconds: f64,
    /// The file the build wrote, or null.
    pub output: Option<String>,
    /// The compiler's messages.
    pub diagnostics: String,
    /// For an ELF output, its machine (`AArch64`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine: Option<String>,
    /// For an ELF output, its program interpreter (`/usr/lib/ldqnx-64.so.2`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interpreter: Option<String>,
    /// For an ELF output, the shared libraries it needs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub needed: Option<Vec<String>>,
    /// For an ELF output, its size.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes: Option<u64>,
}

// ------------------------------------------------------------------------------------------ run

/// Where a program ran.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub enum RunVm {
    /// A QEMU booted for this run alone.
    #[serde(rename = "one-shot")]
    OneShot,
    /// The persistent VM.
    #[serde(rename = "persistent")]
    Persistent,
}

/// What a crash's core file became, as `qnx-mac run --json` reports it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct RunCore {
    /// The kept core's id, for `qnx_core_show` and `qnx_debug_start`'s `core_id`; null when it
    /// wasn't kept.
    #[serde(default)]
    pub id: Option<String>,
    /// The kept core file on the Mac.
    #[serde(default)]
    pub path: Option<String>,
    /// Its size.
    #[serde(default)]
    pub bytes: Option<u64>,
    /// The crashed process's id on QNX.
    #[serde(default)]
    pub pid: Option<u32>,
    /// The GNU build ID of the binary that crashed, kept with the core.
    #[serde(default)]
    pub build_id: Option<String>,
    /// Why a core that QNX wrote wasn't kept: `--no-core`, too large for a one-shot run's console,
    /// or the store couldn't take it.
    #[serde(default)]
    pub skipped: Option<String>,
}

/// How `qnx-mac run --memcheck` ran the program.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum MemcheckMode {
    /// Every error reported, and the program let go on.
    Report,
    /// Leaks only, with the checks of calls off, at about the program's own speed.
    Leaks,
    /// The program stopped at the first error, with a core file.
    Abort,
}

/// The heap checker `qnx-mac run --memcheck` uses.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum MemcheckTool {
    /// QNX's librcheck.
    Librcheck,
}

/// A frame of a stack librcheck recorded, symbolised on the Mac.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct MemcheckFrame {
    /// The address on QNX, in hex.
    pub address: String,
    /// The function, or null when the file has no symbols for it.
    #[serde(default)]
    pub function: Option<String>,
    /// The source file, as it was compiled, or null without debug information.
    #[serde(default)]
    pub file: Option<String>,
    /// The line in it.
    #[serde(default)]
    pub line: Option<u32>,
    /// The library on QNX the frame is in; null in the program and its `--file` files.
    #[serde(default)]
    pub library: Option<String>,
}

/// A heap block an error or a leak is about.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct MemcheckBlock {
    /// Its address on QNX, in hex.
    #[serde(default)]
    pub address: Option<String>,
    /// The size the program asked for; null when the block was already freed.
    #[serde(default)]
    pub bytes: Option<u64>,
    /// The function that allocated it (`malloc`, `calloc`, `realloc`).
    #[serde(default)]
    pub allocated_by: Option<String>,
}

/// An error librcheck reported.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct MemcheckError {
    /// librcheck's error number.
    #[serde(default)]
    pub code: Option<u32>,
    /// librcheck's own words for it.
    #[serde(default)]
    pub message: Option<String>,
    /// The function whose argument was wrong (`memset`, `free`, `realloc`).
    #[serde(default)]
    pub function: Option<String>,
    /// The signal, for an error that is a signal inside librcheck.
    #[serde(default)]
    pub signal: Option<String>,
    /// The process on QNX.
    #[serde(default)]
    pub pid: Option<u32>,
    /// The thread, as QNX numbers them (1 is the first).
    #[serde(default)]
    pub thread: Option<u32>,
    /// The block.
    pub block: MemcheckBlock,
    /// Where it happened, innermost first, without librcheck's own frames; empty with
    /// `--memcheck=abort`, whose core file has the whole stack.
    pub stack: Vec<MemcheckFrame>,
}

/// A block nobody pointed to when the program exited.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct MemcheckLeak {
    /// Its address on QNX, in hex.
    #[serde(default)]
    pub address: Option<String>,
    /// The size the program asked for.
    #[serde(default)]
    pub bytes: Option<u64>,
    /// The function that allocated it.
    #[serde(default)]
    pub allocated_by: Option<String>,
    /// The process on QNX.
    #[serde(default)]
    pub pid: Option<u32>,
    /// Where it was allocated, with `--memcheck-stacks`; otherwise empty.
    pub stack: Vec<MemcheckFrame>,
}

/// What `qnx-mac run --memcheck` found.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[expect(
    clippy::struct_excessive_bools,
    reason = "qnx-mac's JSON, read as it is: four independent facts, not states of one thing"
)]
pub struct Memcheck {
    /// The checker.
    pub tool: MemcheckTool,
    /// How the program ran.
    pub mode: MemcheckMode,
    /// Whether leaks have allocation stacks (`--memcheck-stacks`).
    pub stacks: bool,
    /// The errors, at most 100.
    pub errors: Vec<MemcheckError>,
    /// The leaks, at most 100.
    pub leaks: Vec<MemcheckLeak>,
    /// All the errors, listed or not.
    pub error_count: u64,
    /// All the leaks.
    pub leak_count: u64,
    /// The bytes the leaks hold.
    pub leaked_bytes: u64,
    /// Errors and leaks beyond the 100 of each listed.
    pub events_omitted: u64,
    /// Whether the program exited normally, so that librcheck looked for leaks.
    pub complete: bool,
    /// Whether librcheck's events were larger than a run brings back, so the counts are lower bounds.
    pub truncated: bool,
    /// Events qnx-mac didn't understand, left out.
    pub unparsed_events: u64,
    /// Whether `--memcheck-status` replaced the program's 0 with its status.
    pub status_applied: bool,
    /// Why there is nothing, or less, to report.
    #[serde(default)]
    pub error: Option<String>,
    /// The signal librcheck caught (a crash), the program's own, which the run's `exit_code` and
    /// `signal` give; null without one.
    #[serde(default)]
    pub signal: Option<String>,
    /// The signal QNX reported instead (`SIGABRT`), when librcheck's handler ended the program with
    /// it after catching `signal`.
    #[serde(default)]
    pub ended_by_signal: Option<String>,
    /// Errors librcheck reported in its own unwinder (libunwind) or in `UBSan`'s runtime, not the
    /// program's: left out of `errors` and `error_count`.
    #[serde(default)]
    pub internal_error_count: u64,
    /// Why `complete` is false: a crash, or an end that wasn't a normal exit.
    #[serde(default)]
    pub incomplete_reason: Option<String>,
    /// A caveat on a `report` run that found no errors: a `memcpy` or `memset` the compiler inlined
    /// (of a constant size) isn't checked unless the program is built with `-fno-builtin`.
    #[serde(default)]
    pub warning: Option<String>,
    /// What the MCP server left out of `errors`, `leaks` and their stacks to keep its result small;
    /// absent when nothing was. Not in qnx-mac's own JSON.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_omitted: Option<MemcheckOmitted>,
}

/// What the MCP server left out of a `memcheck` result: the counts (`error_count`, `leak_count`)
/// stay those of all the findings.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct MemcheckOmitted {
    /// Errors not listed.
    pub errors: u64,
    /// Leaks not listed.
    pub leaks: u64,
    /// Frames left out of the stacks listed.
    pub frames: u64,
}

/// One of `UBSan`'s runtime reports on the program's standard error.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct UbsanReport {
    /// The source file, as it was compiled.
    pub file: String,
    /// The line.
    pub line: u32,
    /// The column.
    pub column: u32,
    /// What was undefined.
    pub message: String,
}

/// `qnx-mac run --json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct RunReport {
    /// Whether the program exited with status 0.
    pub ok: bool,
    /// The program's status, or 124 (timeout), 125 (QEMU stopped), 126 (qnx-mac couldn't run it),
    /// 129, 130 or 143 (interrupted).
    pub exit_code: i32,
    /// The signal the status probably means, for a status above 128.
    #[serde(default)]
    pub signal: Option<String>,
    /// `core` when a core file confirms the signal, `status` when it is inferred from 128 + N,
    /// `memcheck` for a crash librcheck caught, `stop` for a program a stop signal stopped.
    #[serde(default)]
    pub signal_source: Option<String>,
    /// The core file the crash left, or null.
    #[serde(default)]
    pub core: Option<RunCore>,
    /// What `--memcheck` found; null without it.
    #[serde(default)]
    pub memcheck: Option<Box<Memcheck>>,
    /// `UBSan`'s runtime reports, at most 100; null when there were none.
    #[serde(default)]
    pub ubsan: Option<Vec<UbsanReport>>,
    /// What the program and its children wrote to QNX's system log (`run --log`); null without it.
    #[serde(default)]
    pub log: Option<Box<crate::log::RunLog>>,
    /// The code coverage profiles `run --coverage` brought back, and their summary; null without it.
    #[serde(default)]
    pub coverage: Option<Box<crate::coverage::RunCoverage>>,
    /// `one-shot` or `persistent`; absent when qnx-mac stopped before choosing.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vm: Option<RunVm>,
    /// How long QNX took to boot (0 in the persistent VM).
    #[serde(default)]
    pub boot_seconds: Option<f64>,
    /// How long the program ran.
    #[serde(default)]
    pub run_seconds: Option<f64>,
    /// How long copying the program to the persistent VM took.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deploy_seconds: Option<f64>,
    /// Standard output and error together, in order.
    #[serde(default)]
    pub output: String,
    /// Standard output.
    #[serde(default)]
    pub stdout: String,
    /// Standard error.
    #[serde(default)]
    pub stderr: String,
    /// What went wrong, when qnx-mac couldn't run the program or it timed out.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// The end of QNX's console, when it didn't finish booting.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub console_tail: Option<String>,
    /// Bytes qnx-mac left out of `output` (`run --max-output`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_omitted_bytes: Option<u64>,
    /// Bytes qnx-mac left out of `stdout`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stdout_omitted_bytes: Option<u64>,
    /// Bytes qnx-mac left out of `stderr`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stderr_omitted_bytes: Option<u64>,
}

// ---------------------------------------------------------------------------------------- cargo

/// A file `qnx-mac cargo --json` reports that cargo built for QNX.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct CargoArtifact {
    /// The file.
    pub path: String,
    /// What it is: `bin`, `test` (a test binary), `example`, `bench`, `cdylib` and the other target
    /// kinds cargo defines.
    pub kind: String,
    /// The cargo target's name.
    #[serde(default)]
    pub name: Option<String>,
    /// For an ELF file, its machine (`AArch64`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine: Option<String>,
    /// For a program, its interpreter (`/usr/lib/ldqnx-64.so.2`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interpreter: Option<String>,
    /// For an ELF file, the shared libraries it needs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub needed: Option<Vec<String>>,
    /// Its size.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes: Option<u64>,
}

/// One test binary's, or one crate's doctests', results in `qnx-mac cargo test --json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct CargoTests {
    /// The test binary, as run on QNX; absent for doctests.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    /// For doctests: the crate whose doctests these are.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub doctests: Option<String>,
    /// The test binary's exit status on QNX (101 when a test failed), or qnx-mac run's own (124,
    /// 125, 126).
    pub exit_code: i32,
    /// Tests passed, from the harness's summary; null if it printed none (it crashed or timed out).
    pub passed: Option<u64>,
    /// Tests failed.
    pub failed: Option<u64>,
    /// Tests ignored.
    pub ignored: Option<u64>,
    /// Benchmarks measured.
    pub measured: Option<u64>,
    /// What went wrong, when the binary gave no summary.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// A program cargo ran on QNX, through qnx-mac cargo's runner.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct CargoRun {
    /// The program on the Mac.
    pub program: String,
    /// Its arguments.
    #[serde(default)]
    pub args: Vec<String>,
    /// What `qnx-mac run --json` reported for it.
    #[serde(flatten)]
    pub run: RunReport,
}

/// `qnx-mac cargo --memcheck`'s findings, added up over the programs it ran.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct CargoMemcheck {
    /// The runs checked.
    pub runs: u64,
    /// Their errors.
    pub error_count: u64,
    /// Their leaks.
    pub leak_count: u64,
    /// The bytes the leaks hold.
    pub leaked_bytes: u64,
    /// The programs (test binaries) with errors or leaks.
    pub programs_with_findings: Vec<String>,
}

/// `qnx-mac cargo --json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct CargoReport {
    /// Whether cargo succeeded.
    pub ok: bool,
    /// cargo's status (for `cargo run`, the program's), or 126 when qnx-mac refused before cargo ran.
    pub exit_code: i32,
    /// How long cargo took.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seconds: Option<f64>,
    /// The cargo command.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    /// The Rust toolchain used, as rustup names it without the host.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub toolchain: Option<String>,
    /// Its rustc version.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rustc: Option<String>,
    /// Whether `RUSTC_BOOTSTRAP=1` was set, for a toolchain that isn't a nightly.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bootstrap: Option<bool>,
    /// What cargo built for QNX.
    #[serde(default)]
    pub artifacts: Vec<CargoArtifact>,
    /// `test` and `bench`: each test binary's and crate's doctests' results.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tests: Option<Vec<CargoTests>>,
    /// `run`, `test` and `bench`: each program cargo ran on QNX.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runs: Option<Vec<CargoRun>>,
    /// `--memcheck`'s findings over all the runs; null without `--memcheck`, or for a command that
    /// runs nothing.
    #[serde(default)]
    pub memcheck: Option<CargoMemcheck>,
    /// `--coverage`'s profiles over all the runs, and the directory's summary; null without
    /// `--coverage`, or for a command that runs nothing.
    #[serde(default)]
    pub coverage: Option<Box<crate::coverage::CargoCoverage>>,
    /// What else cargo printed on standard output: rustdoc's doctest report.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output: Option<String>,
    /// cargo's standard error: progress, warnings and errors.
    #[serde(default)]
    pub diagnostics: String,
    /// Why qnx-mac refused, with exit status 126.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

// ------------------------------------------------------------------------------------------- vm

/// The persistent VM's state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum VmState {
    /// No VM.
    Stopped,
    /// `qnx-mac vm start` is booting it.
    Starting,
    /// Up and answering over SSH.
    Running,
    /// Its QEMU runs but SSH doesn't answer.
    Unhealthy,
}

/// `qnx-mac vm status --json` and a successful `vm start --json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct VmStatus {
    /// Always true here: a failure is a [`VmFailure`].
    pub ok: bool,
    /// The state.
    pub state: VmState,
    /// Whether it is running and answering.
    pub healthy: bool,
    /// Its QEMU's process id.
    pub pid: Option<u32>,
    /// The port on 127.0.0.1 forwarded to its SSH.
    pub ssh_port: Option<u16>,
    /// The user qnx-mac logs in as.
    pub ssh_user: String,
    /// The key qnx-mac logs in with.
    pub ssh_key: String,
    /// The VM's host key file.
    pub known_hosts: String,
    /// QNX's console log on the Mac.
    pub console: String,
    /// Whether the image is older than its inputs (a `vm stop` and `vm start` rebuild it).
    pub image_stale: bool,
    /// `vm start`: whether it built the image.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image_built: Option<bool>,
    /// `vm start`: whether the VM was running already.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub already_running: Option<bool>,
    /// `vm start`: how long it took.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seconds: Option<f64>,
    /// The VM's serial ports for `vm serial` (7: `/dev/ser2` to `/dev/ser8`).
    #[serde(default)]
    pub serial_ports: u32,
    /// How many of them have a bridge or a replay attached.
    #[serde(default)]
    pub serial_attached: u32,
    /// The saved port forwards (`vm forward`) and where each is.
    #[serde(default)]
    pub forwards: Vec<crate::forward::Forward>,
}

/// A `vm` subcommand that failed: `{"ok": false, "error": ...}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct VmFailure {
    /// Always false.
    pub ok: bool,
    /// qnx-mac's message.
    pub error: String,
}

/// `qnx-mac vm stop --json` that succeeded.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct VmStopped {
    /// Always true.
    pub ok: bool,
    /// Whether a VM was running.
    pub was_running: bool,
    /// Runs and `qnx-mac debug` sessions in progress in the VM that stopping it ended.
    #[serde(default)]
    pub active_sessions: u32,
    /// Serial bridges and replays that stopping it ended.
    #[serde(default)]
    pub serial_detached: u32,
}

/// A `vm` subcommand's result.
#[derive(Debug, Clone, PartialEq)]
pub enum VmOutcome<T> {
    /// It worked.
    Done(T),
    /// It failed, and qnx-mac said why.
    Failed(VmFailure),
}

/// Reads a `vm` subcommand's JSON: a failure if `ok` is false, else `T`.
pub fn parse_vm<T: serde::de::DeserializeOwned>(
    command: &'static str,
    line: &[u8],
) -> Result<VmOutcome<T>, CliError> {
    let value: serde_json::Value =
        serde_json::from_slice(line).map_err(|source| CliError::BadResult { command, source })?;
    if value.get("ok") == Some(&serde_json::Value::Bool(false)) {
        serde_json::from_value(value).map(VmOutcome::Failed)
    } else {
        serde_json::from_value(value).map(VmOutcome::Done)
    }
    .map_err(|source| CliError::BadResult { command, source })
}

/// Reads one of qnx-mac's JSON results.
pub fn parse<T: serde::de::DeserializeOwned>(
    command: &'static str,
    line: &[u8],
) -> Result<T, CliError> {
    serde_json::from_slice(line).map_err(|source| CliError::BadResult { command, source })
}

/// The last non-empty line of qnx-mac's standard output, which `--json` makes its result.
pub fn last_line(stdout: &[u8]) -> Option<&[u8]> {
    stdout
        .split(|&b| b == b'\n')
        .map(|line| line.strip_suffix(b"\r").unwrap_or(line))
        .rfind(|line| !line.iter().all(u8::is_ascii_whitespace))
}

// ------------------------------------------------------------------------------------ the runner

/// What a qnx-mac command printed.
#[derive(Debug)]
pub struct Captured {
    /// Its exit status.
    pub status: Option<i32>,
    /// Its standard output, up to the limit.
    pub stdout: Vec<u8>,
    /// Whether standard output went past the limit.
    pub stdout_overflow: Overflow,
    /// The end of its standard error.
    pub stderr: Tail,
}

/// `bin/qnx-mac`, and the environment its children get.
#[derive(Debug, Clone)]
pub struct QnxMac {
    path: PathBuf,
    environment: Arc<Environment>,
}

impl QnxMac {
    /// The `bin/qnx-mac` at `path`.
    pub fn new(path: PathBuf, environment: Arc<Environment>) -> Self {
        Self { path, environment }
    }

    /// Its path.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The environment children get.
    pub fn environment(&self) -> &Environment {
        &self.environment
    }

    /// A child running `qnx-mac <args>`.
    pub fn command<I, S>(&self, args: I) -> Spawn
    where
        I: IntoIterator<Item = S>,
        S: Into<std::ffi::OsString>,
    {
        Spawn::new(&self.path).args(args)
    }

    /// Runs a quick command to its end, within `timeout`, and returns what it printed. Its
    /// process group is stopped if it takes longer.
    pub async fn capture(
        &self,
        command: &'static str,
        spawn: Spawn,
        timeout: Duration,
        max_stdout: usize,
    ) -> Result<Captured, CliError> {
        let mut child = spawn
            .start(&self.environment)
            .map_err(|source| CliError::Start {
                path: self.path.clone(),
                source,
            })?;
        let stdout = child.stdout.take();
        let stderr = child.stderr.take();
        let read = async {
            let stdout = async {
                match stdout {
                    Some(stdout) => read_capped(stdout, max_stdout).await,
                    None => Ok((Vec::new(), Overflow::No)),
                }
            };
            let stderr = async {
                match stderr {
                    Some(stderr) => read_tail(stderr, limits::STDERR_TAIL_BYTES).await,
                    None => Tail::new(0),
                }
            };
            let (stdout, stderr) = tokio::join!(stdout, stderr);
            let status = child.wait().await;
            (stdout, stderr, status)
        };
        let finished = tokio::time::timeout(timeout, read).await;
        let Ok((stdout, stderr, status)) = finished else {
            // SIGTERM to its group, so qnx-mac (or the ssh it runs) stops what it started.
            if let Err(error) = child.stop(limits::STOP_TERM_WAIT).await {
                tracing::warn!(command, %error, "couldn't stop a command that timed out");
            }
            return Err(CliError::TimedOut {
                command,
                seconds: timeout.as_secs(),
            });
        };
        let (stdout, stdout_overflow) =
            stdout.map_err(|source| CliError::Read { command, source })?;
        let status = status.map_err(|source| CliError::Read { command, source })?;
        Ok(Captured {
            status: status.code,
            stdout,
            stdout_overflow,
            stderr,
        })
    }

    /// Runs a `--json` command and reads its result.
    async fn json_line(&self, command: &'static str, args: &[&str]) -> Result<Vec<u8>, CliError> {
        let captured = self
            .capture(
                command,
                self.command(args.iter().copied()),
                limits::QUICK_COMMAND_TIMEOUT,
                limits::CLI_JSON_MAX_BYTES,
            )
            .await?;
        if captured.stdout_overflow == Overflow::Yes {
            return Err(CliError::TooLarge {
                command,
                max: limits::CLI_JSON_MAX_BYTES,
            });
        }
        last_line(&captured.stdout)
            .map(<[u8]>::to_vec)
            .ok_or_else(|| CliError::NoResult {
                command,
                status: captured.status,
                stderr_tail: captured.stderr.last_lines(5),
            })
    }

    /// Runs `qnx-mac <args>` (a `vm serial` or `serial` command, with `--json` among them) within
    /// `timeout` and reads its result.
    pub async fn serial<T: serde::de::DeserializeOwned>(
        &self,
        command: &'static str,
        args: Vec<String>,
        timeout: Duration,
    ) -> Result<crate::serial::SerialReply<T>, CliError> {
        let captured = self
            .capture(
                command,
                self.command(args),
                timeout,
                limits::CLI_JSON_MAX_BYTES,
            )
            .await?;
        if captured.stdout_overflow == Overflow::Yes {
            return Err(CliError::TooLarge {
                command,
                max: limits::CLI_JSON_MAX_BYTES,
            });
        }
        let line = last_line(&captured.stdout).ok_or_else(|| CliError::NoResult {
            command,
            status: captured.status,
            stderr_tail: captured.stderr.last_lines(5),
        })?;
        crate::serial::parse(command, line)
    }

    /// Runs `qnx-mac <args>` (a `core` command, with `--json` among them) within `timeout` and
    /// reads its result.
    pub async fn core<T: serde::de::DeserializeOwned>(
        &self,
        command: &'static str,
        args: Vec<String>,
        timeout: Duration,
    ) -> Result<crate::core::CoreReply<T>, CliError> {
        let captured = self
            .capture(
                command,
                self.command(args),
                timeout,
                limits::CLI_JSON_MAX_BYTES,
            )
            .await?;
        if captured.stdout_overflow == Overflow::Yes {
            return Err(CliError::TooLarge {
                command,
                max: limits::CLI_JSON_MAX_BYTES,
            });
        }
        let line = last_line(&captured.stdout).ok_or_else(|| CliError::NoResult {
            command,
            status: captured.status,
            stderr_tail: captured.stderr.last_lines(5),
        })?;
        crate::core::parse(command, line)
    }

    /// Runs `qnx-mac <args>` (a `vm forward` command, with `--json` among them) within `timeout`
    /// and reads its result.
    pub async fn forward<T: serde::de::DeserializeOwned>(
        &self,
        command: &'static str,
        args: Vec<String>,
        timeout: Duration,
    ) -> Result<crate::forward::ForwardReply<T>, CliError> {
        let captured = self
            .capture(
                command,
                self.command(args),
                timeout,
                limits::CLI_JSON_MAX_BYTES,
            )
            .await?;
        if captured.stdout_overflow == Overflow::Yes {
            return Err(CliError::TooLarge {
                command,
                max: limits::CLI_JSON_MAX_BYTES,
            });
        }
        let line = last_line(&captured.stdout).ok_or_else(|| CliError::NoResult {
            command,
            status: captured.status,
            stderr_tail: captured.stderr.last_lines(5),
        })?;
        crate::forward::parse(command, line)
    }

    /// Runs `qnx-mac log --json <args>` within `timeout` and reads its result, which is `ok: false`
    /// with its `error` when the log couldn't be read.
    pub async fn log(
        &self,
        args: Vec<String>,
        timeout: Duration,
    ) -> Result<crate::log::LogReport, CliError> {
        let command = "log";
        let captured = self
            .capture(
                command,
                self.command(
                    ["log".to_owned(), "--json".to_owned()]
                        .into_iter()
                        .chain(args),
                ),
                timeout,
                limits::CLI_JSON_MAX_BYTES,
            )
            .await?;
        if captured.stdout_overflow == Overflow::Yes {
            return Err(CliError::TooLarge {
                command,
                max: limits::CLI_JSON_MAX_BYTES,
            });
        }
        let line = last_line(&captured.stdout).ok_or_else(|| CliError::NoResult {
            command,
            status: captured.status,
            stderr_tail: captured.stderr.last_lines(5),
        })?;
        crate::log::parse(command, line)
    }

    /// Runs `qnx-mac coverage report --format json <args>` within `timeout` and reads its result,
    /// which is `ok: false` with its `error` when there is nothing to report on.
    pub async fn coverage_report(
        &self,
        args: Vec<String>,
        timeout: Duration,
    ) -> Result<crate::coverage::CoverageReport, CliError> {
        let command = "coverage report";
        let captured = self
            .capture(
                command,
                self.command(
                    [
                        "coverage".to_owned(),
                        "report".to_owned(),
                        "--format".to_owned(),
                        "json".to_owned(),
                    ]
                    .into_iter()
                    .chain(args),
                ),
                timeout,
                limits::CLI_JSON_MAX_BYTES,
            )
            .await?;
        if captured.stdout_overflow == Overflow::Yes {
            return Err(CliError::TooLarge {
                command,
                max: limits::CLI_JSON_MAX_BYTES,
            });
        }
        let line = last_line(&captured.stdout).ok_or_else(|| CliError::NoResult {
            command,
            status: captured.status,
            stderr_tail: captured.stderr.last_lines(5),
        })?;
        crate::coverage::parse(command, line)
    }

    /// `qnx-mac doctor --json`.
    pub async fn doctor(&self) -> Result<DoctorReport, CliError> {
        let line = self.json_line("doctor", &["doctor", "--json"]).await?;
        parse("doctor", &line)
    }

    /// `qnx-mac vm status --json`, which exits 1 when the VM isn't running; its JSON is read
    /// either way.
    pub async fn vm_status(&self) -> Result<VmOutcome<VmStatus>, CliError> {
        let line = self
            .json_line("vm status", &["vm", "status", "--json"])
            .await?;
        parse_vm("vm status", &line)
    }

    /// `qnx-mac vm stop --json`.
    pub async fn vm_stop(&self) -> Result<VmOutcome<VmStopped>, CliError> {
        let line = self.json_line("vm stop", &["vm", "stop", "--json"]).await?;
        parse_vm("vm stop", &line)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_last_line_is_the_result() {
        assert_eq!(
            last_line(b"noise\n{\"ok\":true}\n\n"),
            Some(&b"{\"ok\":true}"[..])
        );
        assert_eq!(last_line(b"{\"a\":1}\r\n"), Some(&b"{\"a\":1}"[..]));
        assert_eq!(last_line(b"\n \n"), None);
    }

    #[test]
    fn vm_results_are_told_apart_by_ok() {
        let failed = parse_vm::<VmStatus>(
            "vm start",
            br#"{"ok":false,"error":"QEMU is needed to run QNX: brew install qemu"}"#,
        )
        .unwrap();
        assert!(
            matches!(failed, VmOutcome::Failed(VmFailure { ref error, .. }) if error.contains("brew install qemu"))
        );
        let status = parse_vm::<VmStatus>(
            "vm status",
            br#"{"ok":true,"state":"stopped","healthy":false,"pid":null,"ssh_port":null,"ssh_user":"root","ssh_key":"/k","known_hosts":"/h","console":"/c","image_stale":false,"new_field":1}"#,
        )
        .unwrap();
        assert!(matches!(
            status,
            VmOutcome::Done(VmStatus {
                state: VmState::Stopped,
                pid: None,
                ..
            })
        ));
        let renamed = parse_vm::<VmStatus>(
            "vm status",
            br#"{"ok":true,"state":"halted","healthy":false,"pid":null,"ssh_port":null,"ssh_user":"root","ssh_key":"/k","known_hosts":"/h","console":"/c","image_stale":false}"#,
        );
        assert!(
            matches!(renamed, Err(CliError::BadResult { .. })),
            "an unknown state must fail: {renamed:?}"
        );
    }

    #[test]
    fn a_run_cut_short_by_qnx_mac_has_only_some_fields() {
        let run: RunReport = parse(
            "run",
            br#"{"ok":false,"exit_code":126,"error":"unknown run option: --bogus"}"#,
        )
        .unwrap();
        assert_eq!(
            (run.exit_code, run.vm, run.output.as_str()),
            (126, None, "")
        );
        let run: RunReport = parse(
            "run",
            br#"{"ok":false,"exit_code":139,"signal":"SIGSEGV","boot_seconds":10.2,"run_seconds":0.1,"output":"a","stdout":"a","stderr":"","vm":"one-shot"}"#,
        )
        .unwrap();
        assert_eq!(
            (run.signal.as_deref(), run.vm),
            (Some("SIGSEGV"), Some(RunVm::OneShot))
        );
        assert!(parse::<RunReport>("run", br#"{"ok":true,"exit_code":0,"vm":"cloud"}"#).is_err());
    }

    #[tokio::test]
    async fn a_command_that_hangs_is_stopped() {
        let qnx_mac = QnxMac::new(
            PathBuf::from("/bin/sleep"),
            Arc::new(Environment::from_process()),
        );
        let result = qnx_mac
            .capture(
                "sleep",
                qnx_mac.command(["30"]),
                Duration::from_millis(200),
                100,
            )
            .await;
        assert!(matches!(result, Err(CliError::TimedOut { .. })));
    }
}
