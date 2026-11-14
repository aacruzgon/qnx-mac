//! The persistent VM: `qnx_vm_start`, `qnx_vm_stop`, `qnx_vm_processes`, and the opt-in
//! `qnx_vm_shell`.

use std::time::Duration;

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncReadExt as _};

use super::jobs::start_and_wait;
use super::{JobReply, NoParams, VmView, advice, default_wait, in_range};
use crate::cli::{VmOutcome, VmState, VmStatus};
use crate::ids::{JobId, SessionId};
use crate::jobs::{JobKind, JobSpec, JobState, Slot, persistent_vm_running};
use crate::limits;
use crate::process::{Signal, Spawn};
use crate::schema;
use crate::server::{Outcome, Server, refusal, structured};
use crate::truncate::{Cut, HeadTail};

const fn default_start_timeout() -> u64 {
    limits::VM_START_TIMEOUT_DEFAULT_SECONDS
}

const fn default_shell_timeout() -> u64 {
    limits::SHELL_TIMEOUT_DEFAULT_SECONDS
}

const fn default_output() -> u64 {
    16 * 1024
}

/// `qnx_vm_start`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct VmStartParams {
    /// Give up after this many seconds, building the VM's image and booting included (1 to 900).
    #[serde(default = "default_start_timeout")]
    #[schemars(range(min = 1, max = 900))]
    pub timeout_seconds: u64,
    /// How long this call waits before returning a running job for `qnx_job_wait` (0 to 45). A
    /// first start, which builds the image, takes longer than one call.
    #[serde(default = "default_wait")]
    #[schemars(range(min = 0, max = 45))]
    pub wait_seconds: u64,
}

/// A VM start's result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct VmStartResult {
    /// Whether the VM is up.
    pub ok: bool,
    /// The VM's state, when it started.
    pub state: Option<VmState>,
    /// Whether it answers over SSH.
    pub healthy: Option<bool>,
    /// Its QEMU's process id.
    pub pid: Option<u32>,
    /// QNX's console log on the Mac.
    pub console: Option<String>,
    /// Whether its image is out of date.
    pub image_stale: Option<bool>,
    /// Whether this start built the image.
    pub image_built: Option<bool>,
    /// Whether the VM was running already.
    pub already_running: Option<bool>,
    /// How long the start took.
    pub seconds: Option<f64>,
    /// The port forwards it applied, each `active`, or `failed` with the reason (a port on the Mac
    /// taken); the VM is up either way.
    pub forwards: Option<Vec<crate::forward::Forward>>,
    /// Why it failed: another run holds the VM, QEMU stopped, or the image build failed.
    pub error: Option<String>,
}

impl VmStartResult {
    /// The result for what `vm start` printed.
    pub fn new(outcome: &VmOutcome<VmStatus>) -> Self {
        match outcome {
            VmOutcome::Done(status) => {
                let view = VmView::from(status);
                Self {
                    ok: status.ok,
                    state: Some(view.state),
                    healthy: Some(view.healthy),
                    pid: view.pid,
                    console: view.console,
                    image_stale: Some(view.image_stale),
                    image_built: status.image_built,
                    already_running: status.already_running,
                    seconds: status.seconds,
                    forwards: Some(view.forwards),
                    error: None,
                }
            }
            VmOutcome::Failed(failure) => Self {
                ok: false,
                state: None,
                healthy: None,
                pid: None,
                console: None,
                image_stale: None,
                image_built: None,
                already_running: None,
                seconds: None,
                forwards: None,
                error: Some(failure.error.clone()),
            },
        }
    }
}

/// `qnx_vm_stop`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct VmStopOutput {
    /// Whether a VM was running.
    pub was_running: bool,
    /// Runs and `qnx-mac debug` sessions still in progress in the VM that stopping it ended: other
    /// clients' or terminals', since this server's own were stopped first; 0 if qnx-mac couldn't
    /// count them.
    pub active_sessions: u32,
    /// Serial bridges and replays that stopping it ended.
    pub serial_detached: u32,
    /// Debug sessions of this server stopped first.
    pub stopped_sessions: Vec<SessionId>,
    /// Runs of this server in the VM cancelled first.
    pub cancelled_jobs: Vec<JobId>,
    /// Why the VM couldn't be stopped, if it couldn't.
    pub error: Option<String>,
}

/// `qnx_vm_processes`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct ProcessesParams {
    /// Only processes whose arguments contain this text (at most 200 bytes).
    pub filter: Option<String>,
}

/// A process on QNX.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct Process {
    /// Its process id, for `qnx_debug_start` with mode attach.
    pub pid: u32,
    /// Its arguments, the program first.
    pub arguments: String,
}

