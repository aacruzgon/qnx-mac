//! The debug tools: a GDB session on a QNX program that outlives every tool call
//! (docs/mcp.md, "Debug sessions").

use std::time::Duration;

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use super::{in_range, round_seconds};
use crate::core::{CoreEntry, CoreList};
use crate::debug::machine::{
    BreakpointAction, BreakpointSpec, Cleanup, EndReason, Ended, Generation, Inspect, Lifetime,
    Mode, Outcome as SessionOutcome, Phase, ProgramFate, Refusal, Request, ResumeAction, Snapshot,
    StopAt, ThreadSelection, ValueFormat, WatchAccess, refuse_shell_function,
};
use crate::debug::manager::{Handle, ModeName, SessionError, SessionInfo, StartSpec};
use crate::debug::mi::{BreakpointNumber, CommandError, FrameLevel, ThreadId};
use crate::debug::model::{Breakpoint, Memory, SourceLine, Stop, Thread, Variable};
use crate::ids::SessionId;
use crate::limits;
use crate::paths::Use;
use crate::schema;
use crate::server::{Outcome, Server, notify_progress, refusal, structured};

pub use crate::debug::manager::SessionSummary;

// ------------------------------------------------------------------------------------- outputs

/// The state every debug tool returns.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct DebugState {
    /// The session's id, for the other `qnx_debug`_ tools.
    pub session: SessionId,
    /// `starting` (call `qnx_debug_wait`), `stopped` (inspect, resume or stop), `running` (call
    /// `qnx_debug_wait` or `qnx_debug_interrupt`), `exited` (the program ended; call `qnx_debug_stop`) or
    /// `ended` (GDB is gone; `ended` says why).
    pub state: Phase,
    /// Where and why the program stopped, while it is stopped or has exited; null while it runs.
    pub stop: Option<Stop>,
    /// What the program wrote since the previous reply for this session, cut to 16 KiB.
    pub program_output: String,
    /// Bytes of the program's output left out of `program_output`.
    pub program_output_omitted_bytes: u64,
    /// How the session ended, once state is `ended`.
    pub ended: Option<Ended>,
    /// How long since the session started.
    pub elapsed_seconds: f64,
    /// What went wrong with this call when the state alone doesn't say, such as an interrupt that
    /// didn't stop the program; null otherwise.
    pub note: Option<String>,
}

/// `qnx_debug_breakpoint`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct BreakpointsOutput {
    /// The session's state.
    #[serde(flatten)]
    pub debug: DebugState,
    /// Every breakpoint and watchpoint, after the change.
    pub breakpoints: Vec<Breakpoint>,
}

/// `qnx_debug_stack`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct StackOutput {
    /// The session's state.
    #[serde(flatten)]
    pub debug: DebugState,
    /// The current thread (GDB's id).
    pub current_thread: Option<u32>,
    /// The threads asked for, each with its frames, innermost first.
    pub threads: Vec<Thread>,
    /// Frames left out beyond `max_frames`, in all threads.
    pub omitted_frames: usize,
}

/// `qnx_debug_variables`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct VariablesOutput {
    /// The session's state.
    #[serde(flatten)]
    pub debug: DebugState,
    /// The thread the variables are in.
    pub thread: Option<u32>,
    /// The frame's level.
    pub frame: u32,
    /// The function's arguments, at most 200.
    pub arguments: Vec<Variable>,
    /// Its locals, at most 200.
    pub locals: Vec<Variable>,
    /// Arguments left out beyond 200.
    pub omitted_arguments: usize,
    /// Locals left out beyond 200.
    pub omitted_locals: usize,
}

/// `qnx_debug_evaluate`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct EvaluateOutput {
    /// The session's state.
    #[serde(flatten)]
    pub debug: DebugState,
    /// The value, as GDB prints it.
    pub value: String,
    /// Whether it was cut at 16 KiB.
    pub truncated: bool,
}

/// `qnx_debug_memory`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct MemoryOutput {
    /// The session's state.
    #[serde(flatten)]
    pub debug: DebugState,
    /// The bytes read.
    pub memory: Memory,
}

/// `qnx_debug_console`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct ConsoleOutput {
    /// The session's state.
    #[serde(flatten)]
    pub debug: DebugState,
    /// What GDB printed for the command.
    pub output: String,
    /// GDB's error, if the command failed.
    pub error: Option<String>,
}

/// `qnx_debug_stop`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct StopOutput {
    /// The session.
    pub session: SessionId,
    /// `killed` (GDB killed the program it started), `detached` (the attached process keeps
    /// running) or `none` (it had exited, or was a core file).
    pub program: ProgramFate,
    /// `clean`, or `forced` if qnx-mac had to be killed (its watchdog removes what it left).
    pub cleanup: Cleanup,
    /// qnx-mac's exit status.
    pub exit_status: Option<i32>,
    /// What the program wrote since the previous reply.
    pub program_output: String,
    /// Bytes of it left out.
    pub program_output_omitted_bytes: u64,
}

// ------------------------------------------------------------------------------------- parameters

/// How `qnx_debug_start` starts a session.
#[derive(Debug, Clone, Copy, Default, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum ModeParam {
    /// Start the program under GDB.
    #[default]
    Launch,
    /// Attach to a process already running on QNX (`pid`, from `qnx_vm_processes`).
    Attach,
    /// Examine a core file (`core`).
    Core,
}

/// Where a launched program first stops.
#[derive(Debug, Clone, Copy, Default, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum StopAtParam {
    /// At `main`.
    #[default]
    Main,
    /// At the first of `breakpoints` that is hit, or the end.
    FirstBreakpoint,
}

const fn default_resume_wait() -> u64 {
    limits::RESUME_WAIT_DEFAULT_SECONDS
}

const fn default_interrupt_wait() -> u64 {
    limits::INTERRUPT_WAIT_DEFAULT_SECONDS
}

const fn default_frames() -> u64 {
    32
}

const fn default_value_bytes() -> u64 {
    1024
}

const fn default_memory_bytes() -> u64 {
    256
}

