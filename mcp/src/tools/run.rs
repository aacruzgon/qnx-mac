//! `qnx_run`: a program on QNX, in the persistent VM or a fresh boot.

use std::time::Duration;

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use super::jobs::start_and_wait;
use super::{JobReply, advice, default_wait, in_range};
use crate::cli::{Memcheck, MemcheckOmitted, RunCore, RunReport, RunVm, UbsanReport};
use crate::jobs::{JobKind, JobSpec, Slot, persistent_vm_running};
use crate::limits;
use crate::paths::Use;
use crate::schema;
use crate::server::{Server, refusal};
use crate::truncate::head_and_tail;

const fn default_timeout() -> u64 {
    limits::RUN_TIMEOUT_DEFAULT_SECONDS
}

const fn default_output() -> u64 {
    // limits::RUN_OUTPUT_DEFAULT_BYTES, as a u64; a test checks they agree.
    16 * 1024
}

/// Whether and how `qnx-mac run --memcheck` checks the program's heap with QNX's librcheck.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum MemcheckChoice {
    /// No heap checking (the default).
    #[default]
    Off,
    /// Report every error and leak, and let the program go on.
    Report,
    /// Look for leaks only, with librcheck's checks of calls off, at about the program's own speed:
    /// for a program that holds many blocks, which `report` makes far slower.
    Leaks,
    /// Stop the program at the first error, with a core file whose stack shows where.
    Abort,
}

/// The heap-checking parameters `qnx_run` and `qnx_cargo_test` share.
#[derive(Debug, Clone, Copy, Default)]
pub struct MemcheckParams {
    /// The mode.
    pub memcheck: MemcheckChoice,
    /// `--memcheck-stacks`.
    pub stacks: bool,
    /// `--memcheck-status`.
    pub status: Option<u64>,
}

/// The largest `memcheck_status`: 124 to 126 are qnx-mac's own statuses, and from 128 a status
/// reads as a signal.
const MEMCHECK_STATUS_MAX: u64 = 123;

/// qnx-mac's options for the heap-checking parameters, or why they can't be given.
pub(crate) fn memcheck_args(params: MemcheckParams) -> Result<Vec<String>, String> {
    let mut args = match params.memcheck {
        MemcheckChoice::Off => {
            if params.stacks || params.status.is_some() {
                return Err(
                    "memcheck_stacks and memcheck_status need memcheck: report, leaks or abort."
                        .to_owned(),
                );
            }
            return Ok(Vec::new());
        }
        MemcheckChoice::Report => vec!["--memcheck".to_owned()],
        MemcheckChoice::Leaks => vec!["--memcheck=leaks".to_owned()],
        MemcheckChoice::Abort => vec!["--memcheck=abort".to_owned()],
    };
    if params.stacks {
        args.push("--memcheck-stacks".to_owned());
    }
    if let Some(status) = params.status {
        let status = in_range("memcheck_status", status, 1, MEMCHECK_STATUS_MAX)
            .map_err(|error| format!("{error}: 124 to 126 are qnx-mac's own statuses, and from 128 a status reads as a signal."))?;
        args.push("--memcheck-status".to_owned());
        args.push(status.to_string());
    }
    Ok(args)
}

