//! A debug session's state machine, without I/O (docs/rust-style.md, rule 26).
//!
//! The actor that owns the `qnx-mac debug --interpreter mi2` child feeds the machine with what
//! happens, each with the time: parsed MI records, requests from tools, the end of GDB's output,
//! the child's exit, and ticks at [`Machine::next_deadline`]. The machine answers with
//! [`Action`]s: lines to write to GDB, replies to requests, and what to do to the child. It runs
//! one tool operation at a time, each possibly several MI commands, with up to
//! [`limits::SESSION_QUEUE`] waiting behind it.
//!
//! The rules that keep a late event from ending the wrong operation (rule 24): a result record
//! ends only the command with its token; `^running` starts a new execution *generation*; a
//! `*stopped` record ends the current generation's run, and one that arrives while the program
//! was already stopped (a breakpoint hit in a function that an evaluation called) is a new stop
//! that bumps the generation itself.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use schemars::JsonSchema;
use serde::Serialize;

use super::mi::{
    AsyncKind, BreakpointNumber, Command, CommandError, FrameLevel, MiToken, Record, ResultClass,
    Results, StreamKind, ThreadId,
};
use super::model::{
    Breakpoint, Frame, FrameVariables, Memory, Stop, StopReason, Thread, ThreadList,
    breakpoints_from_mi, cut_value, frames_from_mi, inserted_number,
};
use crate::limits;

// ----------------------------------------------------------------------------------- public types

/// The session's state, as the tools report it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum Phase {
    /// qnx-mac is copying the program, starting `pdebug` and GDB, or the server is setting GDB up.
    Starting,
    /// The program is stopped; `stop` says where and why.
    Stopped,
    /// The program runs; GDB reads nothing but an interrupt.
    Running,
    /// The program ended; GDB is still there.
    Exited,
    /// GDB or qnx-mac is gone; `ended` says how.
    Ended,
}

impl Phase {
    /// The state's name.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Starting => "starting",
            Self::Stopped => "stopped",
            Self::Running => "running",
            Self::Exited => "exited",
            Self::Ended => "ended",
        }
    }
}

/// How the session was started.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Mode {
    /// The server starts the program.
    Launch {
        /// Locations to break at before the program starts.
        breakpoints: Vec<String>,
        /// Where the program first stops.
        stop_at: StopAt,
    },
    /// GDB attached to a running process.
    Attach,
    /// GDB examines a core file.
    Core,
}

/// Where a launched program first stops.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StopAt {
    /// At `main`, through a temporary breakpoint.
    Main,
    /// At the first of the session's breakpoints that is hit, or the end.
    FirstBreakpoint,
}

/// Why a session ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum EndReason {
    /// `qnx_debug_stop` stopped it.
    Stopped,
    /// Nobody called a tool on it for the idle timeout.
    IdleTimeout,
    /// `qnx_vm_stop` stopped it before shutting the VM down.
    VmStopped,
    /// The server shut down.
    ServerShutdown,
    /// qnx-mac couldn't start the session; `stderr_tail` says why.
    StartFailed,
    /// The session didn't start within the start limit.
    StartTimedOut,
    /// GDB refused to set up the session (the `$_shell` guard or a setting); `gdb_message` says why.
    SetupFailed,
    /// GDB or qnx-mac ended by itself.
    GdbExited,
    /// GDB stopped answering commands.
    GdbStoppedAnswering,
    /// GDB wrote output the server can't read.
    ProtocolError,
    /// The persistent VM's QEMU went away (it crashed or was killed), and GDB with it lost the
    /// program.
    VmGone,
}

/// How a session ended.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, JsonSchema)]
pub struct Ended {
    /// Why.
    pub reason: EndReason,
    /// qnx-mac's exit status: GDB's; 128 + the signal's number when GDB crashed (134 for SIGABRT, 139
    /// for SIGSEGV), with `qnx-mac: GDB crashed` and GDB's last lines in `stderr_tail`; or 126 if the
    /// session couldn't start.
    pub exit_status: Option<i32>,
    /// The signal that ended qnx-mac, if one did.
    pub signal: Option<i32>,
    /// GDB's own message, when GDB refused something.
    pub gdb_message: Option<String>,
    /// The last lines qnx-mac wrote to standard error.
    pub stderr_tail: String,
}

/// What happened to the program when the session stopped.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum ProgramFate {
    /// GDB killed the program it started.
    Killed,
    /// GDB detached from the process: one it attached to keeps running; one it started, which GDB
    /// couldn't kill (it had lost the program's threads), is ended by qnx-mac's teardown.
    Detached,
    /// There was no program to stop: it had exited, it was a core file, or it never started.
    None,
}

/// Whether the session's child ended by itself or had to be killed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum Cleanup {
    /// qnx-mac ended and tore the session down itself.
    Clean,
    /// qnx-mac had to be killed; its watchdog and the next session remove what it left.
    Forced,
}

/// How a stop request ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, JsonSchema)]
pub struct StopReport {
    /// What happened to the program.
    pub program: ProgramFate,
    /// Whether qnx-mac cleaned up by itself.
    pub cleanup: Cleanup,
    /// qnx-mac's exit status.
    pub exit_status: Option<i32>,
}

/// How the child ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ChildStatus {
    /// Its exit status, if it exited.
    pub code: Option<i32>,
    /// The signal that killed it, if one did.
    pub signal: Option<i32>,
}

/// An identifier the actor gives each request, to pair it with its reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct RequestId(u64);

impl RequestId {
    /// A request id from its number.
    pub const fn new(n: u64) -> Self {
        Self(n)
    }
}

/// The execution generation: it increases with every resume.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Default)]
pub struct Generation(u64);

/// Which threads `qnx_debug_stack` shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ThreadSelection {
    /// The current thread.
    Current,
    /// Every thread.
    All,
    /// One thread.
    One(ThreadId),
}

/// How `qnx_debug_evaluate` formats a value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ValueFormat {
    /// As GDB prints it by default.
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

impl ValueFormat {
    const fn mi_name(self) -> &'static str {
        match self {
            Self::Natural => "natural",
            Self::Hex => "hexadecimal",
            Self::Decimal => "decimal",
            Self::Octal => "octal",
            Self::Binary => "binary",
        }
    }
}

/// Which accesses a watchpoint triggers on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WatchAccess {
    /// Writes.
    Write,
    /// Reads.
    Read,
    /// Reads and writes.
    Access,
}

/// Whether a breakpoint stays after it is hit.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Lifetime {
    /// It stays.
    Permanent,
    /// It is deleted when hit.
    Temporary,
}

/// A breakpoint or watchpoint to insert.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BreakpointSpec {
    /// A breakpoint at a location.
    Location {
        /// Where: a function, `file:line`, or `*address`.
        location: String,
        /// Whether it stays.
        lifetime: Lifetime,
        /// Only stop when this is true.
        condition: Option<String>,
        /// Hits to ignore first.
        ignore_count: Option<u32>,
        /// Only stop in this thread.
        thread: Option<ThreadId>,
    },
    /// A watchpoint on an expression.
    Watch {
        /// What to watch.
        expression: String,
        /// Which accesses.
        access: WatchAccess,
        /// Only stop when this is true.
        condition: Option<String>,
        /// Hits to ignore first.
        ignore_count: Option<u32>,
    },
}

/// A change to the breakpoints, or a look at them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BreakpointAction {
    /// Insert one.
    Insert(BreakpointSpec),
    /// Delete one.
    Delete(BreakpointNumber),
    /// Enable one.
    Enable(BreakpointNumber),
    /// Disable one.
    Disable(BreakpointNumber),
    /// List them.
    List,
}

/// A look at the stopped program.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Inspect {
    /// Threads and their frames.
    Stack {
        /// Which threads.
        threads: ThreadSelection,
        /// Frames per thread.
        max_frames: usize,
    },
    /// A frame's arguments and locals.
    Variables {
        /// The thread, or the current one.
        thread: Option<ThreadId>,
        /// The frame.
        frame: FrameLevel,
        /// The longest value returned.
        max_value_bytes: usize,
    },
    /// An expression's value.
    Evaluate {
        /// The expression.
        expression: String,
        /// The thread, or the current one.
        thread: Option<ThreadId>,
        /// The frame.
        frame: FrameLevel,
        /// How to format it.
        format: ValueFormat,
    },
    /// Bytes of memory.
    Memory {
        /// An expression for the address.
        address: String,
        /// How many bytes.
        bytes: usize,
        /// The thread, or the current one.
        thread: Option<ThreadId>,
        /// The frame.
        frame: FrameLevel,
    },
    /// Breakpoints.
    Breakpoint(BreakpointAction),
    /// One GDB console command (the opt-in `qnx_debug_console`).
    Console {
        /// The command.
        command: String,
    },
}

