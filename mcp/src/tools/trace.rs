//! `qnx_trace` and `qnx_trace_query`: QNX kernel event traces of a program, or of the whole system,
//! in the persistent VM.

use std::path::Path;
use std::time::Duration;

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use super::jobs::start_and_wait;
use super::run::RunResult;
use super::{JobReply, advice, default_wait, in_range};
use crate::jobs::{JobKind, JobSpec, Slot};
use crate::limits;
use crate::paths::Use;
use crate::schema;
use crate::server::{Outcome, Server, refusal, structured};
use crate::trace::{TraceQuery, TraceQueryResult, TraceReport, TraceSummary};

const fn default_timeout() -> u64 {
    limits::RUN_TIMEOUT_DEFAULT_SECONDS
}

const fn default_output() -> u64 {
    // limits::RUN_OUTPUT_DEFAULT_BYTES, as a u64; a test checks they agree.
    16 * 1024
}

const fn default_max_mb() -> u64 {
    limits::TRACE_MAX_MB_DEFAULT
}

const fn yes() -> bool {
    true
}

const fn default_max_slices() -> u64 {
    limits::TRACE_QUERY_SLICES_DEFAULT
}

/// `qnx_trace`'s parameters.
#[expect(
    clippy::struct_excessive_bools,
    reason = "each is a switch of qnx-mac trace's that the model sets on its own"
)]
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct TraceParams {
    /// The program to trace: a QNX aarch64le executable (from `qnx_build`) inside a root directory.
    /// Leave it out, with `seconds`, to trace the whole system.
    #[serde(default)]
    pub program: Option<String>,
    /// Arguments for the program, passed as given: at most 256, each at most 4,096 bytes.
    #[serde(default)]
    pub args: Vec<String>,
    /// Files to install next to the program on QNX, as for `qnx_run`. Paths inside a root, at most 32.
    #[serde(default)]
    pub files: Vec<String>,
    /// Environment variables for the program on QNX, as for `qnx_run`.
    #[serde(default)]
    pub env: std::collections::BTreeMap<String, String>,
    /// The trace file to write, inside a root; replaced if it exists. Default:
    /// `<program>-trace.json` next to the program, or `qnx-trace.json` in the first root.
    #[serde(default)]
    pub output: Option<String>,
    /// Stop recording after this many seconds (0.1 to 600), even if the program still runs. Without a
    /// program, how long to record the whole system.
    #[serde(default)]
    #[schemars(range(min = 0.1, max = 600.0))]
    pub seconds: Option<f64>,
    /// Stop recording after about this many megabytes of raw trace, which QNX holds in RAM (1 to 512;
    /// with `ring`, 1 to 384).
    #[serde(default = "default_max_mb")]
    #[schemars(range(min = 1, max = 512))]
    pub max_mb: u64,
    /// Keep only the last `max_mb` of the recording (at most 384), written when the program ends: for
    /// a long run whose end matters.
    #[serde(default)]
    pub ring: bool,
    /// Fast events: a smaller trace, without priorities or kernel call arguments.
    #[serde(default)]
    pub fast: bool,
    /// Record kernel calls (about a third of a trace).
    #[serde(default = "yes")]
    pub kernel_calls: bool,
    /// Record interrupts.
    #[serde(default = "yes")]
    pub interrupts: bool,
    /// Give up after this many seconds (1 to 3600): the program is stopped, `exit_code` is 124, and
    /// the trace is still written, showing where the program was stuck.
    #[serde(default = "default_timeout")]
    #[schemars(range(min = 1, max = 3600))]
    pub timeout_seconds: u64,
    /// How long this call waits before returning a running job for `qnx_job_wait` (0 to 45).
    #[serde(default = "default_wait")]
    #[schemars(range(min = 0, max = 45))]
    pub wait_seconds: u64,
    /// The program's output returned per stream, as for `qnx_run` (1,024 to 262,144).
    #[serde(default = "default_output")]
    #[schemars(range(min = 1024, max = 262_144))]
    pub max_output_bytes: u64,
}