/// `qnx_vm_processes`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct ProcessesOutput {
    /// The processes, at most 500.
    pub processes: Vec<Process>,
    /// Processes left out beyond 500.
    pub omitted: usize,
}

/// `qnx_vm_shell`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct ShellParams {
    /// The command and its arguments, run as given with no shell in between (name sh -c yourself
    /// for one): 1 to 256 strings.
    pub argv: Vec<String>,
    /// Stop waiting after this many seconds (1 to 45); the local ssh is then stopped.
    #[serde(default = "default_shell_timeout")]
    #[schemars(range(min = 1, max = 45))]
    pub timeout_seconds: u64,
    /// The output returned per stream, cut to its first quarter and last three quarters
    /// (1,024 to 262,144).
    #[serde(default = "default_output")]
    #[schemars(range(min = 1024, max = 262_144))]
    pub max_output_bytes: u64,
}

/// Bytes left out of a command's streams.
#[derive(Debug, Clone, Copy, Serialize, JsonSchema)]
pub struct ShellOmitted {
    /// Left out of stdout.
    pub stdout: u64,
    /// Left out of stderr.
    pub stderr: u64,
}

/// `qnx_vm_shell`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct ShellOutput {
    /// The command's exit status; 255 is ssh's own failure; null if it was stopped.
    pub exit_code: Option<i32>,
    /// Whether `timeout_seconds` passed and the local ssh was stopped (the command may go on on QNX
    /// if it ignores the hang-up).
    pub timed_out: bool,
    /// Its standard output.
    pub stdout: String,
    /// Its standard error.
    pub stderr: String,
    /// Bytes left out of each stream, when any were.
    pub omitted_bytes: Option<ShellOmitted>,
}

/// What a short command printed, and how it ended.
#[derive(Debug)]
pub struct Captured {
    /// Its exit status, if it exited.
    pub exit_code: Option<i32>,
    /// Whether it was stopped at its timeout.
    pub timed_out: bool,
    /// Its standard output.
    pub stdout: Cut,
    /// Its standard error.
    pub stderr: Cut,
}

async fn pump(reader: Option<impl AsyncRead + Unpin>, sink: &mut HeadTail) {
    let Some(mut reader) = reader else {
        return;
    };
    let mut chunk = vec![0_u8; 16 * 1024];
    while let Ok(n) = reader.read(&mut chunk).await {
        if n == 0 {
            break;
        }
        sink.push(chunk.get(..n).unwrap_or_default());
    }
}

/// Runs a short command, keeping the ends of its output, and stops it at `timeout` with what it
/// printed so far kept.
pub async fn capture(
    server: &Server,
    spawn: Spawn,
    timeout: Duration,
    max: usize,
) -> std::io::Result<Captured> {
    let mut child = spawn.start(server.context().qnx_mac.environment())?;
    let (stdout, stderr) = (child.stdout.take(), child.stderr.take());
    let (mut out, mut err) = (HeadTail::new(max), HeadTail::new(max));
    let timed_out = {
        let reading = async { tokio::join!(pump(stdout, &mut out), pump(stderr, &mut err)) };
        tokio::pin!(reading);
        if tokio::time::timeout(timeout, &mut reading).await.is_ok() {
            false
        } else {
            child.signal(Signal::Terminate);
            if tokio::time::timeout(limits::STOP_TERM_WAIT, &mut reading)
                .await
                .is_err()
            {
                child.signal(Signal::Kill);
                let _drained = tokio::time::timeout(limits::JOB_KILL_WAIT, &mut reading)
                    .await
                    .is_ok();
            }
            true
        }
    };
    let exit_code = match tokio::time::timeout(limits::JOB_KILL_WAIT, child.wait()).await {
        Ok(Ok(status)) if !timed_out => status.code,
        Ok(Ok(_)) => None,
        _ => {
            child.signal(Signal::Kill);
            None
        }
    };
    Ok(Captured {
        exit_code,
        timed_out,
        stdout: out.finish(),
        stderr: err.finish(),
    })
}

/// Reads `pidin -F '%a %A'`: a process id and its arguments per line, after a header.
pub fn parse_processes(text: &str, filter: Option<&str>) -> ProcessesOutput {
    let mut processes = Vec::new();
    let mut omitted = 0;
    for line in text.lines() {
        let line = line.trim_start();
        let (pid, arguments) = line.split_once(char::is_whitespace).unwrap_or((line, ""));
        let Ok(pid) = pid.parse::<u32>() else {
            continue;
        };
        let arguments = arguments.trim().to_owned();
        if filter.is_some_and(|filter| !arguments.contains(filter)) {
            continue;
        }
        if processes.len() < limits::PROCESSES_MAX {
            processes.push(Process { pid, arguments });
        } else {
            omitted += 1;
        }
    }
    ProcessesOutput { processes, omitted }
}