impl Inspect {
    /// Names `current` for a look in a frame that names no thread: GDB refuses `--frame` without
    /// `--thread` ("Cannot specify --frame without --thread"), found on real QNX.
    fn default_thread(&mut self, current: ThreadId) {
        if let Self::Variables { thread, .. }
        | Self::Evaluate { thread, .. }
        | Self::Memory { thread, .. } = self
        {
            thread.get_or_insert(current);
        }
    }
}

/// How to resume the program.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ResumeAction {
    /// Until a breakpoint or the end.
    Continue,
    /// One source line, over calls.
    Next,
    /// One source line, into calls.
    Step,
    /// Until the current function returns.
    Finish,
    /// Until a line greater than the current one, or a location.
    Until(Option<String>),
    /// One instruction, over calls.
    NextInstruction,
    /// One instruction, into calls.
    StepInstruction,
}

/// What a tool asks of the session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Request {
    /// Look at the program; needs it stopped (a breakpoint list also works once it has exited).
    Inspect(Inspect),
    /// Resume it; needs it stopped.
    Resume {
        /// How.
        action: ResumeAction,
        /// In which thread, for stepping.
        thread: Option<ThreadId>,
    },
    /// Stop the running program.
    Interrupt,
    /// End the session.
    Stop(EndReason),
}

/// Threads and frames, for `qnx_debug_stack`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StackReport {
    /// The current thread.
    pub current_thread: Option<u32>,
    /// The threads asked for, with their frames.
    pub threads: Vec<Thread>,
    /// Frames left out beyond `max_frames`, in all threads.
    pub omitted_frames: usize,
}

/// What a request got.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// Threads and frames.
    Stack(StackReport),
    /// A frame's variables.
    Variables {
        /// The thread they are in.
        thread: Option<u32>,
        /// The frame.
        frame: u32,
        /// The variables.
        variables: FrameVariables,
    },
    /// An expression's value.
    Evaluated {
        /// The value as GDB prints it.
        value: String,
        /// Whether it was cut.
        truncated: bool,
    },
    /// Bytes of memory.
    Memory(Memory),
    /// The breakpoints after the change.
    Breakpoints(Vec<Breakpoint>),
    /// A console command's output.
    Console {
        /// What GDB printed.
        output: String,
        /// GDB's error, if the command failed.
        error: Option<String>,
    },
    /// The program was resumed: wait for a stop of this generation or a later one.
    Resumed(Generation),
    /// The interrupt was sent: wait for the stop.
    InterruptSent(Generation),
    /// The program wasn't running.
    NotRunning,
    /// The session has ended.
    Stopped(StopReport),
}

/// Why a request wasn't carried out.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum Refusal {
    /// The session is still starting.
    #[error("the session is still starting")]
    Starting,
    /// The program is running.
    #[error("the program is running")]
    Running,
    /// The program has exited.
    #[error("the program has exited")]
    Exited,
    /// The session ended.
    #[error("the session ended ({:?})", .0.reason)]
    Ended(Box<Ended>),
    /// The session is being stopped.
    #[error("the session is being stopped")]
    Stopping,
    /// A core file can't be resumed.
    #[error("a core file can't be resumed")]
    CoreFile,
    /// Too many requests are waiting.
    #[error("{0} requests are already waiting for this session")]
    QueueFull(usize),
    /// GDB refused the command.
    #[error("GDB said: {message}")]
    Gdb {
        /// GDB's `msg`.
        message: String,
        /// GDB's own messages while it ran the command.
        log: String,
    },
    /// GDB answered in a way the server can't read.
    #[error("GDB's answer to {0} couldn't be read")]
    Unreadable(&'static str),
    /// GDB stopped answering.
    #[error("GDB stopped answering")]
    NoAnswer,
    /// Text that names `$_shell`.
    #[error("{0} uses $_shell, which runs commands in the tools container")]
    ShellFunction(&'static str),
    /// Text that can't be written as MI.
    #[error(transparent)]
    Command(#[from] CommandError),
    /// GDB has no process or core to look at after an attach or a core file: GDB's messages.
    #[error("GDB has nothing to examine: {0}")]
    NothingToExamine(String),
    /// No breakpoint or watchpoint has this number.
    #[error("there is no breakpoint {0}")]
    NoSuchBreakpoint(u32),
    /// GDB hadn't answered when the tool call had to return; the request goes on (or waits its
    /// turn behind another), and its answer is dropped.
    #[error("GDB is still working on the request")]
    StillWorking,
    /// The VM's QEMU went away, and GDB lost the program: the session is ending.
    #[error(
        "the persistent VM went away (its QEMU crashed or was killed), so GDB lost the program"
    )]
    VmGone,
}

/// What the actor must do.
#[derive(Debug, Clone, PartialEq, Eq)]
#[must_use]
pub enum Action {
    /// Write this line to GDB's input.
    Write(String),
    /// Answer a request.
    Reply(RequestId, Result<Outcome, Refusal>),
    /// Close GDB's input.
    CloseInput,
    /// `SIGTERM` to the child's process group.
    Terminate,
    /// `SIGKILL` to the child's process group.
    Kill,
}

/// The state that tools read without queueing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Snapshot {
    /// The state.
    pub phase: Phase,
    /// The execution generation.
    pub generation: Generation,
    /// Where the program last stopped, while it is stopped or has exited.
    pub stop: Option<Stop>,
    /// How the session ended.
    pub ended: Option<Ended>,
    /// Whether the session is being stopped.
    pub stopping: bool,
}

/// Refuses text that names GDB's `$_shell` function, which would run a command in the tools
/// container. The session also replaces the function (see [`shell_guard_command`]); this is
/// defence in depth.
pub fn refuse_shell_function(what: &'static str, text: &str) -> Result<(), Refusal> {
    if text.contains("$_shell") {
        Err(Refusal::ShellFunction(what))
    } else {
        Ok(())
    }
}

/// The Python that replaces GDB's `$_shell(command)` with a function of the same name that refuses.
pub const SHELL_GUARD_PYTHON: &str = "class QnxMacRefused(gdb.Function):
    def __init__(self, name):
        super().__init__(name)
        self.refused = name
    def invoke(self, *args):
        raise gdb.GdbError(\"$\" + self.refused + \" is turned off by qnx-mac's MCP server\")
QnxMacRefused(\"_shell\")
";

/// The MI command that installs the `$_shell` guard: `python exec(<the source as a literal>)` run
/// through the console, so the multi-line source travels as one line.
pub fn shell_guard_command() -> Command {
    let mut literal = String::from("\"");
    for c in SHELL_GUARD_PYTHON.chars() {
        match c {
            '\\' => literal.push_str("\\\\"),
            '"' => literal.push_str("\\\""),
            '\n' => literal.push_str("\\n"),
            other => literal.push(other),
        }
    }
    literal.push('"');
    Command::new("interpreter-exec")
        .flag("console")
        .text("the guard", format!("python exec({literal})"))
}

// ----------------------------------------------------------------------------------- operations

/// What GDB answered to one command.
struct Answer<'a> {
    class: ResultClass,
    results: &'a Results,
    console: &'a str,
    log: &'a str,
}

impl Answer<'_> {
    fn error(&self) -> Option<Refusal> {
        (self.class == ResultClass::Error).then(|| Refusal::Gdb {
            message: self.results.str("msg").unwrap_or("(no message)").to_owned(),
            log: self.log.trim_end().to_owned(),
        })
    }
}

#[must_use]
enum Step {
    /// Send this command next.
    Send(Command),
    /// The operation is done.
    Finish(Result<Outcome, Refusal>),
}

/// How the start ended.
enum Started {
    /// The program was run: wait for its first stop.
    Launched,
    /// The process or core is there to look at.
    Examining(ThreadList),
}

#[derive(Debug)]
enum SetupStep {
    Guard,
    Settings(usize),
    Breakpoints(usize),
    Main,
    Run,
    Threads,
}

const SETTINGS: [(&str, &str); 3] = [
    ("print elements", "200"),
    ("print repeats", "10"),
    ("max-value-size", "1048576"),
];

#[derive(Debug)]
struct Setup {
    step: SetupStep,
}

