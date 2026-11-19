//! Every limit the server enforces, as named constants.
//!
//! The tool schemas, the checks in the code and `docs/mcp.md` all use these, so a limit is changed
//! here and nowhere else (docs/rust-style.md, rule 27).

use std::time::Duration;

// ------------------------------------------------------------------------------------- tool calls

/// The longest a tool call waits by itself, in seconds. Codex and Zed end a tool call after 60
/// seconds by default, and progress notifications don't extend that.
pub const WAIT_MAX_SECONDS: u64 = 45;

/// The most a tool call lasts, whatever it waits on: under the 60 seconds after which Codex, Zed
/// and Claude Desktop end a call ([`crate::deadline`]).
pub const CALL_DEADLINE: Duration = Duration::from_secs(44);

/// How long before [`CALL_DEADLINE`] a tool's own waits end, so that it can still build its reply.
pub const CALL_REPLY_MARGIN: Duration = Duration::from_secs(2);
/// How long a tool that starts a job waits for it unless told otherwise, in seconds.
pub const WAIT_DEFAULT_SECONDS: u64 = 40;
/// How long `qnx_debug_resume` waits for the next stop unless told otherwise, in seconds.
pub const RESUME_WAIT_DEFAULT_SECONDS: u64 = 30;
/// The longest `qnx_debug_interrupt` waits for the program to stop, in seconds.
pub const INTERRUPT_WAIT_MAX_SECONDS: u64 = 20;
/// How long `qnx_debug_interrupt` waits unless told otherwise, in seconds.
pub const INTERRUPT_WAIT_DEFAULT_SECONDS: u64 = 10;
/// How often a waiting tool call sends a progress notification.
pub const PROGRESS_INTERVAL: Duration = Duration::from_secs(2);

// ------------------------------------------------------------------------------------------- jobs

/// Finished jobs kept for `qnx_job_wait`, the most recent first.
pub const JOBS_KEPT: usize = 32;
/// How long a finished job is kept.
pub const JOB_RETENTION: Duration = Duration::from_mins(15);
/// How long `qnx_job_cancel` waits for qnx-mac to report what it got after `SIGTERM`.
pub const JOB_CANCEL_WAIT: Duration = Duration::from_secs(15);
/// After the cancel wait, how long a job's qnx-mac gets after `SIGKILL` to be reaped.
pub const JOB_KILL_WAIT: Duration = Duration::from_secs(2);
/// Builds at once: C++ compiles use a lot of memory.
pub const BUILDS_AT_ONCE: usize = 2;
/// Builds waiting for a free slot before more are refused.
pub const BUILDS_QUEUED: usize = 8;
/// One-shot runs (a QEMU boot each) waiting for the one that boots before more are refused.
pub const ONE_SHOT_QUEUED: usize = 4;

// ------------------------------------------------------------------------------------------- runs

/// `qnx_run`'s default `timeout_seconds`, qnx-mac's own default.
pub const RUN_TIMEOUT_DEFAULT_SECONDS: u64 = 300;
/// The longest `timeout_seconds` a run may ask for.
pub const RUN_TIMEOUT_MAX_SECONDS: u64 = 3600;
/// `qnx_vm_start`'s default `timeout_seconds`: an image build and a boot.
pub const VM_START_TIMEOUT_DEFAULT_SECONDS: u64 = 120;
/// The longest `timeout_seconds` a VM start may ask for.
pub const VM_START_TIMEOUT_MAX_SECONDS: u64 = 900;
/// Program output returned per stream by default: `output`, `stdout` and `stderr` together then
/// stay under Claude Code's 25,000-token default.
pub const RUN_OUTPUT_DEFAULT_BYTES: usize = 16 * 1024;
/// The least output per stream a call may ask for.
pub const RUN_OUTPUT_MIN_BYTES: usize = 1024;
/// The most output per stream a call may ask for.
pub const RUN_OUTPUT_MAX_BYTES: usize = 256 * 1024;
/// `memcheck`'s errors and leaks listed in a run's result, together, errors first: with 8 frames
/// each, under 32 KiB even with QNX's long build paths in every frame, which with the streams' 48 KiB
/// stays under Claude Code's 25,000-token default.
pub const MEMCHECK_LISTED_MAX: usize = 16;
/// Frames listed per `memcheck` stack.
pub const MEMCHECK_FRAMES_MAX: usize = 8;
/// The longest line of JSON read from qnx-mac. qnx-mac holds a run's whole output in memory and
/// prints it on one line.
pub const CLI_JSON_MAX_BYTES: usize = 64 * 1024 * 1024;
/// Build diagnostics returned.
pub const BUILD_DIAGNOSTICS_MAX_BYTES: usize = 64 * 1024;
/// A child's standard error kept for messages and logs.
pub const STDERR_TAIL_BYTES: usize = 64 * 1024;
/// Program arguments per call.
pub const ARGS_MAX: usize = 256;
/// Bytes per program or build argument.
pub const ARG_MAX_BYTES: usize = 4096;
/// Files installed next to a program.
pub const FILES_MAX: usize = 32;
/// Environment variables given to a program (`env`).
pub const ENV_MAX: usize = 64;
/// Bytes per environment variable's value.
pub const ENV_VALUE_MAX_BYTES: usize = 4096;
/// Cargo features named in one call.
pub const CARGO_FEATURES_MAX: usize = 64;
/// Bytes per cargo name: a package, target, profile or feature.
pub const CARGO_NAME_MAX_BYTES: usize = 128;
/// How long `qnx-mac doctor`, `vm status`, `vm stop` and similar quick commands may take.
pub const QUICK_COMMAND_TIMEOUT: Duration = Duration::from_secs(40);