/// `qnx_run`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
#[expect(
    clippy::struct_excessive_bools,
    reason = "a tool's parameters, as the model gives them: independent switches, not states of one thing"
)]
pub struct RunParams {
    /// The program: a QNX aarch64le executable (from `qnx_build`) inside a root directory.
    pub program: String,
    /// Arguments for the program, passed as given: at most 256, each at most 4,096 bytes.
    #[serde(default)]
    pub args: Vec<String>,
    /// Files to install next to the program on QNX, on its library search path: shared libraries
    /// it needs, data it reads. Paths inside a root, at most 32.
    #[serde(default)]
    pub files: Vec<String>,
    /// Environment variables for the program on QNX, such as `{"RUST_BACKTRACE": "1"}`: names of
    /// letters, digits and _, values passed exactly, at most 64. The Mac's environment is never
    /// passed; `LD_LIBRARY_PATH` goes after the program's own directory.
    #[serde(default)]
    pub env: std::collections::BTreeMap<String, String>,
    /// Give up after this many seconds, booting QNX included (1 to 3600). The program is then
    /// stopped and `exit_code` is 124.
    #[serde(default = "default_timeout")]
    #[schemars(range(min = 1, max = 3600))]
    pub timeout_seconds: u64,
    /// How long this call waits for the run before returning a running job for `qnx_job_wait`
    /// (0 to 45).
    #[serde(default = "default_wait")]
    #[schemars(range(min = 0, max = 45))]
    pub wait_seconds: u64,
    /// The output returned per stream (output, stdout and stderr), cut to its first quarter and
    /// last three quarters with `omitted_bytes` saying how much was left out (1,024 to 262,144).
    #[serde(default = "default_output")]
    #[schemars(range(min = 1024, max = 262_144))]
    pub max_output_bytes: u64,
    /// Check the program's heap with QNX's librcheck: `report` lists every error (overruns through
    /// string and memory functions, bad and double frees) and leak with `file:line` stacks in
    /// `memcheck`, and lets the program go on; `leaks` looks for leaks only, at about the program's
    /// own speed; `abort` stops it at the first error, with a core file. librcheck checks calls,
    /// not plain loads and stores, nor the stack or globals, and a `memcpy` or `memset` the compiler
    /// inlines goes unseen unless the program is built with `-fno-builtin`: a clean result isn't
    /// proof. `report` looks through every live block on each call, so a program holding many
    /// blocks runs far slower (give a longer `timeout_seconds`, or use `leaks`). `off` by default.
    #[serde(default)]
    pub memcheck: MemcheckChoice,
    /// With `memcheck`, also record where each leaked block was allocated (librcheck then logs every
    /// allocation).
    #[serde(default)]
    pub memcheck_stacks: bool,
    /// With `memcheck`, the exit status (1 to 123) when the program exits 0 but librcheck found
    /// errors or leaks.
    #[serde(default)]
    #[schemars(range(min = 1, max = 123))]
    pub memcheck_status: Option<u64>,
    /// Once the program ends, return what it and its children wrote to QNX's system log (slog2)
    /// during the run in `log`: where drivers, resource managers and programs that call `slog2f()`
    /// or `syslog()` say what went wrong. Works in both kinds of run.
    #[serde(default)]
    pub log: bool,
    /// Bring the program's code coverage profiles back once it ends, for a program (or `files`
    /// library) built with `-fprofile-instr-generate -fcoverage-mapping`: into `coverage_dir`,
    /// where the runs of each program's latest build add up, with a summary in `coverage`
    /// (an earlier build's counts are left out, and said); `qnx_coverage_report` then lists what
    /// never ran. A program that crashes, is killed or times out writes no profile, unless
    /// `coverage_continuous`. Threads' counters race unless built with `-fprofile-update=atomic`.
    #[serde(default)]
    pub coverage: bool,
    /// Continuous mode, for a program built with `-fprofile-continuous` too: the counts survive a
    /// crash, a kill and, in the persistent VM, a timeout; a forking program's parent shows its
    /// lines after `fork()` as not run. Implies `coverage`.
    #[serde(default)]
    pub coverage_continuous: bool,
    /// The coverage directory, inside a root (default: `qnx-coverage` next to the program).
    pub coverage_dir: Option<String>,
}

/// qnx-mac run's `--coverage` options for the parameters, given the program's checked path: none
/// without coverage. The directory is checked to be inside a root.
pub(crate) fn coverage_args(
    roots: &crate::paths::Roots,
    coverage: bool,
    continuous: bool,
    dir: Option<&str>,
    beside: &std::path::Path,
) -> Result<Vec<String>, String> {
    if !coverage && !continuous {
        return match dir {
            Some(_) => Err("coverage_dir needs coverage: true.".to_owned()),
            None => Ok(Vec::new()),
        };
    }
    let dir = match dir {
        Some(dir) => roots
            .check("the coverage directory", dir, None, Use::MayNotExist)
            .map_err(|error| advice::path(&error, roots))?,
        None => beside.join("qnx-coverage"),
    };
    let mut args = vec![format!("--coverage={}", dir.display())];
    if continuous {
        args.push("--coverage-continuous".to_owned());
    }
    Ok(args)
}