impl Setup {
    fn command(step: &SetupStep, mode: &Mode) -> Command {
        match step {
            SetupStep::Guard => shell_guard_command(),
            SetupStep::Settings(i) => {
                let (name, value) = SETTINGS.get(*i).copied().unwrap_or(SETTINGS[0]);
                let mut command = Command::new("gdb-set");
                for word in name.split(' ') {
                    command = command.flag(word);
                }
                command.flag(value)
            }
            SetupStep::Breakpoints(i) => {
                let location = match mode {
                    Mode::Launch { breakpoints, .. } => {
                        breakpoints.get(*i).cloned().unwrap_or_default()
                    }
                    Mode::Attach | Mode::Core => String::new(),
                };
                Command::new("break-insert")
                    .flag("-f")
                    .end_options()
                    .text("the breakpoint location", location)
            }
            SetupStep::Main => Command::new("break-insert")
                .flag("-t")
                .flag("-f")
                .end_options()
                .text("the location", "main"),
            SetupStep::Run => Command::new("exec-run"),
            SetupStep::Threads => Command::new("thread-info"),
        }
    }

    /// The step after `step`, or `None` once the program is to be run or examined.
    fn after(step: &SetupStep, mode: &Mode) -> SetupStep {
        let breakpoints = match mode {
            Mode::Launch { breakpoints, .. } => breakpoints.len(),
            Mode::Attach | Mode::Core => 0,
        };
        let after_settings = || match mode {
            Mode::Launch { .. } if breakpoints > 0 => SetupStep::Breakpoints(0),
            Mode::Launch { .. } => SetupStep::Main,
            Mode::Attach | Mode::Core => SetupStep::Threads,
        };
        match step {
            SetupStep::Guard => SetupStep::Settings(0),
            SetupStep::Settings(i) if i + 1 < SETTINGS.len() => SetupStep::Settings(i + 1),
            SetupStep::Settings(_) => after_settings(),
            SetupStep::Breakpoints(i) if i + 1 < breakpoints => SetupStep::Breakpoints(i + 1),
            SetupStep::Breakpoints(_) => SetupStep::Main,
            SetupStep::Main | SetupStep::Run | SetupStep::Threads => SetupStep::Run,
        }
    }
}

#[derive(Debug)]
enum InspectStep {
    // Stack
    ThreadInfo,
    Frames {
        index: usize,
    },
    Depth {
        index: usize,
    },
    // Variables
    Types,
    Values,
    // Evaluate
    Evaluate,
    VarCreate,
    VarFormat,
    VarDelete,
    // Memory
    Read,
    // Breakpoints
    /// Listing first, for a delete, enable or disable: GDB on QNX answers ^done for a number that
    /// isn't there.
    Check,
    Change,
    Condition,
    After,
    /// Deleting a watchpoint whose condition or ignore count GDB refused.
    Undo,
    List,
    // Console
    Console,
}

/// The state of one inspection while its commands run.
#[derive(Debug)]
struct InspectOp {
    request: Inspect,
    step: InspectStep,
    current_thread: Option<u32>,
    threads: Vec<Thread>,
    omitted_frames: usize,
    types: Option<Results>,
    var_name: Option<String>,
    value: Option<(String, bool)>,
    failure: Option<Refusal>,
    inserted: Option<BreakpointNumber>,
}

impl InspectOp {
    fn new(request: Inspect) -> Self {
        let step = match &request {
            Inspect::Stack { .. } => InspectStep::ThreadInfo,
            Inspect::Variables { .. } => InspectStep::Types,
            Inspect::Evaluate {
                format: ValueFormat::Natural,
                ..
            } => InspectStep::Evaluate,
            Inspect::Evaluate { .. } => InspectStep::VarCreate,
            Inspect::Memory { .. } => InspectStep::Read,
            Inspect::Breakpoint(BreakpointAction::List) => InspectStep::List,
            Inspect::Breakpoint(
                BreakpointAction::Delete(_)
                | BreakpointAction::Enable(_)
                | BreakpointAction::Disable(_),
            ) => InspectStep::Check,
            Inspect::Breakpoint(_) => InspectStep::Change,
            Inspect::Console { .. } => InspectStep::Console,
        };
        Self {
            request,
            step,
            current_thread: None,
            threads: Vec::new(),
            omitted_frames: 0,
            types: None,
            var_name: None,
            value: None,
            failure: None,
            inserted: None,
        }
    }

    fn in_frame(command: Command, thread: Option<ThreadId>, frame: FrameLevel) -> Command {
        match thread {
            Some(thread) => command.thread(thread).frame(frame),
            // GDB takes --frame only with --thread; without a thread to name (a stop that reported
            // none), the innermost frame is the selected one.
            None if frame == FrameLevel::INNERMOST => command,
            None => command.frame(frame),
        }
    }

    /// The command for the current step.
    fn command(&self) -> Command {
        match (&self.request, &self.step) {
            (Inspect::Stack { .. }, InspectStep::ThreadInfo) => Command::new("thread-info"),
            (Inspect::Stack { max_frames, .. }, InspectStep::Frames { index }) => {
                let id = self.threads.get(*index).map_or(0, |thread| thread.id);
                let last = crate::convert::u64_of(max_frames.saturating_sub(1));
                Command::new("stack-list-frames")
                    .thread(ThreadId::new(id))
                    .number(0_u64)
                    .number(last)
            }
            (Inspect::Stack { .. }, InspectStep::Depth { index }) => {
                let id = self.threads.get(*index).map_or(0, |thread| thread.id);
                let deepest = crate::convert::u64_of(limits::FRAMES_MAX * 64);
                Command::new("stack-info-depth")
                    .thread(ThreadId::new(id))
                    .number(deepest)
            }
            (Inspect::Variables { thread, frame, .. }, InspectStep::Types) => {
                Self::in_frame(Command::new("stack-list-variables"), *thread, *frame)
                    .flag("--simple-values")
            }
            (Inspect::Variables { thread, frame, .. }, _) => {
                Self::in_frame(Command::new("stack-list-variables"), *thread, *frame)
                    .flag("--all-values")
            }
            (
                Inspect::Evaluate {
                    expression,
                    thread,
                    frame,
                    ..
                },
                InspectStep::Evaluate,
            ) => Self::in_frame(Command::new("data-evaluate-expression"), *thread, *frame)
                .text("the expression", expression.clone()),
            (
                Inspect::Evaluate {
                    expression,
                    thread,
                    frame,
                    ..
                },
                InspectStep::VarCreate,
            ) => Self::in_frame(Command::new("var-create"), *thread, *frame)
                .flag("-")
                .flag("*")
                .text("the expression", expression.clone()),
            (Inspect::Evaluate { format, .. }, InspectStep::VarFormat) => {
                Command::new("var-set-format")
                    .text("the variable", self.var_name.clone().unwrap_or_default())
                    .flag(format.mi_name())
            }
            (Inspect::Evaluate { .. }, _) => Command::new("var-delete")
                .text("the variable", self.var_name.clone().unwrap_or_default()),
            (
                Inspect::Memory {
                    address,
                    bytes,
                    thread,
                    frame,
                },
                _,
            ) => Self::in_frame(Command::new("data-read-memory-bytes"), *thread, *frame)
                .end_options()
                .text("the address", address.clone())
                .number(crate::convert::u64_of(*bytes)),
            (Inspect::Breakpoint(action), InspectStep::Change) => Self::change_command(action),
            (
                Inspect::Breakpoint(BreakpointAction::Insert(BreakpointSpec::Watch {
                    condition,
                    ..
                })),
                InspectStep::Condition,
            ) => Command::new("break-condition")
                .number(self.inserted.map_or(0, BreakpointNumber::get))
                .text("the condition", condition.clone().unwrap_or_default()),
            (
                Inspect::Breakpoint(BreakpointAction::Insert(BreakpointSpec::Watch {
                    ignore_count,
                    ..
                })),
                InspectStep::After,
            ) => Command::new("break-after")
                .number(self.inserted.map_or(0, BreakpointNumber::get))
                .number(ignore_count.unwrap_or_default()),
            (Inspect::Breakpoint(_), InspectStep::Undo) => {
                Command::new("break-delete").number(self.inserted.map_or(0, BreakpointNumber::get))
            }
            (Inspect::Console { command }, _) => Command::new("interpreter-exec")
                .flag("console")
                .text("the console command", command.clone()),
            (_, _) => Command::new("break-list"),
        }
    }