/// A trace's result: `qnx_run`'s fields for the program, and the trace.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct TraceResult {
    /// The program's run, as `qnx_run` reports it.
    #[serde(flatten)]
    pub run: RunResult,
    /// The trace: its file, for the person to open in ui.perfetto.dev and for `qnx_trace_query`, and
    /// a summary of the program's threads (time in each state, priorities, longest wait), messages,
    /// pulses and user events. Null when no trace was made.
    pub trace: Option<TraceSummary>,
}

impl TraceResult {
    /// The result for a report, with each output stream cut to `max` bytes.
    pub fn new(report: &TraceReport, max: usize) -> Self {
        Self {
            run: RunResult::new(&report.run, max),
            trace: report.trace.clone(),
        }
    }
}

/// `qnx_trace_query`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct TraceQueryParams {
    /// The trace file that `qnx_trace` wrote (its result's `trace.path`), inside a root.
    pub trace: String,
    /// Only this process id.
    #[serde(default)]
    pub pid: Option<u64>,
    /// Only this thread id (with `pid`).
    #[serde(default)]
    pub tid: Option<u64>,
    /// Only what overlaps the time from here, in seconds from the trace's start.
    #[serde(default)]
    pub from_seconds: Option<f64>,
    /// Only what overlaps the time up to here, in seconds from the trace's start.
    #[serde(default)]
    pub to_seconds: Option<f64>,
    /// Only these kinds: `state` (thread states, named with their priority, such as `MUTEX 30`),
    /// `cpu` (which thread each CPU ran), `ipc` (messages, pulses, signals), `user` (user events),
    /// `interrupt`, `kernel` (kernel calls, and those that failed). Default: all.
    #[serde(default)]
    pub kinds: Vec<TraceKind>,
    /// At most this many slices, the earliest (1 to 500).
    #[serde(default = "default_max_slices")]
    #[schemars(range(min = 1, max = 500))]
    pub max_slices: u64,
}

/// A kind of slice in a trace.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum TraceKind {
    /// Thread states.
    State,
    /// Which thread each CPU ran.
    Cpu,
    /// Messages, pulses and signals.
    Ipc,
    /// User events.
    User,
    /// Interrupts.
    Interrupt,
    /// Kernel calls.
    Kernel,
}

impl TraceKind {
    const fn as_str(self) -> &'static str {
        match self {
            Self::State => "state",
            Self::Cpu => "cpu",
            Self::Ipc => "ipc",
            Self::User => "user",
            Self::Interrupt => "interrupt",
            Self::Kernel => "kernel",
        }
    }
}

/// Seconds as qnx-mac's `--seconds` takes them: at most three decimals.
fn seconds_arg(seconds: f64) -> String {
    let text = format!("{seconds:.3}");
    text.trim_end_matches('0').trim_end_matches('.').to_owned()
}