/// Bytes left out of each stream.
#[derive(Debug, Clone, Copy, Serialize, JsonSchema)]
pub struct OmittedBytes {
    /// Left out of `output`.
    pub output: u64,
    /// Left out of `stdout`.
    pub stdout: u64,
    /// Left out of `stderr`.
    pub stderr: u64,
}

/// A run's result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct RunResult {
    /// Whether the program exited with status 0. A program that fails or crashes is not an error of
    /// the tool: `exit_code` and signal say what happened.
    pub ok: bool,
    /// The program's exit status, or 124 (timed out), 125 (QEMU stopped), 126 (qnx-mac couldn't run
    /// it), 129, 130 or 143 (interrupted, as after `qnx_job_cancel`).
    pub exit_code: i32,
    /// The signal the status probably means, for a status above 128, such as SIGSEGV for 139.
    pub signal: Option<String>,
    /// `core` when the crash's core file confirms the signal, `status` when it is only inferred
    /// from the status, `memcheck` for a crash that librcheck caught under `memcheck`, `stop` for a
    /// program that a stop signal (SIGSTOP, SIGTSTP, SIGTTIN, SIGTTOU) stopped, which qnx-mac then
    /// ended: nothing would have continued it, and `exit_code` is 128 + the signal's number.
    pub signal_source: Option<String>,
    /// The core file the crash left: when its `id` is set, call `qnx_core_show` with it to see
    /// where every thread was, or `qnx_debug_start` with `mode` core and `core_id` to inspect it.
    pub core: Option<RunCore>,
    /// `persistent` (deployed into the persistent VM over SSH) or `one-shot` (QNX booted for this
    /// run); null if qnx-mac stopped before choosing.
    pub vm: Option<RunVm>,
    /// How long QNX took to boot (0 in the persistent VM).
    pub boot_seconds: Option<f64>,
    /// How long the program ran.
    pub run_seconds: Option<f64>,
    /// How long copying the program to the persistent VM took.
    pub deploy_seconds: Option<f64>,
    /// Standard output and standard error together, in order.
    pub output: String,
    /// Standard output.
    pub stdout: String,
    /// Standard error.
    pub stderr: String,
    /// What went wrong, when qnx-mac couldn't run the program, it timed out or was interrupted.
    pub error: Option<String>,
    /// The end of QNX's console, when QNX didn't finish booting.
    pub console_tail: Option<String>,
    /// Bytes left out of each stream, when any were; a marker line in the text shows where.
    pub omitted_bytes: Option<OmittedBytes>,
    /// What `memcheck` found: errors and leaks (at most 16 together, errors first, with counts of
    /// all and `server_omitted` saying what was left out) and their stacks (at most 8 frames); null
    /// without `memcheck`. `error` says why there is nothing, or less, to report; `signal` is a
    /// crash librcheck caught; `warning` a caveat on a clean `report`.
    pub memcheck: Option<Box<Memcheck>>,
    /// `UBSan`'s runtime reports (a program built with `-fsanitize=undefined`), at most 100: file,
    /// line, column, message; null when there were none.
    pub ubsan: Option<Vec<UbsanReport>>,
    /// With `log`: what the program and its children wrote to QNX's system log during the run, at
    /// most 50 entries, the newest within 16 KiB of JSON (`omitted` counts the rest, and
    /// `server_omitted` those this server left out); `error` says why it is missing. Null without
    /// `log`.
    pub log: Option<Box<crate::log::RunLog>>,
    /// With `coverage`: the coverage directory, this run's profiles (one per module), whether its
    /// counts are whole (`complete`: false after a crash or timeout without continuous mode),
    /// `error` (why there is no profile), `warning`, and the summary of the directory's profiles of
    /// each program's latest build (lines, functions, regions and branches: count, covered,
    /// percent). Null without
    /// `coverage`.
    pub coverage: Option<Box<crate::coverage::RunCoverage>>,
}