    fn change_command(action: &BreakpointAction) -> Command {
        match action {
            BreakpointAction::Insert(BreakpointSpec::Location {
                location,
                lifetime,
                condition,
                ignore_count,
                thread,
            }) => {
                let mut command = Command::new("break-insert");
                if *lifetime == Lifetime::Temporary {
                    command = command.flag("-t");
                }
                command = command.flag("-f");
                if let Some(condition) = condition {
                    command = command.flag("-c").text("the condition", condition.clone());
                }
                if let Some(count) = ignore_count {
                    command = command.flag("-i").number(*count);
                }
                if let Some(thread) = thread {
                    command = command.flag("-p").number(thread.get());
                }
                command.end_options().text("the location", location.clone())
            }
            BreakpointAction::Insert(BreakpointSpec::Watch {
                expression, access, ..
            }) => {
                let command = Command::new("break-watch");
                let command = match access {
                    WatchAccess::Write => command,
                    WatchAccess::Read => command.flag("-r"),
                    WatchAccess::Access => command.flag("-a"),
                };
                command
                    .end_options()
                    .text("the watch expression", expression.clone())
            }
            BreakpointAction::Delete(number) => Command::new("break-delete").number(number.get()),
            BreakpointAction::Enable(number) => Command::new("break-enable").number(number.get()),
            BreakpointAction::Disable(number) => Command::new("break-disable").number(number.get()),
            BreakpointAction::List => Command::new("break-list"),
        }
    }

    /// The next step after GDB's answer.
    fn on_answer(&mut self, answer: &Answer<'_>) -> Step {
        if let InspectStep::Undo = self.step {
            return Step::Finish(Err(self
                .failure
                .take()
                .unwrap_or(Refusal::Unreadable("-break-delete"))));
        }
        // Evaluation through a variable object deletes the object even when formatting failed.
        if let InspectStep::VarDelete = self.step {
            return Step::Finish(match (self.failure.take(), self.value.take()) {
                (Some(failure), _) => Err(failure),
                (None, Some((value, truncated))) => Ok(Outcome::Evaluated { value, truncated }),
                (None, None) => Err(Refusal::Unreadable("-var-set-format")),
            });
        }
        if let Some(error) = answer.error() {
            if let InspectStep::VarFormat = self.step {
                self.failure = Some(error);
                self.step = InspectStep::VarDelete;
                return Step::Send(self.command());
            }
            if let (Inspect::Console { .. }, Refusal::Gdb { message, .. }) = (&self.request, &error)
            {
                let output = cut_value(answer.console, limits::DEBUG_OUTPUT_PER_REPLY_BYTES).0;
                return Step::Finish(Ok(Outcome::Console {
                    output,
                    error: Some(message.clone()),
                }));
            }
            // A watchpoint whose condition or ignore count was refused is deleted again, so that
            // a failed insert leaves nothing behind.
            if let (InspectStep::Condition | InspectStep::After, Some(_)) =
                (&self.step, self.inserted)
            {
                self.failure = Some(error);
                self.step = InspectStep::Undo;
                return Step::Send(self.command());
            }
            return Step::Finish(Err(error));
        }
        let results = answer.results;
        match self.step {
            InspectStep::ThreadInfo => {
                let list = ThreadList::from_mi(results);
                self.current_thread = list.current.map(ThreadId::get);
                let Inspect::Stack {
                    threads: selection, ..
                } = &self.request
                else {
                    return Step::Finish(Err(Refusal::Unreadable("-thread-info")));
                };
                self.threads = match selection {
                    ThreadSelection::All => list.threads,
                    ThreadSelection::Current => list
                        .threads
                        .into_iter()
                        .filter(|t| Some(t.id) == self.current_thread)
                        .collect(),
                    ThreadSelection::One(id) => list
                        .threads
                        .into_iter()
                        .filter(|t| t.id == id.get())
                        .collect(),
                };
                if self.threads.is_empty() {
                    return Step::Finish(Err(Refusal::Gdb {
                        message: "no such thread; qnx_debug_stack with threads: all lists them"
                            .into(),
                        log: String::new(),
                    }));
                }
                self.step = InspectStep::Frames { index: 0 };
                Step::Send(self.command())
            }
            InspectStep::Frames { index } => {
                let Inspect::Stack { max_frames, .. } = &self.request else {
                    return Step::Finish(Err(Refusal::Unreadable("-stack-list-frames")));
                };
                let frames = frames_from_mi(results);
                let full = frames.len() >= *max_frames;
                if let Some(thread) = self.threads.get_mut(index) {
                    thread.frames = frames;
                }
                self.step = if full {
                    InspectStep::Depth { index }
                } else {
                    self.next_thread(index)
                };
                self.stack_step()
            }
            InspectStep::Depth { index } => {
                let Inspect::Stack { max_frames, .. } = &self.request else {
                    return Step::Finish(Err(Refusal::Unreadable("-stack-info-depth")));
                };
                let depth: usize = results.number("depth").unwrap_or(*max_frames);
                self.omitted_frames += depth.saturating_sub(*max_frames);
                self.step = self.next_thread(index);
                self.stack_step()
            }
            InspectStep::Types => {
                self.types = Some(results.clone());
                self.step = InspectStep::Values;
                Step::Send(self.command())
            }
            InspectStep::Values => {
                let Inspect::Variables {
                    thread,
                    frame,
                    max_value_bytes,
                } = &self.request
                else {
                    return Step::Finish(Err(Refusal::Unreadable("-stack-list-variables")));
                };
                let variables = FrameVariables::from_mi(
                    results,
                    self.types.as_ref(),
                    limits::VARIABLES_MAX,
                    *max_value_bytes,
                );
                Step::Finish(Ok(Outcome::Variables {
                    thread: thread.map(ThreadId::get).or(self.current_thread),
                    frame: frame.get(),
                    variables,
                }))
            }
            InspectStep::Evaluate => match results.str("value") {
                Some(value) => {
                    let (value, truncated) = cut_value(value, limits::VALUE_MAX_BYTES);
                    Step::Finish(Ok(Outcome::Evaluated { value, truncated }))
                }
                None => Step::Finish(Err(Refusal::Unreadable("-data-evaluate-expression"))),
            },
            InspectStep::VarCreate => match results.str("name") {
                Some(name) => {
                    self.var_name = Some(name.to_owned());
                    self.step = InspectStep::VarFormat;
                    Step::Send(self.command())
                }
                None => Step::Finish(Err(Refusal::Unreadable("-var-create"))),
            },
            InspectStep::VarFormat => {
                self.value = results
                    .str("value")
                    .map(|value| cut_value(value, limits::VALUE_MAX_BYTES));
                self.step = InspectStep::VarDelete;
                Step::Send(self.command())
            }
            InspectStep::VarDelete | InspectStep::Undo => {
                Step::Finish(Err(Refusal::Unreadable("-var-delete")))
            }
            InspectStep::Read => match Memory::from_mi(results) {
                Some(memory) => Step::Finish(Ok(Outcome::Memory(memory))),
                None => Step::Finish(Err(Refusal::Unreadable("-data-read-memory-bytes"))),
            },
            InspectStep::Check => {
                let wanted = match &self.request {
                    Inspect::Breakpoint(
                        BreakpointAction::Delete(number)
                        | BreakpointAction::Enable(number)
                        | BreakpointAction::Disable(number),
                    ) => number.get(),
                    _ => 0,
                };
                if breakpoints_from_mi(results)
                    .iter()
                    .any(|breakpoint| breakpoint.number == wanted)
                {
                    self.step = InspectStep::Change;
                    Step::Send(self.command())
                } else {
                    Step::Finish(Err(Refusal::NoSuchBreakpoint(wanted)))
                }
            }
            InspectStep::Change => {
                self.inserted = inserted_number(results);
                self.step = self.after_change();
                Step::Send(self.command())
            }
            InspectStep::Condition => {
                self.step = self.after_condition();
                Step::Send(self.command())
            }
            InspectStep::After => {
                self.step = InspectStep::List;
                Step::Send(self.command())
            }
            InspectStep::List => {
                Step::Finish(Ok(Outcome::Breakpoints(breakpoints_from_mi(results))))
            }
            InspectStep::Console => Step::Finish(Ok(Outcome::Console {
                output: cut_value(answer.console, limits::DEBUG_OUTPUT_PER_REPLY_BYTES).0,
                error: None,
            })),
        }
    }

    fn next_thread(&self, index: usize) -> InspectStep {
        if index + 1 < self.threads.len() {
            InspectStep::Frames { index: index + 1 }
        } else {
            InspectStep::List
        }
    }

    /// After a thread's frames: the next thread, or the report.
    fn stack_step(&mut self) -> Step {
        match self.step {
            InspectStep::Frames { .. } | InspectStep::Depth { .. } => Step::Send(self.command()),
            _ => Step::Finish(Ok(Outcome::Stack(StackReport {
                current_thread: self.current_thread,
                threads: std::mem::take(&mut self.threads),
                omitted_frames: self.omitted_frames,
            }))),
        }
    }