/// `qnx_debug_start`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct StartParams {
    /// `launch` (default), `attach` (needs `pid`) or `core` (needs `core_id` or `core`).
    #[serde(default)]
    pub mode: ModeParam,
    /// The program, inside a root: built with -g (and -O0) for sources and variables. Not needed
    /// with `core_id`, which opens the kept copy of the binary that crashed.
    pub program: Option<String>,
    /// Arguments for a launched program. qnx-mac refuses an empty one, one starting with <, > or 2>,
    /// and control characters.
    #[serde(default)]
    pub args: Vec<String>,
    /// Files to install next to the program, as for `qnx_run` (paths inside a root, at most 32).
    #[serde(default)]
    pub files: Vec<String>,
    /// For launch: environment variables for the program, as for `qnx_run`.
    #[serde(default)]
    pub env: std::collections::BTreeMap<String, String>,
    /// For attach: the process on QNX, from `qnx_vm_processes`.
    pub pid: Option<u32>,
    /// For core: a core file inside a root, or an absolute path on QNX such as
    /// /data/var/dumper/app.core. `core_id` is simpler for a crash from `qnx_run`.
    pub core: Option<String>,
    /// For core: a kept core's id, from `qnx_run`'s `core` or `qnx_core_list`, or `latest`. Opens
    /// it with the binary that crashed, kept with it, and needs no VM.
    pub core_id: Option<String>,
    /// For launch: locations to break at before the program starts (`function`, `file:line`,
    /// `*address`), at most 32; ones in shared libraries not loaded yet are kept pending.
    #[serde(default)]
    pub breakpoints: Vec<String>,
    /// For launch: stop first at `main` (default) or at the `first_breakpoint` hit.
    #[serde(default)]
    pub stop_at: StopAtParam,
    /// How long this call waits for the first stop before returning state starting or running
    /// for `qnx_debug_wait` (0 to 45). Starting takes from several seconds to a minute.
    #[serde(default = "super::default_wait")]
    #[schemars(range(min = 0, max = 45))]
    pub wait_seconds: u64,
}

/// `qnx_debug_wait`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct WaitParams {
    /// The session.
    pub session: SessionId,
    /// How long to wait while the state is starting or running (1 to 45).
    #[serde(default = "super::default_wait")]
    #[schemars(range(min = 1, max = 45))]
    pub wait_seconds: u64,
}

/// How to resume.
#[derive(Debug, Clone, Copy, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum ResumeParam {
    /// Until a breakpoint, a signal or the end.
    Continue,
    /// One source line, stepping over calls.
    Next,
    /// One source line, stepping into calls.
    Step,
    /// Until the current function returns; the stop has `return_value`.
    Finish,
    /// Until a line after the current one (leaving a loop), or `location`.
    Until,
    /// One machine instruction, over calls.
    NextInstruction,
    /// One machine instruction, into calls.
    StepInstruction,
}

/// `qnx_debug_resume`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct ResumeParams {
    /// The session.
    pub session: SessionId,
    /// `continue`, `next`, `step`, `finish`, `until`, `next_instruction` or `step_instruction`.
    pub action: ResumeParam,
    /// For until: where to run to.
    pub location: Option<String>,
    /// The thread to step (GDB's id; default the current one).
    pub thread: Option<u32>,
    /// How long to wait for the next stop before returning state running (0 to 45).
    #[serde(default = "default_resume_wait")]
    #[schemars(range(min = 0, max = 45))]
    pub wait_seconds: u64,
}

/// `qnx_debug_interrupt`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct InterruptParams {
    /// The session.
    pub session: SessionId,
    /// How long to wait for the program to stop (1 to 20).
    #[serde(default = "default_interrupt_wait")]
    #[schemars(range(min = 1, max = 20))]
    pub wait_seconds: u64,
}

/// What to do with breakpoints.
#[derive(Debug, Clone, Copy, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum BreakpointActionParam {
    /// Insert one (`location`, or `kind: watchpoint` with `location` as the expression).
    Insert,
    /// Delete one (`number`).
    Delete,
    /// Enable one (`number`).
    Enable,
    /// Disable one (`number`).
    Disable,
    /// List them.
    List,
}

/// A breakpoint or a watchpoint.
#[derive(Debug, Clone, Copy, Default, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum KindParam {
    /// Stop at a location.
    #[default]
    Breakpoint,
    /// Stop when an expression's value is accessed.
    Watchpoint,
}

/// Which accesses a watchpoint stops on.
#[derive(Debug, Clone, Copy, Default, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum WatchParam {
    /// Writes (default).
    #[default]
    Write,
    /// Reads.
    Read,
    /// Reads and writes.
    Access,
}

/// Whether a breakpoint stays.
#[derive(Debug, Clone, Copy, Default, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum LifetimeParam {
    /// It stays (default).
    #[default]
    Permanent,
    /// It is deleted when hit.
    Temporary,
}

/// `qnx_debug_breakpoint`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct BreakpointParams {
    /// The session.
    pub session: SessionId,
    /// `insert`, `delete`, `enable`, `disable` or `list`.
    pub action: BreakpointActionParam,
    /// For insert: where (`function`, `file:line`, `*address`), or for a watchpoint the expression
    /// to watch.
    pub location: Option<String>,
    /// For insert: `breakpoint` (default) or `watchpoint`.
    #[serde(default)]
    pub kind: KindParam,
    /// For a watchpoint: stop on `write` (default), `read` or `access`.
    #[serde(default)]
    pub watch: WatchParam,
    /// For insert: stop only when this expression is true.
    pub condition: Option<String>,
    /// For insert: hits to ignore before stopping (0 to 1,000,000).
    #[schemars(range(min = 0, max = 1_000_000))]
    pub ignore_count: Option<u32>,
    /// For insert: `permanent` (default) or `temporary` (deleted when hit).
    #[serde(default)]
    pub lifetime: LifetimeParam,
    /// For insert of a breakpoint: stop only in this thread (GDB's id).
    pub thread: Option<u32>,
    /// For delete, enable and disable: the breakpoint's number, from the list.
    pub number: Option<u32>,
}

/// Which threads to show.
#[derive(Debug, Clone, Copy, Default, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum ThreadsParam {
    /// The current thread (default), or `thread`.
    #[default]
    Current,
    /// Every thread.
    All,
}

/// `qnx_debug_stack`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct StackParams {
    /// The session.
    pub session: SessionId,
    /// `current` (default) or `all` threads.
    #[serde(default)]
    pub threads: ThreadsParam,
    /// One thread (GDB's id) instead of the current one.
    pub thread: Option<u32>,
    /// Frames per thread (1 to 256).
    #[serde(default = "default_frames")]
    #[schemars(range(min = 1, max = 256))]
    pub max_frames: u64,
}