#[tool_router(router = trace_tools, vis = "pub(crate)")]
impl Server {
    /// Records a QNX kernel event trace while a program runs in the persistent VM (start it with
    /// `qnx_vm_start`), or of the whole system for `seconds` with no program: thread states and
    /// priorities (priority inheritance through mutexes and messages shows), messages and replies,
    /// pulses, interrupts, kernel calls and the program's own `trace_logf()` events. Read the
    /// summary in `result.trace`: each thread's time per state (`READY` means it could run but
    /// higher priorities had the CPUs; `MUTEX`, `REPLY`, `SEND`, `RECEIVE` say what it waited on),
    /// the priorities it ran at, its longest wait, and the user events; then `qnx_trace_query` for
    /// the slices of one thread or a time window. The file in `trace.path` is for the person: tell
    /// them to open it in <https://ui.perfetto.dev>. QEMU emulates the CPU, so the trace shows order,
    /// causes and priorities, not real-time durations. A timeout still writes the trace, which shows
    /// where a hung program was stuck. Returns a job like `qnx_run`.
    #[tool(
        name = "qnx_trace",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<TraceParams>(),
        output_schema = schema::output::<JobReply<TraceResult>>(),
        meta = super::large_result_meta()
    )]
    pub(crate) async fn qnx_trace(
        &self,
        Parameters(params): Parameters<TraceParams>,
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
            let max_mb = in_range("max_mb", params.max_mb, 1, limits::TRACE_MAX_MB_MAX)?;
            Ok::<_, super::RangeError>((timeout, wait, max_output, max_mb))
        })();
        let (timeout, wait, max_output, max_mb) = match checked {
            Ok(values) => values,
            Err(error) => return refusal(format!("{error}.")),
        };
        if params.ring && max_mb > limits::TRACE_RING_MAX_MB {
            return refusal(format!(
                "With ring, max_mb is at most {}: QNX can't hold a larger ring in the VM's memory.",
                limits::TRACE_RING_MAX_MB
            ));
        }
        let Ok(max_output) = usize::try_from(max_output) else {
            return refusal("max_output_bytes is too large for this Mac.");
        };
        if let Some(seconds) = params.seconds
            && !(seconds.is_finite() && (0.1..=limits::TRACE_SECONDS_MAX).contains(&seconds))
        {
            return refusal(format!(
                "seconds must be from 0.1 to {}, not {seconds}.",
                limits::TRACE_SECONDS_MAX
            ));
        }
        if params.program.is_none() {
            if params.seconds.is_none() {
                return refusal(
                    "Give a program to trace, or seconds alone to trace the whole system.",
                );
            }
            if !params.args.is_empty() || !params.files.is_empty() || !params.env.is_empty() {
                return refusal(
                    "args, files and env need a program; seconds alone traces the whole system.",
                );
            }
        }
        if params.args.len() > limits::ARGS_MAX {
            return refusal(format!(
                "{} arguments were given; qnx_trace takes at most {}.",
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
                "An argument is {} bytes long; qnx_trace takes at most {} per argument.",
                long.len(),
                limits::ARG_MAX_BYTES
            ));
        }
        if params.files.len() > limits::FILES_MAX {
            return refusal(format!(
                "{} files were given; qnx_trace installs at most {}.",
                params.files.len(),
                limits::FILES_MAX
            ));
        }
        // Only the persistent VM records traces; without it qnx-mac would refuse anyway, but the
        // model learns what to do sooner.
        if !self.vm_running() {
            return refusal(advice::NO_VM);
        }
        let env = match crate::program_env::args(&params.env) {
            Ok(env) => env,
            Err(error) => return refusal(advice::env(&error)),
        };
        let roots = &self.context().roots;
        let program = match &params.program {
            Some(program) => match roots.check("the program", program, None, Use::ExistingFile) {
                Ok(program) => Some(program),
                Err(error) => return refusal(advice::path(&error, roots)),
            },
            None => None,
        };
        // The trace goes next to the program by default, as qnx-mac's goes in the current directory.
        let output = match &params.output {
            Some(output) => output.clone(),
            None => match &program {
                Some(program) => {
                    let name = program
                        .file_name()
                        .map_or_else(|| "qnx".into(), |name| name.to_string_lossy().into_owned());
                    program
                        .with_file_name(format!("{name}-trace.json"))
                        .display()
                        .to_string()
                }
                None => "qnx-trace.json".to_owned(),
            },
        };
        let output = match roots.check("the trace", &output, None, Use::MayNotExist) {
            Ok(output) => output,
            Err(error) => return refusal(advice::path(&error, roots)),
        };
        if output.is_dir() {
            return refusal(format!(
                "{} is a directory: give the trace a file name.",
                output.display()
            ));
        }
        let mut spawn = self
            .context()
            .qnx_mac
            .command(["trace", "--json", "--timeout"])
            .arg(timeout.to_string())
            .arg("--max-output")
            .arg(max_output.to_string())
            .arg("--max-mb")
            .arg(max_mb.to_string())
            .arg("--output")
            .arg(&output);
        if let Some(seconds) = params.seconds {
            spawn = spawn.arg("--seconds").arg(seconds_arg(seconds));
        }
        if params.ring {
            spawn = spawn.arg("--ring");
        }
        if params.fast {
            spawn = spawn.arg("--fast");
        }
        if !params.kernel_calls {
            spawn = spawn.arg("--no-kernel-calls");
        }
        if !params.interrupts {
            spawn = spawn.arg("--no-interrupts");
        }
        for file in &params.files {
            match roots.check("the file", file, None, Use::ExistingFile) {
                Ok(file) => spawn = spawn.arg("--file").arg(file),
                Err(error) => return refusal(advice::path(&error, roots)),
            }
        }
        spawn = spawn.args(&env);
        if let Some(program) = &program {
            spawn = spawn.arg(program).args(&params.args);
        }
        let spec = JobSpec {
            kind: JobKind::Trace,
            spawn,
            program: program
                .as_ref()
                .map(|program| program.display().to_string()),
            slot: Slot::Persistent,
            activity: if program.is_some() {
                "running the program in the persistent VM while QNX records a trace"
            } else {
                "recording a trace of the whole system"
            },
            output_limit: max_output,
        };
        start_and_wait(self, spec, Duration::from_secs(wait), &context).await
    }

    /// Reads a trace that `qnx_trace` wrote and returns its slices, the earliest first: the thread
    /// states, messages, user events and kernel calls of one thread (`pid`, `tid`), of a time
    /// window (`from_seconds`, `to_seconds`), or of some `kinds`, to look closer at what the
    /// summary points to, such as a thread's longest wait. Each slice has its thread's name, its
    /// start and length in seconds of QEMU's emulated clock, and its details. Needs no VM.
    #[tool(
        name = "qnx_trace_query",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<TraceQueryParams>(),
        output_schema = schema::output::<TraceQueryResult>(),
        meta = super::large_result_meta()
    )]
    pub(crate) async fn qnx_trace_query(
        &self,
        Parameters(params): Parameters<TraceQueryParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let max = match in_range(
            "max_slices",
            params.max_slices,
            1,
            limits::TRACE_QUERY_SLICES_MAX,
        ) {
            Ok(max) => max,
            Err(error) => return refusal(format!("{error}.")),
        };
        let Ok(max_slices) = usize::try_from(max) else {
            return refusal("max_slices is too large for this Mac.");
        };
        for (name, value) in [
            ("from_seconds", params.from_seconds),
            ("to_seconds", params.to_seconds),
        ] {
            if value.is_some_and(|value| !value.is_finite() || value < 0.0) {
                return refusal(format!("{name} must be a number of seconds, 0 or more."));
            }
        }
        if params.tid.is_some() && params.pid.is_none() {
            return refusal("tid needs pid: thread ids start at 1 in every process.");
        }
        let roots = &self.context().roots;
        let path = match roots.check("the trace", &params.trace, None, Use::ExistingFile) {
            Ok(path) => path,
            Err(error) => return refusal(advice::path(&error, roots)),
        };
        let query = TraceQuery {
            pid: params.pid,
            tid: params.tid,
            from_seconds: params.from_seconds,
            to_seconds: params.to_seconds,
            kinds: params
                .kinds
                .iter()
                .map(|kind| kind.as_str().to_owned())
                .collect(),
            max_slices,
        };
        // Reading a large trace takes a moment: off the server's threads.
        let read = tokio::task::spawn_blocking(move || query.run(Path::new(&path))).await;
        match read {
            Ok(Ok(result)) => structured(&result, Outcome::Done),
            Ok(Err(error)) => refusal(format!("{error}.")),
            Err(error) => refusal(format!("The trace couldn't be read: {error}.")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_defaults_are_the_limits() {
        assert_eq!(
            usize::try_from(default_output()).unwrap_or(0),
            limits::RUN_OUTPUT_DEFAULT_BYTES
        );
        assert_eq!(default_timeout(), limits::RUN_TIMEOUT_DEFAULT_SECONDS);
        assert_eq!(default_max_mb(), 64);
    }

    #[test]
    fn seconds_are_passed_with_at_most_three_decimals() {
        assert_eq!(seconds_arg(2.0), "2");
        assert_eq!(seconds_arg(0.5), "0.5");
        assert_eq!(seconds_arg(0.12345), "0.123");
        assert_eq!(seconds_arg(600.0), "600");
    }
}