    fn watch_extras(&self) -> (bool, bool) {
        match &self.request {
            Inspect::Breakpoint(BreakpointAction::Insert(BreakpointSpec::Watch {
                condition,
                ignore_count,
                ..
            })) => (condition.is_some(), ignore_count.is_some()),
            _ => (false, false),
        }
    }

    fn after_change(&self) -> InspectStep {
        match self.watch_extras() {
            (true, _) => InspectStep::Condition,
            (false, true) => InspectStep::After,
            (false, false) => InspectStep::List,
        }
    }

    fn after_condition(&self) -> InspectStep {
        if self.watch_extras().1 {
            InspectStep::After
        } else {
            InspectStep::List
        }
    }
}

#[derive(Debug)]
enum Op {
    Setup(Setup),
    Inspect(Box<InspectOp>),
    Resume(ResumeAction, Option<ThreadId>),
}

/// The command in flight and what GDB has said while running it.
#[derive(Debug)]
struct InFlight {
    token: MiToken,
    deadline: Instant,
    interrupted: bool,
    console: String,
    log: String,
    origin: Option<RequestId>,
    op: Op,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum StopStep {
    /// Waiting for the running program to stop after an interrupt.
    Interrupting { deadline: Instant },
    /// Waiting for `-target-detach`.
    Detaching { token: MiToken, deadline: Instant },
    /// GDB was told to exit and its input closed; waiting for qnx-mac to exit.
    WaitingExit { deadline: Instant },
    /// `SIGTERM` sent.
    Terminated { deadline: Instant },
    /// `SIGKILL` sent; waiting for the exit.
    Killed,
}

#[derive(Debug)]
struct Stopping {
    reason: EndReason,
    step: StopStep,
    budget: Instant,
    program: ProgramFate,
    cleanup: Cleanup,
    requesters: Vec<RequestId>,
}

// ----------------------------------------------------------------------------------- the machine

/// One debug session's state.
#[derive(Debug)]
pub struct Machine {
    mode: Mode,
    phase: Phase,
    generation: Generation,
    next_token: MiToken,
    prompt_seen: bool,
    program_started: bool,
    start_deadline: Instant,
    idle_timeout: Duration,
    last_activity: Instant,
    in_flight: Option<InFlight>,
    queue: VecDeque<(RequestId, Op)>,
    interrupts: Vec<MiToken>,
    discarded: Vec<MiToken>,
    stop: Option<Stop>,
    ended: Option<Ended>,
    stopping: Option<Stopping>,
    end_message: Option<(EndReason, String)>,
    reach: Reach,
    /// GDB's own messages before its first prompt, where it reports a failed attach.
    start_log: String,
}

/// What the server can still reach through qnx-mac.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Reach {
    /// GDB, and through it the program.
    Program,
    /// GDB, which has lost its connection to the program on QNX.
    Gdb,
    /// Nothing: GDB is gone or can't be read.
    Nothing,
}

impl Machine {
    /// GDB can't be asked anything.
    fn gdb_gone(&self) -> bool {
        self.reach == Reach::Nothing
    }

    /// The program can't be reached: GDB lost it, or GDB is gone.
    fn target_lost(&self) -> bool {
        self.reach >= Reach::Gdb
    }

    fn lose(&mut self, reach: Reach) {
        self.reach = self.reach.max(reach);
    }
}

/// What GDB says when its connection to `pdebug` on QNX is gone, as it did on real QNX after the
/// VM's QEMU was killed: `Remote connection closed` as a log line for a running program, `putpkt:
/// write failed` as the error of the next command for a stopped one.
const TARGET_LOST: &[&str] = &[
    "Remote connection closed",
    "putpkt: write failed",
    "Remote communication error",
];

fn says_target_lost(text: &str) -> bool {
    TARGET_LOST.iter().any(|words| text.contains(words))
}

/// What GDB says it did with the program as the session ends: `[Inferior 1 (pid 77) killed]` after
/// the kill qnx-mac sends before `-gdb-exit`, or `[Inferior 1 (pid 77) detached]` when it detached
/// instead (as after the kill failed with "Process 77 has no active threads!").
fn inferior_fate(text: &str) -> Option<ProgramFate> {
    let rest = text.strip_prefix("[Inferior ")?;
    let (number, rest) = rest.split_once(" (pid ")?;
    let (pid, word) = rest.split_once(") ")?;
    if !number.bytes().all(|b| b.is_ascii_digit()) || !pid.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    match word.trim_end() {
        "killed]" => Some(ProgramFate::Killed),
        "detached]" => Some(ProgramFate::Detached),
        _ => None,
    }
}

impl Machine {
    /// A session that has just started its child.
    pub fn new(mode: Mode, now: Instant, idle_timeout: Duration) -> Self {
        Self {
            mode,
            phase: Phase::Starting,
            generation: Generation::default(),
            next_token: MiToken::FIRST,
            prompt_seen: false,
            program_started: false,
            start_deadline: now + limits::SESSION_START,
            idle_timeout,
            last_activity: now,
            in_flight: None,
            queue: VecDeque::new(),
            interrupts: Vec::new(),
            discarded: Vec::new(),
            stop: None,
            ended: None,
            stopping: None,
            end_message: None,
            reach: Reach::Program,
            start_log: String::new(),
        }
    }

    /// The state tools see.
    pub fn snapshot(&self) -> Snapshot {
        Snapshot {
            phase: self.phase,
            generation: self.generation,
            stop: self.stop.clone(),
            ended: self.ended.clone(),
            stopping: self.stopping.is_some(),
        }
    }

    /// The state.
    pub const fn phase(&self) -> Phase {
        self.phase
    }

    /// Whether the session has ended and the actor can finish.
    pub const fn is_ended(&self) -> bool {
        matches!(self.phase, Phase::Ended)
    }

    /// When the machine next needs a tick, if ever.
    pub fn next_deadline(&self) -> Option<Instant> {
        if self.is_ended() {
            return None;
        }
        let mut deadlines = Vec::with_capacity(4);
        if let Some(stopping) = &self.stopping {
            match stopping.step {
                StopStep::Interrupting { deadline }
                | StopStep::Detaching { deadline, .. }
                | StopStep::WaitingExit { deadline }
                | StopStep::Terminated { deadline } => deadlines.push(deadline),
                StopStep::Killed => {}
            }
        } else {
            deadlines.push(self.last_activity + self.idle_timeout);
            if self.phase == Phase::Starting {
                deadlines.push(self.start_deadline);
            }
        }
        if let Some(in_flight) = &self.in_flight {
            deadlines.push(in_flight.deadline);
        }
        deadlines.into_iter().min()
    }

    /// Records that a tool used the session, for the idle timeout.
    pub fn touch(&mut self, now: Instant) {
        self.last_activity = now;
    }

    fn take_token(&mut self) -> MiToken {
        let token = self.next_token;
        self.next_token = token.next();
        token
    }

    fn write(&mut self, command: &Command) -> Result<(MiToken, Action), Refusal> {
        let token = self.take_token();
        let line = command.line(token)?;
        Ok((token, Action::Write(line)))
    }

    fn ended_refusal(&self) -> Refusal {
        match &self.ended {
            Some(ended) => Refusal::Ended(Box::new(ended.clone())),
            None => Refusal::Stopping,
        }
    }

    /// Whether `op` may run now, and if not, why.
    fn check(&self, op: &Op) -> Result<(), Refusal> {
        if self.is_ended() {
            return Err(self.ended_refusal());
        }
        if self.stopping.is_some() {
            return Err(Refusal::Stopping);
        }
        if let Op::Setup(_) = op {
            return Ok(());
        }
        match self.phase {
            Phase::Ended => Err(self.ended_refusal()),
            Phase::Starting => Err(Refusal::Starting),
            Phase::Running => Err(Refusal::Running),
            Phase::Exited => match op {
                Op::Inspect(inspect)
                    if inspect.request == Inspect::Breakpoint(BreakpointAction::List) =>
                {
                    Ok(())
                }
                _ => Err(Refusal::Exited),
            },
            Phase::Stopped => match op {
                Op::Resume(..) if self.mode == Mode::Core => Err(Refusal::CoreFile),
                _ => Ok(()),
            },
        }
    }