/// `qnx_debug_variables`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct VariablesParams {
    /// The session.
    pub session: SessionId,
    /// The thread (GDB's id; default the current one).
    pub thread: Option<u32>,
    /// The frame's level (0, the innermost, by default), from `qnx_debug_stack`.
    #[serde(default)]
    pub frame: u32,
    /// The longest value returned, cut with … (64 to 16,384).
    #[serde(default = "default_value_bytes")]
    #[schemars(range(min = 64, max = 16_384))]
    pub max_value_bytes: u64,
}

/// How to format a value.
#[derive(Debug, Clone, Copy, Default, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum FormatParam {
    /// As GDB prints it (default).
    #[default]
    Natural,
    /// Hexadecimal.
    Hex,
    /// Decimal.
    Decimal,
    /// Octal.
    Octal,
    /// Binary.
    Binary,
}

/// `qnx_debug_evaluate`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct EvaluateParams {
    /// The session.
    pub session: SessionId,
    /// A C or C++ expression (at most 4,096 bytes). It may call functions in the program.
    pub expression: String,
    /// The thread (GDB's id; default the current one).
    pub thread: Option<u32>,
    /// The frame's level (default 0).
    #[serde(default)]
    pub frame: u32,
    /// `natural` (default), `hex`, `decimal`, `octal` or `binary`.
    #[serde(default)]
    pub format: FormatParam,
}

/// `qnx_debug_memory`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct MemoryParams {
    /// The session.
    pub session: SessionId,
    /// An expression for the first address, such as `&grand_total` or `0x401000`.
    pub address: String,
    /// How many bytes (1 to 4,096).
    #[serde(default = "default_memory_bytes")]
    #[schemars(range(min = 1, max = 4096))]
    pub bytes: u64,
    /// The thread (GDB's id; default the current one).
    pub thread: Option<u32>,
    /// The frame's level (default 0).
    #[serde(default)]
    pub frame: u32,
}

/// `qnx_debug_stop`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct StopParams {
    /// The session.
    pub session: SessionId,
}

/// `qnx_debug_console`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct ConsoleParams {
    /// The session.
    pub session: SessionId,
    /// One GDB command line (at most 4,096 bytes), such as `info sharedlibrary`.
    pub command: String,
}

// ------------------------------------------------------------------------------------- advice

/// What the model is told about a refusal from a session.
pub fn advice(refusal: &Refusal) -> String {
    match refusal {
        Refusal::Starting => "The session is still starting: call qnx_debug_wait until its state is stopped.".to_owned(),
        Refusal::Running => {
            "The program is running; call qnx_debug_interrupt to stop it, or qnx_debug_wait to wait for a breakpoint.".to_owned()
        }
        Refusal::Exited => {
            "The program has exited, so there is nothing to resume or inspect; end the session with qnx_debug_stop and start a new one with qnx_debug_start.".to_owned()
        }
        Refusal::Ended(ended) => ended_advice(ended),
        Refusal::Stopping => "The session is being stopped; start a new one with qnx_debug_start.".to_owned(),
        Refusal::CoreFile => {
            "A core file can't be resumed: inspect it with qnx_debug_stack, qnx_debug_variables, qnx_debug_evaluate and qnx_debug_memory.".to_owned()
        }
        Refusal::QueueFull(count) => {
            format!("{count} requests are already waiting for this session; wait for them, then call this again.")
        }
        Refusal::Gdb { message, log } => {
            let log = if log.is_empty() { String::new() } else { format!(" GDB also said: {log}") };
            format!("GDB said: {}{log}", sentence_end(message))
        }
        Refusal::Unreadable(what) => format!("GDB's answer to {what} couldn't be read; try again, or stop the session with qnx_debug_stop."),
        Refusal::NoAnswer => {
            "GDB stopped answering, so the session is being stopped; start a new one with qnx_debug_start.".to_owned()
        }
        Refusal::NothingToExamine(message) => format!(
            "{}. Check the pid with qnx_vm_processes, or the core file's path, and start again.",
            message.trim_end_matches('.')
        ),
        Refusal::NoSuchBreakpoint(number) => format!(
            "There is no breakpoint {number}; qnx_debug_breakpoint with action list shows their numbers."
        ),
        Refusal::StillWorking => format!(
            "GDB hasn't answered within the {} seconds a call lasts. The request goes on in the session (or waits \
             for its turn behind another), and its answer is dropped. Call qnx_debug_wait to see the session's \
             state, then ask again; to give up on the session, call qnx_debug_stop.",
            limits::CALL_DEADLINE.as_secs()
        ),
        Refusal::VmGone => {
            "The persistent VM went away (its QEMU crashed or was killed), so GDB lost the program and the session is \
             ending. Start the VM again with qnx_vm_start, then a new session with qnx_debug_start."
                .to_owned()
        }
        Refusal::ShellFunction(what) => format!(
            "{} uses $_shell, which this server turns off: it would run a command in the tools container, not on QNX. To run a command on QNX, use qnx_vm_shell if the user has turned it on.",
            capitalized(what)
        ),
        Refusal::Command(CommandError::ControlCharacter { what }) => format!(
            "{} contains a control character, such as a newline, which GDB/MI can't take; give it on one line.",
            capitalized(what)
        ),
    }
}

fn capitalized(text: &str) -> String {
    let mut chars = text.chars();
    chars
        .next()
        .map(|first| first.to_uppercase().chain(chars).collect())
        .unwrap_or_default()
}

fn sentence_end(text: &str) -> String {
    let text = text.trim();
    if text.ends_with(['.', '?', '!']) {
        text.to_owned()
    } else {
        format!("{text}.")
    }
}

fn ended_advice(ended: &Ended) -> String {
    let why = match ended.reason {
        EndReason::Stopped => "it was stopped with qnx_debug_stop",
        EndReason::IdleTimeout => "no tool used it for the server's idle timeout",
        EndReason::VmStopped => "qnx_vm_stop shut the VM down",
        EndReason::ServerShutdown => "the server is shutting down",
        EndReason::StartFailed => "qnx-mac couldn't start it",
        EndReason::StartTimedOut => "it didn't start within 180 seconds",
        EndReason::SetupFailed => "GDB refused to set it up",
        EndReason::GdbExited => "GDB or qnx-mac ended by itself",
        EndReason::GdbStoppedAnswering => "GDB stopped answering",
        EndReason::ProtocolError => "GDB wrote output the server can't read",
        EndReason::VmGone => {
            "the persistent VM went away (its QEMU crashed or was killed), so GDB lost the program; start the VM \
             again with qnx_vm_start first"
        }
    };
    let detail = ended
        .gdb_message
        .clone()
        .filter(|message| !message.is_empty())
        .or_else(|| {
            (!ended.stderr_tail.trim().is_empty()).then(|| ended.stderr_tail.trim().to_owned())
        })
        .map(|detail| format!(" It said: {detail}"))
        .unwrap_or_default();
    format!("The session has ended: {why}.{detail} Start a new one with qnx_debug_start.")
}