impl RunResult {
    /// The result for a report, with each stream cut to `max` bytes.
    pub fn new(report: &RunReport, max: usize) -> Self {
        let cut = |text: &str, already: Option<u64>| {
            let cut = head_and_tail(text, max);
            let omitted =
                crate::convert::u64_of(cut.omitted_bytes).saturating_add(already.unwrap_or(0));
            (cut.text, omitted)
        };
        let (output, output_omitted) = cut(&report.output, report.output_omitted_bytes);
        let (stdout, stdout_omitted) = cut(&report.stdout, report.stdout_omitted_bytes);
        let (stderr, stderr_omitted) = cut(&report.stderr, report.stderr_omitted_bytes);
        let omitted = [output_omitted, stdout_omitted, stderr_omitted]
            .iter()
            .any(|&n| n > 0)
            .then_some(OmittedBytes {
                output: output_omitted,
                stdout: stdout_omitted,
                stderr: stderr_omitted,
            });
        Self {
            ok: report.ok,
            exit_code: report.exit_code,
            signal: report.signal.clone(),
            signal_source: report.signal_source.clone(),
            core: report.core.clone(),
            vm: report.vm,
            boot_seconds: report.boot_seconds,
            run_seconds: report.run_seconds,
            deploy_seconds: report.deploy_seconds,
            output,
            stdout,
            stderr,
            error: report.error.clone(),
            console_tail: report
                .console_tail
                .as_deref()
                .map(|tail| head_and_tail(tail, max).text),
            omitted_bytes: omitted,
            memcheck: report
                .memcheck
                .as_deref()
                .map(|memcheck| Box::new(listed(memcheck))),
            ubsan: report.ubsan.clone(),
            log: report
                .log
                .as_deref()
                .map(|log| Box::new(crate::log::run_listed(log))),
            coverage: report.coverage.clone(),
        }
    }
}

/// A `memcheck` result as the server returns it: at most [`limits::MEMCHECK_LISTED_MAX`] errors and
/// leaks together (errors first), each stack at most [`limits::MEMCHECK_FRAMES_MAX`] frames, and
/// `server_omitted` saying what was left out. qnx-mac lists up to 100 of each, with whole stacks:
/// 87 KB for a crash, which with the streams would pass the clients' output limits.
pub(crate) fn listed(memcheck: &Memcheck) -> Memcheck {
    let mut listed = memcheck.clone();
    let mut omitted = MemcheckOmitted::default();
    let errors = listed.errors.len().min(limits::MEMCHECK_LISTED_MAX);
    let leaks = listed.leaks.len().min(limits::MEMCHECK_LISTED_MAX - errors);
    omitted.errors = crate::convert::u64_of(listed.errors.len() - errors);
    omitted.leaks = crate::convert::u64_of(listed.leaks.len() - leaks);
    listed.errors.truncate(errors);
    listed.leaks.truncate(leaks);
    let stacks = listed
        .errors
        .iter_mut()
        .map(|error| &mut error.stack)
        .chain(listed.leaks.iter_mut().map(|leak| &mut leak.stack));
    for stack in stacks {
        omitted.frames +=
            crate::convert::u64_of(stack.len().saturating_sub(limits::MEMCHECK_FRAMES_MAX));
        stack.truncate(limits::MEMCHECK_FRAMES_MAX);
    }
    listed.server_omitted = (omitted != MemcheckOmitted::default()).then_some(omitted);
    listed
}