// ----------------------------------------------------------------------------------------- VM shell

/// `qnx_vm_shell`'s default `timeout_seconds`.
pub const SHELL_TIMEOUT_DEFAULT_SECONDS: u64 = 30;
/// How long `qnx_vm_processes` waits for `pidin`.
pub const PROCESSES_TIMEOUT: Duration = Duration::from_secs(20);
/// Processes listed by `qnx_vm_processes`.
pub const PROCESSES_MAX: usize = 500;
/// The longest `filter` of `qnx_vm_processes`.
pub const PROCESS_FILTER_MAX_BYTES: usize = 200;

// ------------------------------------------------------------------------------------------- debug

/// Debug sessions at once unless `--max-sessions` says otherwise: each is an emulated x86-64 GDB in
/// a container.
pub const SESSIONS_DEFAULT: usize = 2;
/// The most `--max-sessions` may allow.
pub const SESSIONS_LIMIT: usize = 4;
/// GDB's messages kept from before its first prompt, where it reports a failed attach.
pub const START_LOG_BYTES: usize = 4 * 1024;

/// How often a debug session checks that the persistent VM's QEMU is still there.
pub const VM_WATCH_INTERVAL: Duration = Duration::from_secs(2);

/// Runs in the persistent VM at once unless `--max-runs` says otherwise.
pub const RUNS_DEFAULT: usize = 4;
/// The most `--max-runs` may allow.
pub const RUNS_LIMIT: usize = 8;
/// A session nobody has called a tool on for this long is stopped, unless
/// `--session-idle-timeout` says otherwise.
pub const SESSION_IDLE_DEFAULT: Duration = Duration::from_mins(30);
/// Starting a session: copying the program, `pdebug`, the container and an emulated GDB.
pub const SESSION_START: Duration = Duration::from_secs(180);
/// Tool operations queued behind the one GDB is running, per session.
pub const SESSION_QUEUE: usize = 8;
/// How long GDB has to answer one command while the program is stopped. An evaluation that calls
/// a function in the program may take that long.
pub const MI_COMMAND: Duration = Duration::from_secs(20);
/// After a command times out and GDB is interrupted, how long it has left to answer.
pub const MI_INTERRUPT_GRACE: Duration = Duration::from_secs(5);
/// The longest line of GDB/MI. GDB never writes one this long for the commands the server sends.
pub const MI_LINE_MAX_BYTES: usize = 1024 * 1024;
/// Program output returned with one debug tool's reply.
pub const DEBUG_OUTPUT_PER_REPLY_BYTES: usize = 16 * 1024;
/// Program output kept per session between replies.
pub const DEBUG_OUTPUT_RING_BYTES: usize = 256 * 1024;
/// A variable's value by default in `qnx_debug_variables`.
pub const VALUE_DEFAULT_BYTES: usize = 1024;
/// The least `max_value_bytes` may be.
pub const VALUE_MIN_BYTES: usize = 64;
/// The most `max_value_bytes` may be, and the most an evaluation returns.
pub const VALUE_MAX_BYTES: usize = 16 * 1024;
/// Arguments, and separately locals, returned by `qnx_debug_variables`.
pub const VARIABLES_MAX: usize = 200;
/// Bytes `qnx_debug_memory` reads at most.
pub const MEMORY_MAX_BYTES: usize = 4096;
/// Bytes `qnx_debug_memory` reads by default.
pub const MEMORY_DEFAULT_BYTES: usize = 256;
/// Frames per thread `qnx_debug_stack` returns at most.
pub const FRAMES_MAX: usize = 256;
/// Frames per thread `qnx_debug_stack` returns by default.
pub const FRAMES_DEFAULT: usize = 32;
/// Breakpoints `qnx_debug_start` inserts before the program starts.
pub const START_BREAKPOINTS_MAX: usize = 32;
/// The longest expression, location, condition or console command, in bytes.
pub const EXPRESSION_MAX_BYTES: usize = 4096;
/// The most `ignore_count` may be.
pub const IGNORE_COUNT_MAX: u32 = 1_000_000;
/// Source lines shown on each side of a stop.
pub const SOURCE_CONTEXT_LINES: u32 = 3;
/// The largest source file read for the lines around a stop.
pub const SOURCE_FILE_MAX_BYTES: u64 = 8 * 1024 * 1024;
/// How long stopping a session may take in all.
pub const SESSION_STOP_BUDGET: Duration = Duration::from_secs(25);
/// While stopping: how long a running program has to stop after an interrupt.
pub const STOP_INTERRUPT_WAIT: Duration = Duration::from_secs(5);
/// While stopping: how long GDB has to answer the detach and the exit.
pub const STOP_COMMAND_WAIT: Duration = Duration::from_secs(5);
/// While stopping: how long qnx-mac has to tear the session down after GDB exits.
pub const STOP_EXIT_WAIT: Duration = Duration::from_secs(15);
/// While stopping: how long qnx-mac has after `SIGTERM` before `SIGKILL`.
pub const STOP_TERM_WAIT: Duration = Duration::from_secs(5);
/// A stopped or ended session is kept as a record for this long.
pub const SESSION_RETENTION: Duration = Duration::from_mins(15);

