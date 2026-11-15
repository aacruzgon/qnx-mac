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
use crate::cli::{RunCore, RunReport, RunVm};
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

/// `qnx_run`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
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
    /// from the status.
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
        }
    }
}

#[tool_router(router = run_tools, vis = "pub(crate)")]
impl Server {
    /// Runs a QNX program and returns its exit status and output. With the persistent VM running
    /// (`qnx_vm_start`) the program is copied in over SSH and runs in about a second; without it,
    /// QNX boots in QEMU for this run alone, which takes a minute or more, so start the VM first
    /// for repeated runs. If the run takes longer than `wait_seconds`, this returns a running job:
    /// call `qnx_job_wait` with its id. Programs run as root on QNX.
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
        spawn = spawn.args(&env).arg(&program).args(&params.args);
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