#[tool_router(router = run_tools, vis = "pub(crate)")]
impl Server {
    /// Runs a QNX program and returns its exit status and output. With the persistent VM running
    /// (`qnx_vm_start`) the program is copied in over SSH and runs in about a second; without it,
    /// QNX boots in QEMU for this run alone, which takes a minute or more, so start the VM first
    /// for repeated runs. If the run takes longer than `wait_seconds`, this returns a running job:
    /// call `qnx_job_wait` with its id. Programs run as root on QNX. `memcheck` checks the heap with
    /// QNX's librcheck (not a use after free, nor stack and global overruns); a program built with
    /// `-fsanitize=undefined` reports undefined behaviour in `ubsan`; `log` adds what it wrote to
    /// QNX's system log; `coverage` brings back a program's code coverage (built with
    /// `-fprofile-instr-generate -fcoverage-mapping`), for `qnx_coverage_report`.
    #[tool(
        name = "qnx_run",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<RunParams>(),
        output_schema = schema::output::<JobReply<RunResult>>(),
        meta = super::large_result_meta()
    )]
    pub(crate) async fn qnx_run(
        &self,
        Parameters(params): Parameters<RunParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let checked = (|| {
            let timeout = in_range(
                "timeout_seconds",
                params.timeout_seconds,
                1,
                limits::RUN_TIMEOUT_MAX_SECONDS,
            )?;
            let wait = in_range(
                "wait_seconds",
                params.wait_seconds,
                0,
                limits::WAIT_MAX_SECONDS,
            )?;
            let max_output = in_range(
                "max_output_bytes",
                params.max_output_bytes,
                crate::convert::u64_of(limits::RUN_OUTPUT_MIN_BYTES),
                crate::convert::u64_of(limits::RUN_OUTPUT_MAX_BYTES),
            )?;
            Ok::<_, super::RangeError>((timeout, wait, max_output))
        })();
        let (timeout, wait, max_output) = match checked {
            Ok(values) => values,
            Err(error) => return refusal(format!("{error}.")),
        };
        let Ok(max_output) = usize::try_from(max_output) else {
            return refusal("max_output_bytes is too large for this Mac.");
        };
        if params.args.len() > limits::ARGS_MAX {
            return refusal(format!(
                "{} arguments were given; qnx_run takes at most {}.",
                params.args.len(),
                limits::ARGS_MAX
            ));
        }
        if let Some(long) = params
            .args
            .iter()
            .find(|arg| arg.len() > limits::ARG_MAX_BYTES)
        {
            return refusal(format!(
                "An argument is {} bytes long; qnx_run takes at most {} per argument.",
                long.len(),
                limits::ARG_MAX_BYTES
            ));
        }
        if params.files.len() > limits::FILES_MAX {
            return refusal(format!(
                "{} files were given; qnx_run installs at most {}.",
                params.files.len(),
                limits::FILES_MAX
            ));
        }
        let env = match crate::program_env::args(&params.env) {
            Ok(env) => env,
            Err(error) => return refusal(advice::env(&error)),
        };
        let memcheck = match memcheck_args(MemcheckParams {
            memcheck: params.memcheck,
            stacks: params.memcheck_stacks,
            status: params.memcheck_status,
        }) {
            Ok(args) => args,
            Err(message) => return refusal(message),
        };
        let roots = &self.context().roots;
        let program = match roots.check("the program", &params.program, None, Use::ExistingFile) {
            Ok(program) => program,
            Err(error) => return refusal(advice::path(&error, roots)),
        };
        let mut spawn = self
            .context()
            .qnx_mac
            .command(["run", "--json", "--timeout"])
            .arg(timeout.to_string())
            .arg("--max-output")
            .arg(max_output.to_string());
        for file in &params.files {
            match roots.check("the file", file, None, Use::ExistingFile) {
                Ok(file) => spawn = spawn.arg("--file").arg(file),
                Err(error) => return refusal(advice::path(&error, roots)),
            }
        }
        if params.log {
            spawn = spawn.arg("--log");
        }
        let beside = program.parent().unwrap_or(&program).to_path_buf();
        match coverage_args(
            roots,
            params.coverage,
            params.coverage_continuous,
            params.coverage_dir.as_deref(),
            &beside,
        ) {
            Ok(args) => spawn = spawn.args(&args),
            Err(message) => return refusal(message),
        }
        spawn = spawn
            .args(&memcheck)
            .args(&env)
            .arg(&program)
            .args(&params.args);
        let persistent = self
            .context()
            .qnx_mac_home
            .as_deref()
            .is_some_and(persistent_vm_running);
        let (slot, activity) = if persistent {
            (Slot::Persistent, "running the program in the persistent VM")
        } else {
            (
                Slot::OneShot,
                "booting QNX in QEMU and running the program (qnx_vm_start makes later runs fast)",
            )
        };
        let spec = JobSpec {
            kind: JobKind::Run,
            spawn,
            program: Some(program.display().to_string()),
            slot,
            activity,
            output_limit: max_output,
        };
        start_and_wait(self, spec, Duration::from_secs(wait), &context).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_default_output_is_the_limit() {
        assert_eq!(
            usize::try_from(default_output()).unwrap(),
            limits::RUN_OUTPUT_DEFAULT_BYTES
        );
        assert_eq!(default_timeout(), limits::RUN_TIMEOUT_DEFAULT_SECONDS);
    }

    /// A memcheck result as qnx-mac gives it at its largest: 100 errors and 100 leaks, each with a
    /// stack of `frames` frames of QNX's long build paths.
    fn memcheck_of(errors: usize, leaks: usize, frames: usize) -> Memcheck {
        let frame = crate::cli::MemcheckFrame {
            address: "0x31c2cbb3dc".to_owned(),
            function: Some("_Uelf64_load_debuginfo".to_owned()),
            file: Some(
                "/builds/workspace/OSR-libunwind-git_br-qnx-sdp-v1.8.0_be-800/code/src/elfxx.c"
                    .to_owned(),
            ),
            line: Some(881),
            library: Some("/system/lib/libunwind.so.8".to_owned()),
        };
        let block = crate::cli::MemcheckBlock {
            address: Some("0x1537246010".to_owned()),
            bytes: Some(32),
            allocated_by: Some("malloc".to_owned()),
        };
        let error = crate::cli::MemcheckError {
            code: Some(3),
            message: Some("pointer does not point to heap area".to_owned()),
            function: Some("strlen".to_owned()),
            signal: None,
            pid: Some(811_025),
            thread: Some(1),
            block: block.clone(),
            stack: vec![frame.clone(); frames],
        };
        let leak = crate::cli::MemcheckLeak {
            address: block.address.clone(),
            bytes: Some(100),
            allocated_by: Some("malloc".to_owned()),
            pid: Some(811_025),
            stack: vec![frame; frames],
        };
        Memcheck {
            tool: crate::cli::MemcheckTool::Librcheck,
            mode: crate::cli::MemcheckMode::Report,
            stacks: true,
            errors: vec![error; errors],
            leaks: vec![leak; leaks],
            error_count: 154,
            leak_count: 120,
            leaked_bytes: 12_000,
            events_omitted: 74,
            complete: true,
            truncated: false,
            unparsed_events: 0,
            status_applied: false,
            error: None,
            signal: None,
            ended_by_signal: None,
            internal_error_count: 0,
            incomplete_reason: None,
            warning: None,
            server_omitted: None,
        }
    }

    #[test]
    fn memcheck_results_are_listed_in_part_and_say_so() {
        let full = memcheck_of(100, 100, 20);
        let cut = listed(&full);
        assert_eq!((cut.errors.len(), cut.leaks.len()), (16, 0));
        assert!(
            cut.errors
                .iter()
                .all(|error| error.stack.len() == limits::MEMCHECK_FRAMES_MAX)
        );
        assert_eq!(
            cut.server_omitted,
            Some(MemcheckOmitted {
                errors: 84,
                leaks: 100,
                frames: 16 * 12
            })
        );
        assert_eq!(
            (cut.error_count, cut.leak_count, cut.events_omitted),
            (154, 120, 74)
        );
        // Within the budget: under 32 KiB, against 87 KB for qnx-mac's own list of a crash.
        let bytes = serde_json::to_vec(&cut).unwrap().len();
        assert!(bytes < 32 * 1024, "{bytes} bytes");
        assert!(serde_json::to_vec(&full).unwrap().len() > 200 * 1024);
        // Errors first, then leaks in what is left; a small result is whole, with nothing said.
        let few = listed(&memcheck_of(5, 30, 3));
        assert_eq!((few.errors.len(), few.leaks.len()), (5, 11));
        assert_eq!(
            few.server_omitted,
            Some(MemcheckOmitted {
                errors: 0,
                leaks: 19,
                frames: 0
            })
        );
        let small = memcheck_of(2, 2, 8);
        assert_eq!(listed(&small), small);
    }

    #[test]
    fn memcheck_parameters_become_qnx_mac_s_options() {
        let params = |memcheck, stacks, status| MemcheckParams {
            memcheck,
            stacks,
            status,
        };
        assert_eq!(
            memcheck_args(params(MemcheckChoice::Off, false, None)).unwrap(),
            Vec::<String>::new()
        );
        assert_eq!(
            memcheck_args(params(MemcheckChoice::Report, true, Some(3))).unwrap(),
            ["--memcheck", "--memcheck-stacks", "--memcheck-status", "3"]
        );
        assert_eq!(
            memcheck_args(params(MemcheckChoice::Abort, false, Some(123))).unwrap(),
            ["--memcheck=abort", "--memcheck-status", "123"]
        );
        assert_eq!(
            memcheck_args(params(MemcheckChoice::Leaks, true, None)).unwrap(),
            ["--memcheck=leaks", "--memcheck-stacks"]
        );
        for (stacks, status) in [(true, None), (false, Some(3))] {
            let refused = memcheck_args(params(MemcheckChoice::Off, stacks, status)).unwrap_err();
            assert!(refused.contains("need memcheck"), "{refused}");
        }
        for status in [0, 124, 255] {
            let refused =
                memcheck_args(params(MemcheckChoice::Report, false, Some(status))).unwrap_err();
            assert!(
                refused.contains("124 to 126 are qnx-mac's own"),
                "{refused}"
            );
        }
    }

    #[test]
    fn long_output_is_cut_and_counted_with_qnx_mac_s_own_cut() {
        let report = RunReport {
            ok: true,
            exit_code: 0,
            signal: None,
            signal_source: None,
            core: None,
            memcheck: None,
            ubsan: None,
            log: None,
            coverage: None,
            vm: Some(RunVm::Persistent),
            boot_seconds: Some(0.0),
            run_seconds: Some(0.1),
            deploy_seconds: Some(0.2),
            output: "x\n".repeat(5000),
            stdout: "x\n".repeat(5000),
            stderr: String::new(),
            error: None,
            console_tail: None,
            output_omitted_bytes: Some(7),
            stdout_omitted_bytes: None,
            stderr_omitted_bytes: None,
        };
        let result = RunResult::new(&report, 1024);
        let omitted = result.omitted_bytes.unwrap();
        assert_eq!(omitted.output, omitted.stdout + 7);
        assert_eq!(omitted.stderr, 0);
        assert!(result.stdout.len() < 1200);
        let short = RunResult::new(
            &RunReport {
                output: "hi".into(),
                stdout: "hi".into(),
                output_omitted_bytes: None,
                ..report.clone()
            },
            1024,
        );
        assert!(short.omitted_bytes.is_none());
        // qnx-mac's own cut, with the same limit, fits: its marker is the only one, its count the
        // total.
        let marker = "[… 9000 bytes left out by qnx-mac run --max-output …]\n";
        let cut_by_qnx_mac = format!("{}{marker}{}", "a\n".repeat(100), "b\n".repeat(300));
        let cut = RunResult::new(
            &RunReport {
                stdout: cut_by_qnx_mac.clone(),
                stdout_omitted_bytes: Some(9000),
                output_omitted_bytes: None,
                ..report
            },
            1024,
        );
        assert_eq!(cut.stdout, cut_by_qnx_mac);
        assert_eq!(cut.omitted_bytes.unwrap().stdout, 9000);
    }
}