#[tool_router(router = vm_tools, vis = "pub(crate)")]
impl Server {
    /// Boots the persistent QNX VM, so that `qnx_run` deploys into it over SSH in about a second
    /// instead of booting QNX each time, and so that debugging works. The first start builds the
    /// VM's image and takes longer than one call: while the job's state is running, call
    /// `qnx_job_wait` with its id. The VM keeps running after the client exits; `qnx_vm_stop` stops it.
    #[tool(
        name = "qnx_vm_start",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<VmStartParams>(),
        output_schema = schema::output::<JobReply<VmStartResult>>()
    )]
    pub(crate) async fn qnx_vm_start(
        &self,
        Parameters(params): Parameters<VmStartParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let checked = in_range(
            "timeout_seconds",
            params.timeout_seconds,
            1,
            limits::VM_START_TIMEOUT_MAX_SECONDS,
        )
        .and_then(|timeout| {
            in_range(
                "wait_seconds",
                params.wait_seconds,
                0,
                limits::WAIT_MAX_SECONDS,
            )
            .map(|wait| (timeout, wait))
        });
        let (timeout, wait) = match checked {
            Ok(values) => values,
            Err(error) => return refusal(format!("{error}.")),
        };
        let spec = JobSpec {
            kind: JobKind::VmStart,
            spawn: self
                .context()
                .qnx_mac
                .command(["vm", "start", "--json", "--timeout"])
                .arg(timeout.to_string()),
            program: None,
            slot: Slot::None,
            activity: "booting QNX (and building the VM's image first if needed)",
            output_limit: 0,
        };
        start_and_wait(self, spec, Duration::from_secs(wait), &context).await
    }

    /// Shuts the persistent VM down. This server's debug sessions are stopped and its runs in the
    /// VM cancelled first, since they would fail anyway. A few seconds.
    #[tool(
        name = "qnx_vm_stop",
        annotations(read_only_hint = false, destructive_hint = true, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<NoParams>(),
        output_schema = schema::output::<VmStopOutput>()
    )]
    pub(crate) async fn qnx_vm_stop(
        &self,
        Parameters(NoParams {}): Parameters<NoParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let jobs = &self.context().jobs;
        let runs: Vec<JobId> = jobs
            .list()
            .into_iter()
            .filter(|view| {
                matches!(view.kind, JobKind::Run | JobKind::Trace)
                    && view.slot == Slot::Persistent
                    && view.state == JobState::Running
            })
            .map(|view| view.id)
            .collect();
        let stopped_sessions = self.stop_sessions_for_vm().await;
        let mut cancelled_jobs = Vec::new();
        for id in runs {
            if jobs.cancel(id).await.is_ok() {
                cancelled_jobs.push(id);
            }
        }
        match self.context().qnx_mac.vm_stop().await {
            Ok(VmOutcome::Done(stopped)) => structured(
                &VmStopOutput {
                    was_running: stopped.was_running,
                    active_sessions: stopped.active_sessions,
                    serial_detached: stopped.serial_detached,
                    stopped_sessions,
                    cancelled_jobs,
                    error: None,
                },
                Outcome::Done,
            ),
            Ok(VmOutcome::Failed(failure)) => structured(
                &VmStopOutput {
                    was_running: true,
                    active_sessions: 0,
                    serial_detached: 0,
                    stopped_sessions,
                    cancelled_jobs,
                    error: Some(failure.error),
                },
                Outcome::Failed,
            ),
            Err(error) => refusal(advice::cli(&error)),
        }
    }

    /// Lists the processes running on QNX in the persistent VM, to find the pid for `qnx_debug_start`
    /// with mode attach. Needs the VM running. A few seconds.
    #[tool(
        name = "qnx_vm_processes",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<ProcessesParams>(),
        output_schema = schema::output::<ProcessesOutput>()
    )]
    pub(crate) async fn qnx_vm_processes(
        &self,
        Parameters(params): Parameters<ProcessesParams>,
    ) -> Result<CallToolResult, ErrorData> {
        if params
            .filter
            .as_ref()
            .is_some_and(|filter| filter.len() > limits::PROCESS_FILTER_MAX_BYTES)
        {
            return refusal(format!(
                "The filter is longer than {} bytes; give a shorter part of the arguments.",
                limits::PROCESS_FILTER_MAX_BYTES
            ));
        }
        if !self.vm_running() {
            return refusal(advice::NO_VM);
        }
        // The root shell, with a fixed command: the format qnx-mac's own cleanup reads.
        let spawn = self
            .context()
            .qnx_mac
            .command(["vm", "shell", "--", "pidin", "-F", "%a %A"]);
        let captured = match capture(self, spawn, limits::PROCESSES_TIMEOUT, 1024 * 1024).await {
            Ok(captured) => captured,
            Err(error) => return refusal(format!("qnx-mac couldn't be run: {error}.")),
        };
        if captured.timed_out || captured.exit_code != Some(0) {
            let why = if captured.timed_out {
                "didn't answer in time".to_owned()
            } else {
                format!("exited with {:?}", captured.exit_code)
            };
            return refusal(format!(
                "pidin on QNX {why}: {} Check the VM with qnx_status.",
                captured.stderr.text.trim()
            ));
        }
        structured(
            &parse_processes(&captured.stdout.text, params.filter.as_deref()),
            Outcome::Done,
        )
    }

    /// Runs one command as root on QNX in the persistent VM, with its arguments as given, and
    /// returns its exit status and output. Needs the VM running. A command that ignores the hang-up
    /// may keep running on QNX after `timeout_seconds`.
    #[tool(
        name = "qnx_vm_shell",
        annotations(read_only_hint = false, destructive_hint = true, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<ShellParams>(),
        output_schema = schema::output::<ShellOutput>(),
        meta = super::large_result_meta()
    )]
    pub(crate) async fn qnx_vm_shell(
        &self,
        Parameters(params): Parameters<ShellParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let checked = in_range(
            "timeout_seconds",
            params.timeout_seconds,
            1,
            limits::WAIT_MAX_SECONDS,
        )
        .and_then(|timeout| {
            in_range(
                "max_output_bytes",
                params.max_output_bytes,
                crate::convert::u64_of(limits::RUN_OUTPUT_MIN_BYTES),
                crate::convert::u64_of(limits::RUN_OUTPUT_MAX_BYTES),
            )
            .map(|max| (timeout, max))
        });
        let (timeout, max) = match checked {
            Ok(values) => values,
            Err(error) => return refusal(format!("{error}.")),
        };
        let Ok(max) = usize::try_from(max) else {
            return refusal("max_output_bytes is too large for this Mac.");
        };
        if params.argv.is_empty() || params.argv.len() > limits::ARGS_MAX {
            return refusal(format!(
                "argv must have 1 to {} strings, the command first.",
                limits::ARGS_MAX
            ));
        }
        if params
            .argv
            .iter()
            .any(|arg| arg.len() > limits::ARG_MAX_BYTES || arg.contains('\0'))
        {
            return refusal(format!(
                "Each argument must be at most {} bytes, without NUL.",
                limits::ARG_MAX_BYTES
            ));
        }
        if !self.vm_running() {
            return refusal(advice::NO_VM);
        }
        let spawn = self
            .context()
            .qnx_mac
            .command(["vm", "shell", "--"])
            .args(&params.argv);
        // A cancelled call stops the local ssh, as the timeout does: the future that owns it ends.
        let captured = tokio::select! {
            captured = capture(self, spawn, Duration::from_secs(timeout), max) => captured,
            () = context.ct.cancelled() => return refusal("The call was cancelled."),
        };
        let captured = match captured {
            Ok(captured) => captured,
            Err(error) => return refusal(format!("qnx-mac couldn't be run: {error}.")),
        };
        let omitted = (captured.stdout.omitted_bytes > 0 || captured.stderr.omitted_bytes > 0)
            .then(|| ShellOmitted {
                stdout: crate::convert::u64_of(captured.stdout.omitted_bytes),
                stderr: crate::convert::u64_of(captured.stderr.omitted_bytes),
            });
        structured(
            &ShellOutput {
                exit_code: captured.exit_code,
                timed_out: captured.timed_out,
                stdout: captured.stdout.text,
                stderr: captured.stderr.text,
                omitted_bytes: omitted,
            },
            Outcome::Done,
        )
    }
}

impl Server {
    /// Whether the persistent VM is running, from its state file, without starting a process.
    pub(crate) fn vm_running(&self) -> bool {
        self.context()
            .qnx_mac_home
            .as_deref()
            .is_some_and(persistent_vm_running)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn processes_are_read_from_pidin() {
        let text = "     pid Arguments\n       1 procnto-smp-instr\n  245782 /tmp/qnx-mac-1/threads wait\n  12 \nbad line\n";
        let all = parse_processes(text, None);
        assert_eq!(all.processes.len(), 3);
        assert_eq!(all.processes[1].pid, 245_782);
        assert_eq!(all.processes[1].arguments, "/tmp/qnx-mac-1/threads wait");
        let found = parse_processes(text, Some("threads"));
        assert_eq!(found.processes.len(), 1);
        let many = (1..=600).fold(String::new(), |mut text, pid| {
            use std::fmt::Write as _;
            writeln!(text, "{pid} p").unwrap();
            text
        });
        let listed = parse_processes(&many, None);
        assert_eq!(
            (listed.processes.len(), listed.omitted),
            (limits::PROCESSES_MAX, 100)
        );
    }
}