fn session_error(error: &SessionError) -> String {
    match error {
        SessionError::Limit(_) => format!(
            "{error}: stop one with qnx_debug_stop (qnx_status lists them), then start again."
        ),
        SessionError::AlreadyAttached { .. } => format!(
            "{}: QNX lets one debugger attach at a time. Use that session, or stop it with qnx_debug_stop first.",
            capitalized(&error.to_string())
        ),
        SessionError::Unknown(_) => format!(
            "{error}: session ids come from qnx_debug_start, and qnx_status lists the sessions."
        ),
        SessionError::Start(_) | SessionError::ShuttingDown => {
            format!("{}.", capitalized(&error.to_string()))
        }
    }
}

// ------------------------------------------------------------------------------------- helpers

/// Lines of source around a stop, if the file may be read.
async fn source_lines(server: &Server, stop: &Stop) -> Vec<SourceLine> {
    let Some(frame) = &stop.frame else {
        return Vec::new();
    };
    let (Some(fullname), Some(line)) = (&frame.fullname, frame.line) else {
        return Vec::new();
    };
    let Some(path) = server
        .context()
        .roots
        .may_read_source(std::path::Path::new(fullname))
    else {
        return Vec::new();
    };
    let too_big = tokio::fs::metadata(&path)
        .await
        .map_or(true, |meta| meta.len() > limits::SOURCE_FILE_MAX_BYTES);
    if too_big {
        return Vec::new();
    }
    let Ok(bytes) = tokio::fs::read(&path).await else {
        return Vec::new();
    };
    let first = line.saturating_sub(limits::SOURCE_CONTEXT_LINES).max(1);
    let last = line.saturating_add(limits::SOURCE_CONTEXT_LINES);
    String::from_utf8_lossy(&bytes)
        .lines()
        .zip(1_u32..)
        .filter(|(_, number)| (first..=last).contains(number))
        .map(|(text, number)| SourceLine {
            line: number,
            text: text.to_owned(),
        })
        .collect()
}

/// The state of a session for a reply, taking the program's output since the last one.
async fn state(server: &Server, id: SessionId, handle: &Handle, snapshot: Snapshot) -> DebugState {
    let (program_output, program_output_omitted_bytes) = handle.take_output();
    let stop = match snapshot.stop {
        Some(mut stop) if matches!(snapshot.phase, Phase::Stopped | Phase::Exited) => {
            stop.source = source_lines(server, &stop).await;
            Some(stop)
        }
        _ => None,
    };
    DebugState {
        session: id,
        state: snapshot.phase,
        stop,
        program_output,
        program_output_omitted_bytes,
        ended: snapshot.ended,
        elapsed_seconds: round_seconds(handle.elapsed().as_secs_f64()),
        note: None,
    }
}

/// Whether a session has settled: neither starting nor running.
fn settled(snapshot: &Snapshot) -> bool {
    !matches!(snapshot.phase, Phase::Starting | Phase::Running)
}

/// Whether the run of `generation` has ended.
fn stopped_after(snapshot: &Snapshot, generation: Generation) -> bool {
    snapshot.generation > generation
        || (snapshot.generation == generation && snapshot.phase != Phase::Running)
}

/// Waits for `done`, with a progress notification every two seconds.
async fn wait_with_progress(
    handle: &Handle,
    budget: Duration,
    context: &RequestContext<RoleServer>,
    done: impl Fn(&Snapshot) -> bool + Copy,
) -> Snapshot {
    let deadline = tokio::time::Instant::now() + crate::deadline::budget(budget);
    loop {
        let left = deadline.saturating_duration_since(tokio::time::Instant::now());
        let snapshot = handle
            .wait_until(left.min(limits::PROGRESS_INTERVAL), done)
            .await;
        if done(&snapshot)
            || snapshot.phase == Phase::Ended
            || tokio::time::Instant::now() >= deadline
        {
            return snapshot;
        }
        let message = match snapshot.phase {
            Phase::Starting => "starting the debug session: copying the program, pdebug, GDB",
            _ => "the program is running",
        };
        notify_progress(context, handle.elapsed(), message).await;
    }
}

fn thread(id: Option<u32>) -> Option<ThreadId> {
    id.map(ThreadId::new)
}

fn text_param(what: &'static str, text: &str) -> Result<(), String> {
    if text.len() > limits::EXPRESSION_MAX_BYTES {
        return Err(format!(
            "{} is longer than {} bytes.",
            capitalized(what),
            limits::EXPRESSION_MAX_BYTES
        ));
    }
    refuse_shell_function(what, text).map_err(|refusal| advice(&refusal))
}

/// Stops a session that a dropped `qnx_debug_start` call leaves without an id.
struct StopOnDrop(Option<Handle>);

impl Drop for StopOnDrop {
    fn drop(&mut self) {
        if let Some(handle) = self.0.take() {
            tracing::info!("a qnx_debug_start call was dropped; stopping its session");
            handle.stop_in_background(EndReason::Stopped);
        }
    }
}

impl Server {
    fn session(&self, id: SessionId) -> Result<Handle, String> {
        self.context()
            .sessions
            .get(id)
            .map_err(|error| session_error(&error))
    }

    /// The sessions, for `qnx_status`.
    pub(crate) fn session_summaries(&self) -> Vec<SessionSummary> {
        self.context().sessions.list()
    }

    /// Stops every session before the VM goes, returning their ids.
    pub(crate) async fn stop_sessions_for_vm(&self) -> Vec<SessionId> {
        self.context().sessions.stop_all(EndReason::VmStopped).await
    }

    /// Runs an inspection and builds the reply from its outcome.
    async fn inspect<T: Serialize>(
        &self,
        id: SessionId,
        request: Inspect,
        build: impl FnOnce(DebugState, SessionOutcome) -> Option<T>,
    ) -> Result<CallToolResult, ErrorData> {
        let handle = match self.session(id) {
            Ok(handle) => handle,
            Err(message) => return refusal(message),
        };
        let outcome = match handle.request(Request::Inspect(request)).await {
            Ok(outcome) => outcome,
            Err(refused) => return refusal(advice(&refused)),
        };
        let debug = state(self, id, &handle, handle.snapshot()).await;
        match build(debug, outcome) {
            Some(output) => structured(&output, Outcome::Done),
            None => refusal("GDB's answer didn't match the request; try again."),
        }
    }
}