    /// A request from a tool.
    pub fn submit(&mut self, id: RequestId, request: Request, now: Instant) -> Vec<Action> {
        self.touch(now);
        let mut actions = Vec::new();
        let op = match request {
            Request::Stop(reason) => {
                self.begin_stop(reason, Some(id), now, &mut actions);
                return actions;
            }
            Request::Interrupt => {
                let reply = if self.is_ended() {
                    Err(self.ended_refusal())
                } else if self.stopping.is_some() {
                    Err(Refusal::Stopping)
                } else {
                    match self.phase {
                        Phase::Running => match self.write(&Command::new("exec-interrupt")) {
                            Ok((token, write)) => {
                                self.interrupts.push(token);
                                actions.push(write);
                                Ok(Outcome::InterruptSent(self.generation))
                            }
                            Err(refusal) => Err(refusal),
                        },
                        Phase::Starting => Err(Refusal::Starting),
                        Phase::Stopped | Phase::Exited | Phase::Ended => Ok(Outcome::NotRunning),
                    }
                };
                actions.push(Action::Reply(id, reply));
                return actions;
            }
            Request::Inspect(mut inspect) => {
                if let Some(current) = self.stop.as_ref().and_then(|stop| stop.thread) {
                    inspect.default_thread(ThreadId::new(current));
                }
                if let Err(refusal) = Self::check_texts(&inspect) {
                    actions.push(Action::Reply(id, Err(refusal)));
                    return actions;
                }
                Op::Inspect(Box::new(InspectOp::new(inspect)))
            }
            Request::Resume { action, thread } => {
                if let ResumeAction::Until(Some(location)) = &action
                    && let Err(refusal) = refuse_shell_function("the location", location)
                {
                    actions.push(Action::Reply(id, Err(refusal)));
                    return actions;
                }
                Op::Resume(action, thread)
            }
        };
        if let Err(refusal) = self.check(&op) {
            actions.push(Action::Reply(id, Err(refusal)));
            return actions;
        }
        if self.queue.len() >= limits::SESSION_QUEUE {
            actions.push(Action::Reply(
                id,
                Err(Refusal::QueueFull(limits::SESSION_QUEUE)),
            ));
            return actions;
        }
        self.queue.push_back((id, op));
        self.pump(now, &mut actions);
        actions
    }

    fn check_texts(inspect: &Inspect) -> Result<(), Refusal> {
        match inspect {
            Inspect::Evaluate { expression, .. } => {
                refuse_shell_function("the expression", expression)
            }
            Inspect::Memory { address, .. } => refuse_shell_function("the address", address),
            Inspect::Breakpoint(BreakpointAction::Insert(spec)) => {
                let (what, text, condition) = match spec {
                    BreakpointSpec::Location {
                        location,
                        condition,
                        ..
                    } => ("the location", location, condition),
                    BreakpointSpec::Watch {
                        expression,
                        condition,
                        ..
                    } => ("the watch expression", expression, condition),
                };
                refuse_shell_function(what, text)?;
                condition.as_deref().map_or(Ok(()), |condition| {
                    refuse_shell_function("the condition", condition)
                })
            }
            // The console is the deliberate way around the guard, and is opt-in.
            Inspect::Stack { .. }
            | Inspect::Variables { .. }
            | Inspect::Breakpoint(_)
            | Inspect::Console { .. } => Ok(()),
        }
    }

    /// Starts the next queued operation if nothing is in flight.
    fn pump(&mut self, now: Instant, actions: &mut Vec<Action>) {
        while self.in_flight.is_none() && self.prompt_seen {
            let Some((id, mut op)) = self.queue.pop_front() else {
                return;
            };
            // The state may have changed while it waited: a resume ahead of it, or an exit.
            if let Err(refusal) = self.check(&op) {
                actions.push(Action::Reply(id, Err(refusal)));
                continue;
            }
            let command = match &mut op {
                Op::Setup(setup) => Setup::command(&setup.step, &self.mode),
                Op::Inspect(inspect) => inspect.command(),
                Op::Resume(action, thread) => resume_command(action, *thread),
            };
            self.send(Some(id), op, &command, now, actions);
        }
    }

    fn send(
        &mut self,
        origin: Option<RequestId>,
        op: Op,
        command: &Command,
        now: Instant,
        actions: &mut Vec<Action>,
    ) {
        match self.write(command) {
            Ok((token, write)) => {
                actions.push(write);
                self.in_flight = Some(InFlight {
                    token,
                    deadline: now + limits::MI_COMMAND,
                    interrupted: false,
                    console: String::new(),
                    log: String::new(),
                    origin,
                    op,
                });
            }
            Err(refusal) => self.finish_op(origin, op, Err(refusal), now, actions),
        }
    }

    fn finish_op(
        &mut self,
        origin: Option<RequestId>,
        op: Op,
        result: Result<Outcome, Refusal>,
        now: Instant,
        actions: &mut Vec<Action>,
    ) {
        match (op, origin) {
            (Op::Setup(_), _) => {
                if let Err(refusal) = result {
                    let (reason, message) = match refusal {
                        Refusal::Gdb { message, .. } => (EndReason::SetupFailed, message),
                        Refusal::NothingToExamine(message) => (EndReason::StartFailed, message),
                        other => (EndReason::SetupFailed, other.to_string()),
                    };
                    self.end_message = Some((reason, message));
                    self.begin_stop(reason, None, now, actions);
                }
            }
            (_, Some(id)) => actions.push(Action::Reply(id, result)),
            (_, None) => {}
        }
    }

    /// A line of GDB's output.
    pub fn on_record(&mut self, record: &Record, now: Instant) -> Vec<Action> {
        let mut actions = Vec::new();
        match record {
            Record::Prompt => {
                if !self.prompt_seen {
                    self.prompt_seen = true;
                    // The guard goes first: nothing from a tool runs before it is in place.
                    if self.stopping.is_none() {
                        // Every setup command comes from Setup::command, this first one too.
                        let setup = Setup {
                            step: SetupStep::Guard,
                        };
                        let command = Setup::command(&setup.step, &self.mode);
                        self.send(None, Op::Setup(setup), &command, now, &mut actions);
                    }
                }
            }
            Record::Stream {
                kind: StreamKind::Log,
                text,
            } if says_target_lost(text) => self.lose_target(now, &mut actions),
            Record::Stream {
                kind: StreamKind::Log,
                text,
            } if !self.prompt_seen => {
                if self.start_log.len() < limits::START_LOG_BYTES {
                    self.start_log.push_str(text);
                }
            }
            Record::Stream {
                kind: StreamKind::Console,
                text,
            } if self.exiting_with_program() && inferior_fate(text).is_some() => {
                // The stop report says what GDB did, rather than what it was asked to do.
                if let (Some(stopping), Some(fate)) = (&mut self.stopping, inferior_fate(text)) {
                    stopping.program = fate;
                }
            }
            Record::Stream { kind, text } => {
                if let Some(in_flight) = &mut self.in_flight {
                    let buffer = match kind {
                        StreamKind::Console => &mut in_flight.console,
                        StreamKind::Log => &mut in_flight.log,
                        StreamKind::Target => return actions,
                    };
                    if buffer.len() < limits::DEBUG_OUTPUT_RING_BYTES {
                        buffer.push_str(text);
                    }
                }
            }
            Record::Async {
                kind: AsyncKind::Exec,
                class,
                results,
                ..
            } => match class.as_str() {
                "running" => {
                    if self.phase == Phase::Stopped {
                        self.phase = Phase::Running;
                    }
                }
                "stopped" => self.on_stopped(results, now, &mut actions),
                _ => {}
            },
            Record::Async { .. } | Record::Unknown(_) => {}
            Record::Result {
                class: ResultClass::Error,
                results,
                ..
            } if results.str("msg").is_some_and(says_target_lost) => {
                self.lose_target(now, &mut actions);
            }
            Record::Result {
                token,
                class,
                results,
            } => self.on_result(*token, *class, results, now, &mut actions),
        }
        actions
    }

    /// The persistent VM's QEMU is gone (the actor watches its pid).
    pub fn on_vm_gone(&mut self, now: Instant) -> Vec<Action> {
        let mut actions = Vec::new();
        self.lose_target(now, &mut actions);
        actions
    }

    /// GDB lost the program with the VM: what is waiting is refused saying so, and the session
    /// ends without asking GDB to interrupt or detach, which it can't do any more (an
    /// `-exec-interrupt` then crashed GDB on real QNX).
    fn lose_target(&mut self, now: Instant, actions: &mut Vec<Action>) {
        if self.target_lost() || self.is_ended() {
            return;
        }
        self.lose(Reach::Gdb);
        if let Some(stopping) = &mut self.stopping {
            stopping.program = ProgramFate::None;
            if let StopStep::Interrupting { .. } | StopStep::Detaching { .. } = stopping.step {
                self.exit_gdb(now, actions);
            }
            return;
        }
        if let Some(in_flight) = self.in_flight.take() {
            self.discarded.push(in_flight.token);
            if let Some(id) = in_flight.origin {
                actions.push(Action::Reply(id, Err(Refusal::VmGone)));
            }
        }
        for (id, op) in self.queue.drain(..) {
            if !matches!(op, Op::Setup(_)) {
                actions.push(Action::Reply(id, Err(Refusal::VmGone)));
            }
        }
        self.begin_stop(EndReason::VmGone, None, now, actions);
    }