/// Session ids remembered so that none is issued twice: far more than a server starts while an
/// ended session's record is kept ([`SESSION_RETENTION`]).
pub const SESSION_IDS_KEPT: usize = 1024;

// ---------------------------------------------------------------------------------------- shutdown

/// How long the server's shutdown waits for its children.
pub const SHUTDOWN_BUDGET: Duration = Duration::from_secs(10);

/// `qnx_trace`'s `max_mb` when it isn't given: qnx-mac trace's own default.
pub const TRACE_MAX_MB_DEFAULT: u64 = 64;

/// The most `max_mb` a trace may take: QNX holds the raw trace in the VM's RAM (1 GB).
pub const TRACE_MAX_MB_MAX: u64 = 512;

/// The most `max_mb` a `ring` trace may take: the ring is the kernel's memory, and QNX can't allocate
/// a larger one in the VM's 1 GB (`tracelog_start: Not enough memory`).
pub const TRACE_RING_MAX_MB: u64 = 384;

/// The longest `seconds` a trace may record.
pub const TRACE_SECONDS_MAX: f64 = 600.0;

/// The slices `qnx_trace_query` returns when `max_slices` isn't given.
pub const TRACE_QUERY_SLICES_DEFAULT: u64 = 200;

/// The most slices `qnx_trace_query` returns.
pub const TRACE_QUERY_SLICES_MAX: u64 = 500;

// -------------------------------------------------------------------------------------- system log

/// The entries `qnx_log` returns when `lines` isn't given.
pub const LOG_ENTRIES_DEFAULT: u64 = 50;
/// The most entries `qnx_log` returns.
pub const LOG_ENTRIES_MAX: u64 = 100;
/// The most bytes of JSON `qnx_log`'s entries take, as the server writes them, escapes included:
/// the newest that fit are returned, the rest counted. An entry's fields take about 200 bytes besides
/// its message, so 100 entries of ordinary messages fit; but each control character in a message is
/// 6 bytes of JSON (`\u0001`), so 100 messages of 500 of them would be about 320 KB. With the cap
/// the result's text stays under about 50 KB, within Claude Code's 25,000-token default
/// (docs/mcp.md, measured in `log::tests`).
pub const LOG_JSON_MAX_BYTES: usize = 48 * 1024;
/// A log message longer than this is cut. slog2 keeps at most 501 bytes of one (docs/design/log.md),
/// so this is a guard against a later QNX that keeps more.
pub const LOG_MESSAGE_MAX_BYTES: usize = 512;
/// The longest `wait_seconds` of `qnx_log`, within a call's deadline.
pub const LOG_WAIT_MAX_SECONDS: u64 = 40;
/// How long `qnx-mac log` may take beyond its wait: one SSH call that reads the log.
pub const LOG_COMMAND_TIMEOUT: Duration = Duration::from_secs(30);
/// The entries of a run's `log` (`qnx_run`'s `log`) returned, the newest.
pub const RUN_LOG_ENTRIES_MAX: usize = 50;
/// The most bytes of JSON a run's `log` entries take, escapes included, as
/// [`LOG_JSON_MAX_BYTES`]: with the streams' 48 KiB, under Claude Code's 25,000-token default.
pub const RUN_LOG_JSON_MAX_BYTES: usize = 16 * 1024;

/// The source files `qnx_coverage_report` lists, those with the most lines never run first.
pub const COVERAGE_FILES_MAX: usize = 16;
/// The uncovered line ranges, and the functions never run, listed per file.
pub const COVERAGE_RANGES_MAX: usize = 32;
/// How long `qnx-mac coverage report` may take: llvm-profdata and llvm-cov on the Mac.
pub const COVERAGE_REPORT_TIMEOUT: Duration = Duration::from_secs(120);