#[tool_router(router = debug_tools, vis = "pub(crate)")]
impl Server {
    /// Starts a GDB session on a QNX program in the persistent VM (start it with `qnx_vm_start)`:
    /// launch the program and stop at main (or at the first of `breakpoints`), attach to a running
    /// process (`pid`, from `qnx_vm_processes`), or examine a core file. Build the program with -g -O0
    /// for sources and variables. Starting takes several seconds to a minute: while the state is
    /// starting or running, call `qnx_debug_wait`. End every session with `qnx_debug_stop`.
    #[tool(
        name = "qnx_debug_start",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<StartParams>(),
        output_schema = schema::output::<DebugState>()
    )]
    pub(crate) async fn qnx_debug_start(
        &self,
        Parameters(params): Parameters<StartParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let wait = match in_range(
            "wait_seconds",
            params.wait_seconds,
            0,
            limits::WAIT_MAX_SECONDS,
        ) {
            Ok(wait) => wait,
            Err(error) => return refusal(format!("{error}.")),
        };
        let kept = match &params.core_id {
            Some(id) => match self.kept_core(id).await {
                Ok(entry) => Some(entry),
                Err(message) => return refusal(message),
            },
            None => None,
        };
        let spec = match self.start_spec(&params, kept.as_ref()) {
            Ok(spec) => spec,
            Err(message) => return refusal(message),
        };
        let (id, handle) = match self.context().sessions.start(spec) {
            Ok(started) => started,
            Err(error) => return refusal(session_error(&error)),
        };
        let mut guard = StopOnDrop(Some(handle.clone()));
        let snapshot = tokio::select! {
            snapshot = wait_with_progress(&handle, Duration::from_secs(wait), &context, settled) => snapshot,
            () = context.ct.cancelled() => {
                // The client has no session id yet: stopping the session is the only thing that makes sense.
                guard.0 = None;
                let _stopped = handle.request(Request::Stop(EndReason::Stopped)).await;
                return refusal("The call was cancelled, so the session was stopped.");
            }
        };
        guard.0 = None;
        let debug = state(self, id, &handle, snapshot).await;
        let outcome = if debug.state == Phase::Ended {
            Outcome::Failed
        } else {
            Outcome::Done
        };
        structured(&debug, outcome)
    }

    /// Waits while a session is starting or its program is running, for up to `wait_seconds`, and
    /// returns its state: at once if it is stopped, exited or ended. A wait that the client cancels
    /// changes nothing.
    #[tool(
        name = "qnx_debug_wait",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<WaitParams>(),
        output_schema = schema::output::<DebugState>()
    )]
    pub(crate) async fn qnx_debug_wait(
        &self,
        Parameters(params): Parameters<WaitParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let wait = match in_range(
            "wait_seconds",
            params.wait_seconds,
            1,
            limits::WAIT_MAX_SECONDS,
        ) {
            Ok(wait) => wait,
            Err(error) => return refusal(format!("{error}.")),
        };
        let handle = match self.session(params.session) {
            Ok(handle) => handle,
            Err(message) => return refusal(message),
        };
        handle.touch();
        let snapshot = tokio::select! {
            snapshot = wait_with_progress(&handle, Duration::from_secs(wait), &context, settled) => snapshot,
            () = context.ct.cancelled() => handle.snapshot(),
        };
        structured(
            &state(self, params.session, &handle, snapshot).await,
            Outcome::Done,
        )
    }

    /// Resumes the stopped program: continue, next, step, finish (the stop has `return_value`),
    /// until, `next_instruction` or `step_instruction`, then waits up to `wait_seconds` for the next stop.
    /// If the program is still running then, the state is running: call `qnx_debug_wait` or
    /// `qnx_debug_interrupt`. A cancelled wait leaves the program running.
    #[tool(
        name = "qnx_debug_resume",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<ResumeParams>(),
        output_schema = schema::output::<DebugState>()
    )]
    pub(crate) async fn qnx_debug_resume(
        &self,
        Parameters(params): Parameters<ResumeParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let wait = match in_range(
            "wait_seconds",
            params.wait_seconds,
            0,
            limits::WAIT_MAX_SECONDS,
        ) {
            Ok(wait) => wait,
            Err(error) => return refusal(format!("{error}.")),
        };
        if let Some(location) = &params.location
            && let Err(message) = text_param("the location", location)
        {
            return refusal(message);
        }
        let action = match params.action {
            ResumeParam::Continue => ResumeAction::Continue,
            ResumeParam::Next => ResumeAction::Next,
            ResumeParam::Step => ResumeAction::Step,
            ResumeParam::Finish => ResumeAction::Finish,
            ResumeParam::Until => ResumeAction::Until(params.location.clone()),
            ResumeParam::NextInstruction => ResumeAction::NextInstruction,
            ResumeParam::StepInstruction => ResumeAction::StepInstruction,
        };
        if params.location.is_some() && !matches!(params.action, ResumeParam::Until) {
            return refusal("location is only for action until.");
        }
        let handle = match self.session(params.session) {
            Ok(handle) => handle,
            Err(message) => return refusal(message),
        };
        let generation = match handle
            .request(Request::Resume {
                action,
                thread: thread(params.thread),
            })
            .await
        {
            Ok(SessionOutcome::Resumed(generation)) => generation,
            Ok(_) => {
                return refusal(
                    "GDB's answer to the resume didn't match it; call qnx_debug_wait to see the state.",
                );
            }
            Err(refused) => return refusal(advice(&refused)),
        };
        let snapshot = tokio::select! {
            snapshot = wait_with_progress(&handle, Duration::from_secs(wait), &context, move |s| stopped_after(s, generation)) => snapshot,
            () = context.ct.cancelled() => handle.snapshot(),
        };
        structured(
            &state(self, params.session, &handle, snapshot).await,
            Outcome::Done,
        )
    }

    /// Stops the running program, as a pause does in a debugger, and waits up to `wait_seconds` for
    /// it to stop: the stop's signal is SIGINT. A program that is already stopped is returned as
    /// it is.
    #[tool(
        name = "qnx_debug_interrupt",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<InterruptParams>(),
        output_schema = schema::output::<DebugState>()
    )]
    pub(crate) async fn qnx_debug_interrupt(
        &self,
        Parameters(params): Parameters<InterruptParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let wait = match in_range(
            "wait_seconds",
            params.wait_seconds,
            1,
            limits::INTERRUPT_WAIT_MAX_SECONDS,
        ) {
            Ok(wait) => wait,
            Err(error) => return refusal(format!("{error}.")),
        };
        let handle = match self.session(params.session) {
            Ok(handle) => handle,
            Err(message) => return refusal(message),
        };
        // A cancelled interrupt still finishes: stopping halfway is worse.
        let snapshot = match handle.request(Request::Interrupt).await {
            Ok(SessionOutcome::InterruptSent(generation)) => {
                wait_with_progress(&handle, Duration::from_secs(wait), &context, move |s| {
                    stopped_after(s, generation)
                })
                .await
            }
            Ok(_) => handle.snapshot(),
            Err(refused) => return refusal(advice(&refused)),
        };
        let still_running = snapshot.phase == Phase::Running;
        let mut reply = state(self, params.session, &handle, snapshot).await;
        if still_running {
            // GDB on QNX has been seen to answer an interrupt and never report a stop.
            reply.note = Some(format!(
                "The program didn't stop within {wait} seconds of the interrupt. Call \
                 qnx_debug_interrupt again, or qnx_debug_stop, which ends the session within {} \
                 seconds whatever the program does.",
                limits::SESSION_STOP_BUDGET.as_secs()
            ));
            return structured(&reply, Outcome::Failed);
        }
        structured(&reply, Outcome::Done)
    }

    /// Inserts, deletes, enables, disables or lists breakpoints and watchpoints, and returns the
    /// whole list after the change. Needs the program stopped (a list also works once it has
    /// exited). Locations are `function`, `file:line` or `*address`; ones in shared libraries not
    /// loaded yet are kept pending.
    #[tool(
        name = "qnx_debug_breakpoint",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<BreakpointParams>(),
        output_schema = schema::output::<BreakpointsOutput>()
    )]
    pub(crate) async fn qnx_debug_breakpoint(
        &self,
        Parameters(params): Parameters<BreakpointParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let action = match breakpoint_action(&params) {
            Ok(action) => action,
            Err(message) => return refusal(message),
        };
        self.inspect(
            params.session,
            Inspect::Breakpoint(action),
            |debug, outcome| match outcome {
                SessionOutcome::Breakpoints(breakpoints) => {
                    Some(BreakpointsOutput { debug, breakpoints })
                }
                _ => None,
            },
        )
        .await
    }

    /// Shows the threads of the stopped program and their stacks: the current thread (or `thread`),
    /// or all of them, with up to `max_frames` frames each, innermost first.
    #[tool(
        name = "qnx_debug_stack",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<StackParams>(),
        output_schema = schema::output::<StackOutput>()
    )]
    pub(crate) async fn qnx_debug_stack(
        &self,
        Parameters(params): Parameters<StackParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let max_frames = match in_range(
            "max_frames",
            params.max_frames,
            1,
            crate::convert::u64_of(limits::FRAMES_MAX),
        ) {
            Ok(max) => usize::try_from(max).unwrap_or(limits::FRAMES_MAX),
            Err(error) => return refusal(format!("{error}.")),
        };
        let threads = match (params.threads, params.thread) {
            (ThreadsParam::All, _) => ThreadSelection::All,
            (ThreadsParam::Current, Some(id)) => ThreadSelection::One(ThreadId::new(id)),
            (ThreadsParam::Current, None) => ThreadSelection::Current,
        };
        self.inspect(
            params.session,
            Inspect::Stack {
                threads,
                max_frames,
            },
            |debug, outcome| match outcome {
                SessionOutcome::Stack(report) => Some(StackOutput {
                    debug,
                    current_thread: report.current_thread,
                    threads: report.threads,
                    omitted_frames: report.omitted_frames,
                }),
                _ => None,
            },
        )
        .await
    }

    /// Shows a frame's arguments and locals in the stopped program, with their types. libc++ has no
    /// pretty printers in the SDP, so a `std::string` shows its internal fields.
    #[tool(
        name = "qnx_debug_variables",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<VariablesParams>(),
        output_schema = schema::output::<VariablesOutput>()
    )]
    pub(crate) async fn qnx_debug_variables(
        &self,
        Parameters(params): Parameters<VariablesParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let max = match in_range(
            "max_value_bytes",
            params.max_value_bytes,
            u64::try_from(limits::VALUE_MIN_BYTES).unwrap_or(0),
            crate::convert::u64_of(limits::VALUE_MAX_BYTES),
        ) {
            Ok(max) => usize::try_from(max).unwrap_or(limits::VALUE_DEFAULT_BYTES),
            Err(error) => return refusal(format!("{error}.")),
        };
        let request = Inspect::Variables {
            thread: thread(params.thread),
            frame: FrameLevel::new(params.frame),
            max_value_bytes: max,
        };
        self.inspect(params.session, request, |debug, outcome| match outcome {
            SessionOutcome::Variables {
                thread,
                frame,
                variables,
            } => Some(VariablesOutput {
                debug,
                thread,
                frame,
                arguments: variables.arguments,
                locals: variables.locals,
                omitted_arguments: variables.omitted_arguments,
                omitted_locals: variables.omitted_locals,
            }),
            _ => None,
        })
        .await
    }

    /// Evaluates a C or C++ expression in the stopped program, in a thread and frame, and returns
    /// its value (at most 16 KiB), in natural, hex, decimal, octal or binary format. It may call
    /// functions in the program, unless they were inlined.
    #[tool(
        name = "qnx_debug_evaluate",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<EvaluateParams>(),
        output_schema = schema::output::<EvaluateOutput>()
    )]
    pub(crate) async fn qnx_debug_evaluate(
        &self,
        Parameters(params): Parameters<EvaluateParams>,
    ) -> Result<CallToolResult, ErrorData> {
        if let Err(message) = text_param("the expression", &params.expression) {
            return refusal(message);
        }
        let format = match params.format {
            FormatParam::Natural => ValueFormat::Natural,
            FormatParam::Hex => ValueFormat::Hex,
            FormatParam::Decimal => ValueFormat::Decimal,
            FormatParam::Octal => ValueFormat::Octal,
            FormatParam::Binary => ValueFormat::Binary,
        };
        let request = Inspect::Evaluate {
            expression: params.expression,
            thread: thread(params.thread),
            frame: FrameLevel::new(params.frame),
            format,
        };
        self.inspect(params.session, request, |debug, outcome| match outcome {
            SessionOutcome::Evaluated { value, truncated } => Some(EvaluateOutput {
                debug,
                value,
                truncated,
            }),
            _ => None,
        })
        .await
    }

    /// Reads bytes of the stopped program's memory from an address expression (at most 4,096) and
    /// returns them as hex and ASCII. Fewer bytes come back if the rest isn't readable.
    #[tool(
        name = "qnx_debug_memory",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<MemoryParams>(),
        output_schema = schema::output::<MemoryOutput>()
    )]
    pub(crate) async fn qnx_debug_memory(
        &self,
        Parameters(params): Parameters<MemoryParams>,
    ) -> Result<CallToolResult, ErrorData> {
        if let Err(message) = text_param("the address", &params.address) {
            return refusal(message);
        }
        let bytes = match in_range(
            "bytes",
            params.bytes,
            1,
            crate::convert::u64_of(limits::MEMORY_MAX_BYTES),
        ) {
            Ok(bytes) => usize::try_from(bytes).unwrap_or(limits::MEMORY_DEFAULT_BYTES),
            Err(error) => return refusal(format!("{error}.")),
        };
        let request = Inspect::Memory {
            address: params.address,
            bytes,
            thread: thread(params.thread),
            frame: FrameLevel::new(params.frame),
        };
        self.inspect(params.session, request, |debug, outcome| match outcome {
            SessionOutcome::Memory(memory) => Some(MemoryOutput { debug, memory }),
            _ => None,
        })
        .await
    }

    /// Ends a debug session: a running program is interrupted, an attached process is detached
    /// (it keeps running), a launched program is killed, and qnx-mac removes everything the session
    /// put on QNX and the Mac. The VM stays up. Up to 25 seconds.
    #[tool(
        name = "qnx_debug_stop",
        annotations(read_only_hint = false, destructive_hint = true, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<StopParams>(),
        output_schema = schema::output::<StopOutput>()
    )]
    pub(crate) async fn qnx_debug_stop(
        &self,
        Parameters(params): Parameters<StopParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let handle = match self.session(params.session) {
            Ok(handle) => handle,
            Err(message) => return refusal(message),
        };
        // A cancelled stop still finishes: stopping halfway is worse.
        match handle.request(Request::Stop(EndReason::Stopped)).await {
            Ok(SessionOutcome::Stopped(report)) => {
                let (program_output, program_output_omitted_bytes) = handle.take_output();
                structured(
                    &StopOutput {
                        session: params.session,
                        program: report.program,
                        cleanup: report.cleanup,
                        exit_status: report.exit_status,
                        program_output,
                        program_output_omitted_bytes,
                    },
                    Outcome::Done,
                )
            }
            Ok(_) => refusal(
                "The session's answer to the stop didn't match it; qnx_status shows the session.",
            ),
            Err(refused) => refusal(advice(&refused)),
        }
    }

    /// Runs one GDB console command in a stopped session, such as `info sharedlibrary`, and returns
    /// what GDB printed. This bypasses the server's checks (it can run commands in the tools
    /// container), which is why the user must turn it on.
    #[tool(
        name = "qnx_debug_console",
        annotations(read_only_hint = false, destructive_hint = true, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<ConsoleParams>(),
        output_schema = schema::output::<ConsoleOutput>()
    )]
    pub(crate) async fn qnx_debug_console(
        &self,
        Parameters(params): Parameters<ConsoleParams>,
    ) -> Result<CallToolResult, ErrorData> {
        if params.command.len() > limits::EXPRESSION_MAX_BYTES {
            return refusal(format!(
                "The command is longer than {} bytes.",
                limits::EXPRESSION_MAX_BYTES
            ));
        }
        self.inspect(
            params.session,
            Inspect::Console {
                command: params.command,
            },
            |debug, outcome| match outcome {
                SessionOutcome::Console { output, error } => Some(ConsoleOutput {
                    debug,
                    output,
                    error,
                }),
                _ => None,
            },
        )
        .await
    }
}