    fn on_stopped(&mut self, results: &Results, now: Instant, actions: &mut Vec<Action>) {
        let stop = Stop::from_mi(results);
        if self.phase == Phase::Starting {
            // An attach reports its stop while the session is still being set up; the setup
            // reports the stop itself once it is done.
            return;
        }
        if matches!(self.phase, Phase::Stopped | Phase::Exited) {
            // A stop the server didn't resume for (a breakpoint in a function an evaluation called):
            // a new stop of its own generation.
            self.generation.0 += 1;
        }
        self.phase = if stop.reason.as_ref().is_some_and(StopReason::is_exit) {
            Phase::Exited
        } else {
            Phase::Stopped
        };
        if self.phase == Phase::Exited {
            if let Some(stopping) = &mut self.stopping {
                stopping.program = ProgramFate::None;
            }
            self.program_started = false;
        }
        self.stop = Some(stop);
        if let Some(Stopping {
            step: StopStep::Interrupting { .. },
            ..
        }) = &self.stopping
        {
            self.after_stopped(now, actions);
        } else {
            self.pump(now, actions);
        }
    }

    fn on_result(
        &mut self,
        token: Option<MiToken>,
        class: ResultClass,
        results: &Results,
        now: Instant,
        actions: &mut Vec<Action>,
    ) {
        let Some(token) = token else {
            return;
        };
        if let Some(at) = self.interrupts.iter().position(|t| *t == token) {
            self.interrupts.swap_remove(at);
            return;
        }
        if let Some(at) = self.discarded.iter().position(|t| *t == token) {
            self.discarded.swap_remove(at);
            return;
        }
        if let Some(Stopping {
            step: StopStep::Detaching { token: detach, .. },
            ..
        }) = &self.stopping
            && *detach == token
        {
            self.exit_gdb(now, actions);
            return;
        }
        if self
            .in_flight
            .as_ref()
            .is_none_or(|in_flight| in_flight.token != token)
        {
            return;
        }
        let Some(InFlight {
            origin,
            mut op,
            console,
            log,
            ..
        }) = self.in_flight.take()
        else {
            return;
        };
        if class == ResultClass::Running {
            self.generation.0 += 1;
            self.phase = Phase::Running;
            self.program_started = true;
            self.stop = None;
        }
        let answer = Answer {
            class,
            results,
            console: &console,
            log: &log,
        };
        let step = match &mut op {
            Op::Setup(setup) => self.setup_answer(setup, &answer),
            Op::Inspect(inspect) => inspect.on_answer(&answer),
            Op::Resume(..) => match answer.error() {
                Some(error) => Step::Finish(Err(error)),
                None if class == ResultClass::Running => {
                    Step::Finish(Ok(Outcome::Resumed(self.generation)))
                }
                None => Step::Finish(Err(Refusal::Unreadable("the resume"))),
            },
        };
        match step {
            Step::Send(command) => self.send(origin, op, &command, now, actions),
            Step::Finish(result) => {
                self.finish_op(origin, op, result, now, actions);
                self.pump(now, actions);
            }
        }
    }

    fn setup_answer(&mut self, setup: &mut Setup, answer: &Answer<'_>) -> Step {
        if let Some(error) = answer.error() {
            return Step::Finish(Err(error));
        }
        let started = match setup.step {
            SetupStep::Run => Some(Started::Launched),
            SetupStep::Threads => Some(Started::Examining(ThreadList::from_mi(answer.results))),
            _ => None,
        };
        match started {
            Some(Started::Launched) => {
                if answer.class == ResultClass::Running {
                    Step::Finish(Ok(Outcome::NotRunning))
                } else {
                    Step::Finish(Err(Refusal::Unreadable("-exec-run")))
                }
            }
            Some(Started::Examining(list)) if list.threads.is_empty() => {
                // On QNX a pid with no process, or one another debugger holds, gives "Failed to
                // attach" before the prompt and no threads after it.
                let said = self
                    .start_log
                    .lines()
                    .map(str::trim)
                    .filter(|line| {
                        !line.is_empty() && !line.ends_with("Error in sourced command file:")
                    })
                    .collect::<Vec<_>>()
                    .join(" ");
                let what = match self.mode {
                    Mode::Core => "GDB couldn't open the core file",
                    Mode::Attach | Mode::Launch { .. } => "GDB couldn't attach to the process",
                };
                let message = if said.is_empty() {
                    format!("{what}: it reports no threads")
                } else {
                    format!("{what}: {said}")
                };
                // Nothing to detach from as the session ends.
                self.lose(Reach::Gdb);
                Step::Finish(Err(Refusal::NothingToExamine(message)))
            }
            Some(Started::Examining(list)) => {
                let thread = list
                    .current
                    .map(ThreadId::get)
                    .or_else(|| list.threads.first().map(|t| t.id));
                let frame: Option<Frame> = list
                    .threads
                    .iter()
                    .find(|t| Some(t.id) == thread)
                    .and_then(|t| t.frames.first().cloned());
                let (reason, attached) = match self.mode {
                    Mode::Core => (StopReason::Core, false),
                    Mode::Attach | Mode::Launch { .. } => (StopReason::Attached, true),
                };
                self.program_started = attached;
                self.stop = Some(Stop::made(reason, thread, frame));
                self.phase = Phase::Stopped;
                Step::Finish(Ok(Outcome::NotRunning))
            }
            None => {
                setup.step = Setup::after(&setup.step, &self.mode);
                if let (
                    SetupStep::Main,
                    Mode::Launch {
                        stop_at: StopAt::FirstBreakpoint,
                        ..
                    },
                ) = (&setup.step, &self.mode)
                {
                    setup.step = SetupStep::Run;
                }
                Step::Send(Setup::command(&setup.step, &self.mode))
            }
        }
    }

    /// GDB's output ended.
    pub fn on_output_closed(&mut self, now: Instant) -> Vec<Action> {
        let mut actions = Vec::new();
        self.lose(Reach::Nothing);
        if self.is_ended() {
            return actions;
        }
        if let Some(stopping) = &mut self.stopping {
            if let StopStep::Interrupting { .. } | StopStep::Detaching { .. } = stopping.step {
                let deadline = (now + limits::STOP_EXIT_WAIT).min(stopping.budget);
                stopping.step = StopStep::WaitingExit { deadline };
                actions.push(Action::CloseInput);
            }
            return actions;
        }
        let reason = if self.phase == Phase::Starting && !self.prompt_seen {
            EndReason::StartFailed
        } else {
            EndReason::GdbExited
        };
        self.begin_stop(reason, None, now, &mut actions);
        actions
    }

    /// GDB wrote something the server can't read; the session can't go on.
    pub fn on_protocol_error(&mut self, now: Instant) -> Vec<Action> {
        let mut actions = Vec::new();
        self.lose(Reach::Nothing);
        self.begin_stop(EndReason::ProtocolError, None, now, &mut actions);
        actions
    }

    /// The child exited.
    pub fn on_exit(
        &mut self,
        status: ChildStatus,
        stderr_tail: String,
        _now: Instant,
    ) -> Vec<Action> {
        let mut actions = Vec::new();
        if self.is_ended() {
            return actions;
        }
        let reason = match &self.stopping {
            Some(stopping) => stopping.reason,
            None if self.phase == Phase::Starting => EndReason::StartFailed,
            None => EndReason::GdbExited,
        };
        let gdb_message = self.end_message.take().map(|(_, message)| message);
        let ended = Ended {
            reason,
            exit_status: status.code,
            signal: status.signal,
            gdb_message,
            stderr_tail,
        };
        self.ended = Some(ended);
        let program = match &self.stopping {
            Some(stopping) => stopping.program,
            None => ProgramFate::None,
        };
        let cleanup = self
            .stopping
            .as_ref()
            .map_or(Cleanup::Clean, |stopping| stopping.cleanup);
        let requesters = self
            .stopping
            .take()
            .map(|stopping| stopping.requesters)
            .unwrap_or_default();
        self.phase = Phase::Ended;
        self.abort_all(&mut actions);
        let report = StopReport {
            program,
            cleanup,
            exit_status: status.code,
        };
        for id in requesters {
            actions.push(Action::Reply(id, Ok(Outcome::Stopped(report))));
        }
        actions
    }

    /// Time passed.
    pub fn on_tick(&mut self, now: Instant) -> Vec<Action> {
        let mut actions = Vec::new();
        if self.is_ended() {
            return actions;
        }
        if let Some(stopping) = &mut self.stopping {
            match stopping.step {
                StopStep::Interrupting { deadline } if now >= deadline => {
                    self.after_stopped(now, &mut actions);
                }
                StopStep::Detaching { deadline, .. } if now >= deadline => {
                    self.exit_gdb(now, &mut actions);
                }
                StopStep::WaitingExit { deadline } if now >= deadline => {
                    // SIGTERM gets its whole wait, whatever is left of the budget: qnx-mac's trap
                    // tears the session down, and SIGKILL would skip that.
                    actions.push(Action::Terminate);
                    stopping.step = StopStep::Terminated {
                        deadline: now + limits::STOP_TERM_WAIT,
                    };
                }
                StopStep::Terminated { deadline } if now >= deadline => {
                    actions.push(Action::Kill);
                    stopping.cleanup = Cleanup::Forced;
                    stopping.step = StopStep::Killed;
                }
                _ => {}
            }
            return actions;
        }
        if let Some(in_flight) = &mut self.in_flight
            && now >= in_flight.deadline
        {
            if in_flight.interrupted {
                // GDB answered neither the command nor the interrupt.
                if let Some(InFlight { origin, op, .. }) = self.in_flight.take() {
                    self.finish_op(origin, op, Err(Refusal::NoAnswer), now, &mut actions);
                }
                self.end_message = None;
                self.broken(EndReason::GdbStoppedAnswering, now, &mut actions);
                return actions;
            }
            in_flight.interrupted = true;
            in_flight.deadline = now + limits::MI_INTERRUPT_GRACE;
            let token = self.take_token();
            if let Ok(line) = Command::new("exec-interrupt").line(token) {
                self.interrupts.push(token);
                actions.push(Action::Write(line));
            }
            return actions;
        }
        if self.phase == Phase::Starting && now >= self.start_deadline {
            self.begin_stop(EndReason::StartTimedOut, None, now, &mut actions);
        } else if now >= self.last_activity + self.idle_timeout {
            self.begin_stop(EndReason::IdleTimeout, None, now, &mut actions);
        }
        actions
    }

    /// Refuses everything waiting, and discards the answer of the command in flight.
    fn abort_all(&mut self, actions: &mut Vec<Action>) {
        let refusal = if self.is_ended() {
            self.ended_refusal()
        } else {
            Refusal::Stopping
        };
        if let Some(in_flight) = self.in_flight.take() {
            self.discarded.push(in_flight.token);
            if let Some(id) = in_flight.origin {
                actions.push(Action::Reply(id, Err(refusal.clone())));
            }
        }
        for (id, op) in self.queue.drain(..) {
            if !matches!(op, Op::Setup(_)) {
                actions.push(Action::Reply(id, Err(refusal.clone())));
            }
        }
    }

    /// GDB has been told to exit, with a program to kill or detach from.
    fn exiting_with_program(&self) -> bool {
        matches!(
            &self.stopping,
            Some(Stopping {
                step: StopStep::WaitingExit { .. } | StopStep::Terminated { .. },
                program: ProgramFate::Killed | ProgramFate::Detached,
                ..
            })
        )
    }

    fn program_fate(&self) -> ProgramFate {
        match self.mode {
            _ if self.phase == Phase::Exited || self.reach == Reach::Gdb => ProgramFate::None,
            Mode::Attach if self.prompt_seen => ProgramFate::Detached,
            Mode::Launch { .. } if self.program_started => ProgramFate::Killed,
            Mode::Core | Mode::Attach | Mode::Launch { .. } => ProgramFate::None,
        }
    }

    /// Starts the stop sequence (docs/mcp.md, "Stopping a session").
    fn begin_stop(
        &mut self,
        reason: EndReason,
        requester: Option<RequestId>,
        now: Instant,
        actions: &mut Vec<Action>,
    ) {
        if self.is_ended() {
            if let Some(id) = requester {
                let ended = self.ended.clone();
                let report = StopReport {
                    program: ProgramFate::None,
                    cleanup: Cleanup::Clean,
                    exit_status: ended.and_then(|ended| ended.exit_status),
                };
                actions.push(Action::Reply(id, Ok(Outcome::Stopped(report))));
            }
            return;
        }
        if let Some(stopping) = &mut self.stopping {
            stopping.requesters.extend(requester);
            return;
        }
        self.abort_all(actions);
        let budget = now + limits::SESSION_STOP_BUDGET;
        let program = self.program_fate();
        let step = StopStep::WaitingExit { deadline: now };
        self.stopping = Some(Stopping {
            reason,
            step,
            budget,
            program,
            cleanup: Cleanup::Clean,
            requesters: requester.into_iter().collect(),
        });
        if self.gdb_gone() {
            // GDB can't be asked anything: wait for qnx-mac to notice its input closing.
            actions.push(Action::CloseInput);
            self.set_step(StopStep::WaitingExit {
                deadline: (now + limits::STOP_EXIT_WAIT).min(budget),
            });
            return;
        }
        if !self.prompt_seen {
            // Before GDB's prompt qnx-mac is still copying or connecting: its trap tears down
            // whatever it has started.
            actions.push(Action::CloseInput);
            actions.push(Action::Terminate);
            self.set_step(StopStep::Terminated {
                deadline: (now + limits::STOP_EXIT_WAIT).min(budget),
            });
            return;
        }
        if self.phase == Phase::Running && !self.target_lost() {
            let token = self.take_token();
            if let Ok(line) = Command::new("exec-interrupt").line(token) {
                self.interrupts.push(token);
                actions.push(Action::Write(line));
            }
            self.set_step(StopStep::Interrupting {
                deadline: (now + limits::STOP_INTERRUPT_WAIT).min(budget),
            });
            return;
        }
        self.after_stopped(now, actions);
    }

    /// Stops a session whose GDB can't be asked anything: closes its input and waits for its exit.
    fn broken(&mut self, reason: EndReason, now: Instant, actions: &mut Vec<Action>) {
        self.lose(Reach::Nothing);
        self.begin_stop(reason, None, now, actions);
    }

    fn set_step(&mut self, step: StopStep) {
        if let Some(stopping) = &mut self.stopping {
            stopping.step = step;
        }
    }

    /// The program is stopped (or never ran): detach from an attached process, then exit GDB.
    fn after_stopped(&mut self, now: Instant, actions: &mut Vec<Action>) {
        let Some(stopping) = &self.stopping else {
            return;
        };
        let budget = stopping.budget;
        if stopping.program == ProgramFate::Detached && self.phase != Phase::Exited {
            let token = self.take_token();
            if let Ok(line) = Command::new("target-detach").line(token) {
                actions.push(Action::Write(line));
                self.set_step(StopStep::Detaching {
                    token,
                    deadline: (now + limits::STOP_COMMAND_WAIT).min(budget),
                });
                return;
            }
        }
        self.exit_gdb(now, actions);
    }

    /// `-gdb-exit` and close GDB's input; GDB kills a program it started as it exits.
    fn exit_gdb(&mut self, now: Instant, actions: &mut Vec<Action>) {
        let Some(budget) = self.stopping.as_ref().map(|stopping| stopping.budget) else {
            return;
        };
        let token = self.take_token();
        if let Ok(line) = Command::new("gdb-exit").line(token) {
            self.discarded.push(token);
            actions.push(Action::Write(line));
        }
        actions.push(Action::CloseInput);
        self.set_step(StopStep::WaitingExit {
            deadline: (now + limits::STOP_EXIT_WAIT).min(budget),
        });
    }
}

fn resume_command(action: &ResumeAction, thread: Option<ThreadId>) -> Command {
    let command = match action {
        ResumeAction::Continue => Command::new("exec-continue"),
        ResumeAction::Next => Command::new("exec-next"),
        ResumeAction::Step => Command::new("exec-step"),
        ResumeAction::Finish => Command::new("exec-finish"),
        ResumeAction::Until(None) => Command::new("exec-until"),
        ResumeAction::Until(Some(location)) => {
            Command::new("exec-until").text("the location", location.clone())
        }
        ResumeAction::NextInstruction => Command::new("exec-next-instruction"),
        ResumeAction::StepInstruction => Command::new("exec-step-instruction"),
    };
    match thread {
        Some(thread) => command.thread(thread),
        None => command,
    }
}

#[cfg(test)]
#[path = "machine_tests.rs"]
mod tests;