fn breakpoint_action(params: &BreakpointParams) -> Result<BreakpointAction, String> {
    let number = || {
        params.number.map(BreakpointNumber::new).ok_or_else(|| {
            "Give the breakpoint's number (qnx_debug_breakpoint with action list shows them)."
                .to_owned()
        })
    };
    Ok(match params.action {
        BreakpointActionParam::List => BreakpointAction::List,
        BreakpointActionParam::Delete => BreakpointAction::Delete(number()?),
        BreakpointActionParam::Enable => BreakpointAction::Enable(number()?),
        BreakpointActionParam::Disable => BreakpointAction::Disable(number()?),
        BreakpointActionParam::Insert => {
            let location = params
                .location
                .clone()
                .ok_or_else(|| "Give the location to insert at.".to_owned())?;
            text_param("the location", &location)?;
            if let Some(condition) = &params.condition {
                text_param("the condition", condition)?;
            }
            if params
                .ignore_count
                .is_some_and(|count| count > limits::IGNORE_COUNT_MAX)
            {
                return Err(format!(
                    "ignore_count must be at most {}.",
                    limits::IGNORE_COUNT_MAX
                ));
            }
            match params.kind {
                KindParam::Breakpoint => BreakpointAction::Insert(BreakpointSpec::Location {
                    location,
                    lifetime: match params.lifetime {
                        LifetimeParam::Permanent => Lifetime::Permanent,
                        LifetimeParam::Temporary => Lifetime::Temporary,
                    },
                    condition: params.condition.clone(),
                    ignore_count: params.ignore_count,
                    thread: thread(params.thread),
                }),
                KindParam::Watchpoint => {
                    if matches!(params.lifetime, LifetimeParam::Temporary)
                        || params.thread.is_some()
                    {
                        return Err("A watchpoint can't be temporary or limited to a thread here; use a breakpoint for that.".to_owned());
                    }
                    BreakpointAction::Insert(BreakpointSpec::Watch {
                        expression: location,
                        access: match params.watch {
                            WatchParam::Write => WatchAccess::Write,
                            WatchParam::Read => WatchAccess::Read,
                            WatchParam::Access => WatchAccess::Access,
                        },
                        condition: params.condition.clone(),
                        ignore_count: params.ignore_count,
                    })
                }
            }
        }
    })
}

impl Server {
    /// The kept core an id names: an id from `qnx_core_list`, a unique start of one, or `latest`.
    async fn kept_core(&self, id: &str) -> Result<CoreEntry, String> {
        if id.is_empty() || id.chars().any(char::is_control) {
            return Err("core_id must be an id from qnx_core_list.".to_owned());
        }
        let reply = self
            .context()
            .qnx_mac
            .core::<CoreList>(
                "core list",
                vec!["core".into(), "list".into(), "--json".into()],
                super::core::QUICK_TIMEOUT,
            )
            .await
            .map_err(|error| super::advice::cli(&error))?;
        let (true, Some(list)) = (reply.ok, reply.result) else {
            return Err(reply
                .error
                .unwrap_or_else(|| "qnx-mac core list failed.".to_owned()));
        };
        super::core::find(&list.cores, id).cloned()
    }

    /// The session to start for `qnx_debug_start`'s parameters, with the kept core `core_id`
    /// names, or why not.
    fn start_spec(
        &self,
        params: &StartParams,
        kept: Option<&CoreEntry>,
    ) -> Result<StartSpec, String> {
        let context = self.context();
        let roots = &context.roots;
        let path = |what, path: &str| {
            roots
                .check(what, path, None, Use::ExistingFile)
                .map_err(|error| super::advice::path(&error, roots))
        };
        if params.core_id.is_some() && !matches!(params.mode, ModeParam::Core) {
            return Err("core_id is for mode core.".to_owned());
        }
        // A kept core's binary comes from qnx-mac's core store, outside the roots, and only by id.
        let program = match (&params.program, kept) {
            (Some(program), _) => path("the program", program)?,
            (None, Some(entry)) => match &entry.binary {
                Some(binary) => std::path::PathBuf::from(binary),
                None => {
                    return Err(format!(
                        "The core {} was pulled from QNX without its binary: give program, the binary that crashed (its build ID is checked against the core's).",
                        entry.id
                    ));
                }
            },
            (None, None) => return Err("program is needed, except with core_id.".to_owned()),
        };
        if params.files.len() > limits::FILES_MAX {
            return Err(format!(
                "{} files were given; at most {} are installed.",
                params.files.len(),
                limits::FILES_MAX
            ));
        }
        if params.args.len() > limits::ARGS_MAX
            || params
                .args
                .iter()
                .any(|arg| arg.len() > limits::ARG_MAX_BYTES)
        {
            return Err(format!(
                "At most {} arguments of {} bytes each are taken.",
                limits::ARGS_MAX,
                limits::ARG_MAX_BYTES
            ));
        }
        let mut args =
            crate::program_env::args(&params.env).map_err(|error| super::advice::env(&error))?;
        if !params.env.is_empty() && !matches!(params.mode, ModeParam::Launch) {
            return Err(
                "env is for a launched program; an attach or a core file starts none.".to_owned(),
            );
        }
        for file in &params.files {
            args.push("--file".to_owned());
            args.push(path("the file", file)?.display().to_string());
        }
        let mode_name;
        let mut pid = None;
        let mut needs_vm = true;
        let mode = match params.mode {
            ModeParam::Launch => {
                if params.pid.is_some() || params.core.is_some() {
                    return Err(
                        "pid is for mode attach and core for mode core; a launch takes neither."
                            .to_owned(),
                    );
                }
                if params.breakpoints.len() > limits::START_BREAKPOINTS_MAX {
                    return Err(format!(
                        "At most {} breakpoints are inserted at the start.",
                        limits::START_BREAKPOINTS_MAX
                    ));
                }
                for location in &params.breakpoints {
                    text_param("a breakpoint location", location)?;
                }
                mode_name = ModeName::Launch;
                Mode::Launch {
                    breakpoints: params.breakpoints.clone(),
                    stop_at: match params.stop_at {
                        StopAtParam::Main => StopAt::Main,
                        StopAtParam::FirstBreakpoint => {
                            if params.breakpoints.is_empty() {
                                return Err(
                                    "stop_at first_breakpoint needs breakpoints.".to_owned()
                                );
                            }
                            StopAt::FirstBreakpoint
                        }
                    },
                }
            }
            ModeParam::Attach => {
                let Some(target) = params.pid else {
                    return Err(
                        "Mode attach needs pid, the process on QNX (qnx_vm_processes lists them)."
                            .to_owned(),
                    );
                };
                if !params.args.is_empty()
                    || !params.breakpoints.is_empty()
                    || params.core.is_some()
                {
                    return Err("An attach takes no args, breakpoints or core; insert breakpoints with qnx_debug_breakpoint once it is stopped.".to_owned());
                }
                if target == 0 {
                    return Err("pid must be a process id above 0.".to_owned());
                }
                args.push("--attach".to_owned());
                args.push(target.to_string());
                pid = Some(target);
                mode_name = ModeName::Attach;
                Mode::Attach
            }
            ModeParam::Core => {
                if !params.args.is_empty() || !params.breakpoints.is_empty() || params.pid.is_some()
                {
                    return Err("A core file takes no args, breakpoints or pid.".to_owned());
                }
                if let Some(entry) = kept {
                    if params.core.is_some() {
                        return Err("Give core_id or core, not both.".to_owned());
                    }
                    if params.program.is_none() {
                        for file in &entry.files {
                            args.push("--file".to_owned());
                            args.push(file.clone());
                        }
                    }
                    args.push("--core".to_owned());
                    args.push(entry.core.clone());
                    args.push(program.display().to_string());
                    return Ok(StartSpec {
                        mode: Mode::Core,
                        info: SessionInfo {
                            mode: ModeName::Core,
                            program: program.display().to_string(),
                            pid: None,
                        },
                        args,
                    });
                }
                let Some(core) = &params.core else {
                    return Err(
                        "Mode core needs core_id (from qnx_run or qnx_core_list) or core, the core file."
                            .to_owned(),
                    );
                };
                if core.chars().any(char::is_control) {
                    return Err("The core path contains a control character.".to_owned());
                }
                let on_mac = std::path::Path::new(core).is_absolute()
                    && std::path::Path::new(core).exists()
                    || roots.first().is_some_and(|root| root.join(core).exists());
                let core = if on_mac {
                    needs_vm = false;
                    path("the core file", core)?.display().to_string()
                } else if core.starts_with('/') {
                    // A path on QNX: qnx-mac copies it from the VM.
                    core.clone()
                } else {
                    return Err(format!(
                        "The core file {core} isn't on the Mac; a path on QNX must be absolute, such as /data/var/dumper/app.core."
                    ));
                };
                args.push("--core".to_owned());
                args.push(core);
                mode_name = ModeName::Core;
                Mode::Core
            }
        };
        if needs_vm && !self.vm_running() {
            return Err(super::advice::NO_VM.to_owned());
        }
        args.push(program.display().to_string());
        args.extend(params.args.iter().cloned());
        Ok(StartSpec {
            mode,
            info: SessionInfo {
                mode: mode_name,
                program: program.display().to_string(),
                pid,
            },
            args,
        })
    }
}
