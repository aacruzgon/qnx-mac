//! Jobs: runs, builds and VM starts that outlive the tool call that started them.
//!
//! No tool call lasts more than [`limits::WAIT_MAX_SECONDS`], so `qnx_run`, `qnx_build`,
//! `qnx_vm_start`, `qnx_cargo_build` and `qnx_cargo_test` start a job, wait for it for a while, and leave the model a job id to wait on
//! with `qnx_job_wait` or stop with `qnx_job_cancel`.
//!
//! [`Table`] is the sans-I/O part (docs/rust-style.md, rule 26): which jobs exist, which are kept
//! and for how long, and what a lookup of a forgotten id says. [`Jobs`] drives it: each job is a
//! tokio task that owns its qnx-mac child (rule 21) and publishes its phase on a watch channel,
//! which waits read without locking anything across an await (rule 23).

use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use schemars::JsonSchema;
use serde::Serialize;
use tokio::sync::{Semaphore, watch};
use tokio_util::sync::CancellationToken;

use crate::cli::{
    self, BuildReport, CargoReport, CliError, QnxMac, RunReport, VmOutcome, VmStatus,
};
use crate::ids::JobId;
use crate::limits;
use crate::process::{Overflow, Signal, Spawn, read_capped, read_tail};

/// What a job does.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum JobKind {
    /// `qnx-mac run`.
    Run,
    /// `qnx-mac build`.
    Build,
    /// `qnx-mac vm start`.
    VmStart,
    /// `qnx-mac cargo build`.
    CargoBuild,
    /// `qnx-mac cargo test`.
    CargoTest,
    /// `qnx-mac serial record`.
    SerialRecord,
    /// `qnx-mac trace`.
    Trace,
}

/// Where a job is in its life.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum JobState {
    /// Still going: wait again with `qnx_job_wait`.
    Running,
    /// Done; `result` says how it went.
    Finished,
    /// Stopped by `qnx_job_cancel` or a cancelled tool call; `result` has what qnx-mac reported.
    Cancelled,
}

/// What qnx-mac reported for a job.
#[derive(Debug, Clone, PartialEq)]
pub enum JobReport {
    /// A run's result.
    Run(RunReport),
    /// A build's result.
    Build(BuildReport),
    /// A VM start's result.
    VmStart(VmOutcome<VmStatus>),
    /// A cargo build's or test's result.
    Cargo(CargoReport),
    /// A serial recording's result.
    SerialRecord(crate::serial::SerialReply<crate::serial::SerialRecorded>),
    /// A trace's result.
    Trace(Box<crate::trace::TraceReport>),
}

/// Why a job has no report.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum JobError {
    /// qnx-mac couldn't be started.
    #[error("qnx-mac couldn't be started: {0}")]
    Start(String),
    /// It printed no result.
    #[error("qnx-mac stopped without a result (exit status {status:?}): {stderr_tail}")]
    NoResult {
        /// Its exit status.
        status: Option<i32>,
        /// The end of its standard error.
        stderr_tail: String,
    },
    /// Its result couldn't be read.
    #[error("qnx-mac's result couldn't be read: {0}")]
    BadResult(String),
    /// Its output was over the limit.
    #[error("the program's output was more than the {max} bytes the server reads")]
    TooLarge {
        /// The limit.
        max: usize,
    },
    /// It was cancelled before it started.
    #[error("the job was cancelled before qnx-mac started")]
    CancelledBeforeStart,
    /// It was cancelled, and qnx-mac ended before it could report anything.
    #[error(
        "the job was cancelled, and qnx-mac ended before it reported anything (exit status {status:?})"
    )]
    CancelledWithoutResult {
        /// Its exit status.
        status: Option<i32>,
    },
}

/// How a job ended.
#[derive(Debug, Clone, PartialEq)]
pub struct JobOutcome {
    /// What qnx-mac reported, or why there is nothing.
    pub report: Result<JobReport, JobError>,
    /// Whether it was cancelled.
    pub cancelled: bool,
    /// When it ended.
    pub finished_at: Instant,
}

/// A job's phase, as its task publishes it.
#[derive(Debug, Clone)]
pub enum Phase {
    /// Going; the text says what is happening, for progress notifications.
    Running(&'static str),
    /// Ended.
    Ended(Arc<JobOutcome>),
}

/// Why a job id is no longer known.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Forgotten {
    /// It finished more than [`limits::JOB_RETENTION`] ago.
    Expired,
    /// More than [`limits::JOBS_KEPT`] jobs finished after it.
    Displaced,
}

/// A job id the table can't answer for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum LookupError {
    /// Never issued by this server.
    #[error("there is no job {0} in this server")]
    Unknown(JobId),
    /// Issued, but no longer kept.
    #[error("job {0} finished too long ago and is no longer kept")]
    Forgotten(JobId, Forgotten),
}

/// What the table needs to know of an entry's handle.
pub trait Finish {
    /// When the job ended, if it has.
    fn finished_at(&self) -> Option<Instant>;
}

/// One job in the table.
#[derive(Debug)]
pub struct Entry<H> {
    /// Its id.
    pub id: JobId,
    /// What it does.
    pub kind: JobKind,
    /// The program it runs or builds, for `qnx_status`.
    pub program: Option<String>,
    /// When it started.
    pub started: Instant,
    /// Which limit it waited on.
    pub slot: Slot,
    /// For a run, the output kept per stream in its result.
    pub output_limit: usize,
    /// The live part.
    pub handle: H,
}

/// The jobs this server knows, without I/O.
#[derive(Debug)]
pub struct Table<H> {
    entries: VecDeque<Entry<H>>,
    forgotten: VecDeque<(JobId, Forgotten)>,
}

impl<H> Default for Table<H> {
    fn default() -> Self {
        Self {
            entries: VecDeque::new(),
            forgotten: VecDeque::new(),
        }
    }
}

/// How many forgotten ids are remembered, to say why a lookup fails.
const FORGOTTEN_KEPT: usize = 1024;

impl<H: Finish> Table<H> {
    /// Whether an id is already in use.
    pub fn contains(&self, id: JobId) -> bool {
        self.entries.iter().any(|entry| entry.id == id)
            || self.forgotten.iter().any(|(old, _)| *old == id)
    }

    /// Adds a job.
    pub fn insert(&mut self, entry: Entry<H>) {
        self.entries.push_back(entry);
    }

    /// Forgets jobs that ended too long ago, and the oldest ended ones beyond the limit.
    pub fn prune(&mut self, now: Instant) {
        let forget = |id, why, forgotten: &mut VecDeque<(JobId, Forgotten)>| {
            forgotten.push_back((id, why));
            if forgotten.len() > FORGOTTEN_KEPT {
                forgotten.pop_front();
            }
        };
        let mut kept = VecDeque::with_capacity(self.entries.len());
        for entry in self.entries.drain(..) {
            match entry.handle.finished_at() {
                Some(at) if now.saturating_duration_since(at) >= limits::JOB_RETENTION => {
                    forget(entry.id, Forgotten::Expired, &mut self.forgotten);
                }
                _ => kept.push_back(entry),
            }
        }
        let mut ended = kept
            .iter()
            .filter(|entry| entry.handle.finished_at().is_some())
            .count();
        while ended > limits::JOBS_KEPT {
            // The entries are in start order; the oldest ended one goes.
            let Some(oldest) = kept
                .iter()
                .enumerate()
                .filter_map(|(i, entry)| entry.handle.finished_at().map(|at| (at, i)))
                .min()
                .map(|(_, i)| i)
            else {
                break;
            };
            if let Some(entry) = kept.remove(oldest) {
                forget(entry.id, Forgotten::Displaced, &mut self.forgotten);
            }
            ended -= 1;
        }
        self.entries = kept;
    }

    /// Finds a job.
    pub fn get(&self, id: JobId) -> Result<&Entry<H>, LookupError> {
        if let Some(entry) = self.entries.iter().find(|entry| entry.id == id) {
            return Ok(entry);
        }
        match self.forgotten.iter().find(|(old, _)| *old == id) {
            Some((_, why)) => Err(LookupError::Forgotten(id, *why)),
            None => Err(LookupError::Unknown(id)),
        }
    }

    /// Every job kept, oldest first.
    pub fn iter(&self) -> impl Iterator<Item = &Entry<H>> {
        self.entries.iter()
    }

    /// Takes every entry, for shutdown.
    pub fn drain(&mut self) -> Vec<Entry<H>> {
        self.entries.drain(..).collect()
    }
}

// ------------------------------------------------------------------------------------ the driver

/// The live part of a job.
#[derive(Debug)]
pub struct Live {
    phase: watch::Receiver<Phase>,
    cancel: CancellationToken,
    task: Option<tokio::task::JoinHandle<()>>,
}

impl Finish for Live {
    fn finished_at(&self) -> Option<Instant> {
        match &*self.phase.borrow() {
            Phase::Running(_) => None,
            Phase::Ended(outcome) => Some(outcome.finished_at),
        }
    }
}

/// A job as a tool reports it.
#[derive(Debug, Clone)]
pub struct JobView {
    /// Its id.
    pub id: JobId,
    /// What it does.
    pub kind: JobKind,
    /// Running, finished or cancelled.
    pub state: JobState,
    /// How long it has run, or ran.
    pub elapsed: Duration,
    /// The program, if it has one.
    pub program: Option<String>,
    /// What it is doing, while it runs.
    pub activity: Option<&'static str>,
    /// Which limit it waited on.
    pub slot: Slot,
    /// For a run, the output kept per stream in its result.
    pub output_limit: usize,
    /// How it ended.
    pub outcome: Option<Arc<JobOutcome>>,
}

/// Which concurrency limit a job waits on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Slot {
    /// A run that boots its own QEMU: one at a time.
    OneShot,
    /// A run in the persistent VM: up to `--max-runs`, else refused.
    Persistent,
    /// A build: two at a time.
    Build,
    /// A VM start: qnx-mac's lock is enough.
    None,
}

/// Why a job wasn't started.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum StartError {
    /// The persistent VM already runs `--max-runs` programs for this server.
    #[error("{0} runs are already going in the persistent VM, the most this server allows")]
    RunsBusy(usize),
    /// Too many one-shot runs wait for the one that boots.
    #[error("{0} runs are already waiting to boot QNX one at a time")]
    OneShotQueueFull(usize),
    /// Too many builds wait.
    #[error("{0} builds are already waiting")]
    BuildQueueFull(usize),
    /// The server is shutting down.
    #[error("the server is shutting down")]
    ShuttingDown,
}

/// The jobs of this server and the limits on them.
#[derive(Debug)]
pub struct Jobs {
    table: Mutex<Table<Live>>,
    qnx_mac: QnxMac,
    one_shot: Arc<Semaphore>,
    one_shot_waiting: Arc<std::sync::atomic::AtomicUsize>,
    persistent: Arc<Semaphore>,
    max_runs: usize,
    builds: Arc<Semaphore>,
    builds_waiting: Arc<std::sync::atomic::AtomicUsize>,
    closed: std::sync::atomic::AtomicBool,
}

/// A job to start.
#[derive(Debug)]
pub struct JobSpec {
    /// What it does.
    pub kind: JobKind,
    /// The qnx-mac command.
    pub spawn: Spawn,
    /// The program, for `qnx_status`.
    pub program: Option<String>,
    /// Which limit it waits on.
    pub slot: Slot,
    /// What it does once started, for progress notifications.
    pub activity: &'static str,
    /// For a run, the output kept per stream in its result.
    pub output_limit: usize,
}

impl Jobs {
    /// No jobs yet, with `max_runs` runs at once in the persistent VM.
    pub fn new(qnx_mac: QnxMac, max_runs: usize) -> Self {
        Self {
            table: Mutex::new(Table::default()),
            qnx_mac,
            one_shot: Arc::new(Semaphore::new(1)),
            one_shot_waiting: Arc::default(),
            persistent: Arc::new(Semaphore::new(max_runs)),
            max_runs,
            builds: Arc::new(Semaphore::new(limits::BUILDS_AT_ONCE)),
            builds_waiting: Arc::default(),
            closed: std::sync::atomic::AtomicBool::new(false),
        }
    }

    fn table(&self) -> std::sync::MutexGuard<'_, Table<Live>> {
        // The table holds no invariant a panicking holder could break halfway.
        self.table.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Starts a job.
    pub fn start(&self, spec: JobSpec) -> Result<JobId, StartError> {
        use std::sync::atomic::Ordering;
        if self.closed.load(Ordering::SeqCst) {
            return Err(StartError::ShuttingDown);
        }
        // The permit is taken now if the limit refuses rather than queues, else in the task.
        let permit = match spec.slot {
            Slot::Persistent => match Arc::clone(&self.persistent).try_acquire_owned() {
                Ok(permit) => Permit::Held(permit),
                Err(_) => return Err(StartError::RunsBusy(self.max_runs)),
            },
            Slot::OneShot => {
                let waiting = self.one_shot_waiting.fetch_add(1, Ordering::SeqCst);
                if waiting >= limits::ONE_SHOT_QUEUED {
                    self.one_shot_waiting.fetch_sub(1, Ordering::SeqCst);
                    return Err(StartError::OneShotQueueFull(limits::ONE_SHOT_QUEUED));
                }
                Permit::Wait(
                    Arc::clone(&self.one_shot),
                    Arc::clone(&self.one_shot_waiting),
                    "waiting for another run to finish booting QNX",
                )
            }
            Slot::Build => {
                let waiting = self.builds_waiting.fetch_add(1, Ordering::SeqCst);
                if waiting >= limits::BUILDS_QUEUED {
                    self.builds_waiting.fetch_sub(1, Ordering::SeqCst);
                    return Err(StartError::BuildQueueFull(limits::BUILDS_QUEUED));
                }
                Permit::Wait(
                    Arc::clone(&self.builds),
                    Arc::clone(&self.builds_waiting),
                    "waiting for another build to finish",
                )
            }
            Slot::None => Permit::None,
        };
        let mut table = self.table();
        table.prune(Instant::now());
        let mut id = JobId::random();
        while table.contains(id) {
            id = JobId::random();
        }
        let first = match &permit {
            Permit::Wait(_, _, waiting) => waiting,
            Permit::Held(_) | Permit::None => spec.activity,
        };
        let (sender, receiver) = watch::channel(Phase::Running(first));
        let cancel = CancellationToken::new();
        let task = tokio::spawn(drive(
            self.qnx_mac.clone(),
            spec.kind,
            spec.spawn,
            spec.activity,
            permit,
            cancel.clone(),
            sender,
        ));
        tracing::info!(job = %id, kind = ?spec.kind, program = spec.program.as_deref().unwrap_or(""), "job started");
        table.insert(Entry {
            id,
            kind: spec.kind,
            program: spec.program,
            started: Instant::now(),
            slot: spec.slot,
            output_limit: spec.output_limit,
            handle: Live {
                phase: receiver,
                cancel,
                task: Some(task),
            },
        });
        Ok(id)
    }

    fn view(entry: &Entry<Live>, now: Instant) -> JobView {
        let phase = entry.handle.phase.borrow().clone();
        let (state, activity, outcome, end) = match phase {
            Phase::Running(activity) => (JobState::Running, Some(activity), None, now),
            Phase::Ended(outcome) => {
                let state = if outcome.cancelled {
                    JobState::Cancelled
                } else {
                    JobState::Finished
                };
                let end = outcome.finished_at;
                (state, None, Some(outcome), end)
            }
        };
        JobView {
            id: entry.id,
            kind: entry.kind,
            state,
            elapsed: end.saturating_duration_since(entry.started),
            program: entry.program.clone(),
            activity,
            slot: entry.slot,
            output_limit: entry.output_limit,
            outcome,
        }
    }

    /// The job now.
    pub fn get(&self, id: JobId) -> Result<JobView, LookupError> {
        let now = Instant::now();
        let mut table = self.table();
        table.prune(now);
        table.get(id).map(|entry| Self::view(entry, now))
    }

    /// Every job kept, for `qnx_status`.
    pub fn list(&self) -> Vec<JobView> {
        let now = Instant::now();
        let mut table = self.table();
        table.prune(now);
        table.iter().map(|entry| Self::view(entry, now)).collect()
    }

    /// Waits until the job ends or `budget` passes.
    pub async fn wait(&self, id: JobId, budget: Duration) -> Result<JobView, LookupError> {
        let mut receiver = {
            let mut table = self.table();
            table.prune(Instant::now());
            table.get(id)?.handle.phase.clone()
        };
        let ended = receiver.wait_for(|phase| matches!(phase, Phase::Ended(_)));
        // A closed channel means the task has gone; the table says how it ended.
        let _ended_in_time = tokio::time::timeout(budget, ended).await.is_ok();
        self.get(id)
    }

    /// Cancels a job and waits for what qnx-mac reports, up to [`limits::JOB_CANCEL_WAIT`] and the
    /// kill that follows it. A job that has ended stays as it was.
    pub async fn cancel(&self, id: JobId) -> Result<JobView, LookupError> {
        let cancel = self.table().get(id)?.handle.cancel.clone();
        cancel.cancel();
        let budget = limits::JOB_CANCEL_WAIT + limits::JOB_KILL_WAIT + Duration::from_secs(1);
        self.wait(id, budget).await
    }

    /// A token that cancels the job when dropped or cancelled, for a tool call that the client may
    /// cancel while it waits.
    pub fn cancel_token(&self, id: JobId) -> Option<CancellationToken> {
        self.table()
            .get(id)
            .ok()
            .map(|entry| entry.handle.cancel.clone())
    }

    /// The `bin/qnx-mac` jobs run.
    pub const fn qnx_mac(&self) -> &QnxMac {
        &self.qnx_mac
    }

    /// Cancels every job and waits for their tasks until `deadline`. Returns how many were still
    /// going at the deadline.
    pub async fn shutdown(&self, deadline: tokio::time::Instant) -> usize {
        self.closed.store(true, std::sync::atomic::Ordering::SeqCst);
        let tasks: Vec<_> = {
            let mut table = self.table();
            table
                .drain()
                .into_iter()
                .filter_map(|mut entry| {
                    entry.handle.cancel.cancel();
                    entry.handle.task.take()
                })
                .collect()
        };
        let mut left = 0;
        for task in tasks {
            let abort = task.abort_handle();
            if tokio::time::timeout_at(deadline, task).await.is_err() {
                // The task's child gets SIGTERM from its owner's drop when the task is aborted.
                abort.abort();
                left += 1;
            }
        }
        left
    }
}

enum Permit {
    Held(tokio::sync::OwnedSemaphorePermit),
    Wait(
        Arc<Semaphore>,
        Arc<std::sync::atomic::AtomicUsize>,
        &'static str,
    ),
    None,
}

/// A job's task: waits for its slot, runs qnx-mac, reads its result, and publishes the outcome.
async fn drive(
    qnx_mac: QnxMac,
    kind: JobKind,
    spawn: Spawn,
    activity: &'static str,
    permit: Permit,
    cancel: CancellationToken,
    phase: watch::Sender<Phase>,
) {
    let ended = |report, cancelled| {
        Phase::Ended(Arc::new(JobOutcome {
            report,
            cancelled,
            finished_at: Instant::now(),
        }))
    };
    let _permit = match permit {
        Permit::Held(permit) => Some(permit),
        Permit::None => None,
        Permit::Wait(semaphore, waiting, _) => {
            let acquired = tokio::select! {
                permit = semaphore.acquire_owned() => permit.ok(),
                () = cancel.cancelled() => None,
            };
            waiting.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
            if acquired.is_none() {
                phase.send_replace(ended(Err(JobError::CancelledBeforeStart), true));
                return;
            }
            phase.send_replace(Phase::Running(activity));
            acquired
        }
    };
    let (report, cancelled) = run(&qnx_mac, kind, &spawn, &cancel).await;
    tracing::info!(?kind, cancelled, ok = report.is_ok(), "job ended");
    phase.send_replace(ended(report, cancelled));
}

async fn run(
    qnx_mac: &QnxMac,
    kind: JobKind,
    spawn: &Spawn,
    cancel: &CancellationToken,
) -> (Result<JobReport, JobError>, bool) {
    let mut child = match spawn.start(qnx_mac.environment()) {
        Ok(child) => child,
        Err(error) => return (Err(JobError::Start(error.to_string())), false),
    };
    let stdout = child.stdout.take();
    let stderr = child.stderr.take();
    let read = async {
        let stdout = async {
            match stdout {
                Some(stdout) => read_capped(stdout, limits::CLI_JSON_MAX_BYTES)
                    .await
                    .unwrap_or((Vec::new(), Overflow::No)),
                None => (Vec::new(), Overflow::No),
            }
        };
        let stderr = async {
            match stderr {
                Some(stderr) => Some(read_tail(stderr, limits::STDERR_TAIL_BYTES).await),
                None => None,
            }
        };
        tokio::join!(stdout, stderr)
    };
    tokio::pin!(read);
    let mut cancelled = false;
    let ((stdout, overflow), stderr) = tokio::select! {
        output = &mut read => output,
        () = cancel.cancelled() => {
            cancelled = true;
            // qnx-mac stops the program on QNX (or the boot) and prints what it got.
            child.signal(Signal::Terminate);
            if let Ok(output) = tokio::time::timeout(limits::JOB_CANCEL_WAIT, &mut read).await {
                output
            } else {
                child.signal(Signal::Kill);
                tokio::time::timeout(limits::JOB_KILL_WAIT, &mut read)
                    .await
                    .unwrap_or(((Vec::new(), Overflow::No), None))
            }
        }
    };
    let status =
        if let Ok(Ok(status)) = tokio::time::timeout(limits::JOB_KILL_WAIT, child.wait()).await {
            status.code
        } else {
            child.signal(Signal::Kill);
            None
        };
    if overflow == Overflow::Yes {
        return (
            Err(JobError::TooLarge {
                max: limits::CLI_JSON_MAX_BYTES,
            }),
            cancelled,
        );
    }
    let Some(line) = cli::last_line(&stdout) else {
        if cancelled {
            return (Err(JobError::CancelledWithoutResult { status }), cancelled);
        }
        let stderr_tail = stderr.map(|tail| tail.last_lines(5)).unwrap_or_default();
        return (
            Err(JobError::NoResult {
                status,
                stderr_tail,
            }),
            cancelled,
        );
    };
    let parsed = match kind {
        JobKind::Run => cli::parse("run", line).map(JobReport::Run),
        JobKind::Build => cli::parse("build", line).map(JobReport::Build),
        JobKind::VmStart => cli::parse_vm("vm start", line).map(JobReport::VmStart),
        JobKind::CargoBuild | JobKind::CargoTest => cli::parse("cargo", line).map(JobReport::Cargo),
        JobKind::SerialRecord => {
            crate::serial::parse("serial record", line).map(JobReport::SerialRecord)
        }
        JobKind::Trace => {
            cli::parse("trace", line).map(|report| JobReport::Trace(Box::new(report)))
        }
    };
    let report = parsed.map_err(|error| match error {
        CliError::BadResult { source, .. } => JobError::BadResult(source.to_string()),
        other => JobError::BadResult(other.to_string()),
    });
    (report, cancelled)
}

/// Whether the persistent VM's state file says it is running with a live QEMU, read without
/// starting a process: used only to choose which limit a run waits on, while qnx-mac's own lock
/// decides where it really runs.
pub fn persistent_vm_running(qnx_mac_home: &std::path::Path) -> bool {
    persistent_vm_pid(qnx_mac_home).is_some_and(process_alive)
}

/// The persistent VM's QEMU, if its state file says it is running.
pub fn persistent_vm_pid(qnx_mac_home: &std::path::Path) -> Option<rustix::process::Pid> {
    let state = std::fs::read_to_string(qnx_mac_home.join("vm/persistent/state")).ok()?;
    let value = |key: &str| {
        state
            .lines()
            .find_map(|line| line.strip_prefix(key)?.strip_prefix('='))
    };
    if value("state") != Some("running") {
        return None;
    }
    value("pid")
        .and_then(|pid| pid.parse::<i32>().ok())
        .and_then(rustix::process::Pid::from_raw)
}

/// Whether a process exists, asked with signal 0.
pub fn process_alive(pid: rustix::process::Pid) -> bool {
    rustix::process::test_kill_process(pid) != Err(rustix::io::Errno::SRCH)
}

/// `$QNX_MAC_HOME`, or `~/.qnx-mac`, as qnx-mac's config.sh has it.
pub fn qnx_mac_home() -> Option<PathBuf> {
    std::env::var_os("QNX_MAC_HOME")
        .filter(|home| !home.is_empty())
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".qnx-mac")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Debug, Clone, Copy)]
    struct Done(Option<Instant>);

    impl Finish for Done {
        fn finished_at(&self) -> Option<Instant> {
            self.0
        }
    }

    fn entry(n: u32, started: Instant, finished: Option<Instant>) -> Entry<Done> {
        Entry {
            id: JobId::from_bits(n),
            kind: JobKind::Run,
            program: None,
            started,
            slot: Slot::None,
            output_limit: 0,
            handle: Done(finished),
        }
    }

    #[test]
    fn ended_jobs_expire_and_running_ones_stay() {
        let start = Instant::now();
        let mut table = Table::default();
        table.insert(entry(1, start, Some(start)));
        table.insert(entry(2, start, None));
        table.prune(start + limits::JOB_RETENTION.saturating_sub(Duration::from_secs(1)));
        assert!(table.get(JobId::from_bits(1)).is_ok());
        table.prune(start + limits::JOB_RETENTION);
        assert_eq!(
            table.get(JobId::from_bits(1)).err(),
            Some(LookupError::Forgotten(
                JobId::from_bits(1),
                Forgotten::Expired
            ))
        );
        table.prune(start + limits::JOB_RETENTION * 10);
        assert!(
            table.get(JobId::from_bits(2)).is_ok(),
            "a running job is never forgotten"
        );
        assert_eq!(
            table.get(JobId::from_bits(99)).err(),
            Some(LookupError::Unknown(JobId::from_bits(99)))
        );
        assert!(
            table.contains(JobId::from_bits(1)),
            "a forgotten id is not issued again"
        );
    }

    #[test]
    fn only_the_most_recent_ended_jobs_are_kept() {
        let start = Instant::now();
        let mut table = Table::default();
        let count = u32::try_from(limits::JOBS_KEPT).unwrap() + 3;
        for n in 0..count {
            let at = start + Duration::from_secs(u64::from(n));
            table.insert(entry(n, at, Some(at)));
        }
        table.insert(entry(1000, start, None));
        table.prune(start + Duration::from_secs(60));
        for n in 0..3 {
            assert_eq!(
                table.get(JobId::from_bits(n)).err(),
                Some(LookupError::Forgotten(
                    JobId::from_bits(n),
                    Forgotten::Displaced
                ))
            );
        }
        assert!(table.get(JobId::from_bits(3)).is_ok());
        assert!(table.get(JobId::from_bits(1000)).is_ok());
        assert_eq!(table.iter().count(), limits::JOBS_KEPT + 1);
    }

    #[test]
    fn the_state_file_says_whether_the_vm_runs() {
        let home = tempfile::tempdir().unwrap();
        assert!(!persistent_vm_running(home.path()));
        std::fs::create_dir_all(home.path().join("vm/persistent")).unwrap();
        let state = home.path().join("vm/persistent/state");
        std::fs::write(
            &state,
            format!("state=running\npid={}\nssh_port=1\n", std::process::id()),
        )
        .unwrap();
        assert!(persistent_vm_running(home.path()));
        std::fs::write(
            &state,
            format!("state=starting\npid={}\n", std::process::id()),
        )
        .unwrap();
        assert!(!persistent_vm_running(home.path()));
        std::fs::write(&state, "state=running\npid=999999\n").unwrap();
        assert!(!persistent_vm_running(home.path()), "a QEMU that is gone");
    }

    /// A stand-in for qnx-mac: sleeps for $1 seconds, then prints a run result; on SIGTERM it
    /// writes a marker and prints an interrupted result, as qnx-mac does.
    fn fake(dir: &std::path::Path) -> QnxMac {
        let script = dir.join("qnx-mac");
        std::fs::write(
            &script,
            format!(
                "#!/bin/sh\ntrap 'touch {marker}; printf \"%s\\n\" \"{{\\\"ok\\\":false,\\\"exit_code\\\":143,\\\"error\\\":\\\"interrupted by SIGTERM\\\"}}\"; exit 143' TERM\nn=0\nwhile [ $n -lt $1 ]; do sleep 0.1 & wait $!; n=$((n+1)); done\necho '{{\"ok\":true,\"exit_code\":0,\"signal\":null,\"vm\":\"persistent\",\"output\":\"hi\",\"stdout\":\"hi\",\"stderr\":\"\"}}'\n",
                marker = dir.join("got-term").display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&script, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        QnxMac::new(
            script,
            Arc::new(crate::process::Environment::from_process()),
        )
    }

    fn spec(qnx_mac: &QnxMac, tenths: u32) -> JobSpec {
        JobSpec {
            kind: JobKind::Run,
            spawn: qnx_mac.command([tenths.to_string()]),
            program: Some("prog".into()),
            slot: Slot::Persistent,
            activity: "running the program",
            output_limit: limits::RUN_OUTPUT_DEFAULT_BYTES,
        }
    }

    #[tokio::test]
    async fn a_job_longer_than_the_wait_is_running_then_finishes() {
        let dir = tempfile::tempdir().unwrap();
        let jobs = Jobs::new(fake(dir.path()), 4);
        let id = jobs.start(spec(jobs.qnx_mac(), 10)).unwrap();
        let view = jobs.wait(id, Duration::from_millis(200)).await.unwrap();
        assert_eq!(view.state, JobState::Running);
        assert_eq!(view.activity, Some("running the program"));
        let view = jobs.wait(id, Duration::from_secs(10)).await.unwrap();
        assert_eq!(view.state, JobState::Finished);
        let Some(Ok(JobReport::Run(run))) = view.outcome.as_ref().map(|o| o.report.clone()) else {
            panic!("{view:?}")
        };
        assert_eq!(run.stdout, "hi");
        assert!(!dir.path().join("got-term").exists());
    }

    #[tokio::test]
    async fn cancelling_sends_sigterm_and_keeps_qnx_mac_s_report() {
        let dir = tempfile::tempdir().unwrap();
        let jobs = Jobs::new(fake(dir.path()), 4);
        let id = jobs.start(spec(jobs.qnx_mac(), 300)).unwrap();
        tokio::time::sleep(Duration::from_millis(300)).await;
        let view = jobs.cancel(id).await.unwrap();
        assert_eq!(view.state, JobState::Cancelled);
        assert!(dir.path().join("got-term").exists(), "qnx-mac got SIGTERM");
        let Some(Ok(JobReport::Run(run))) = view.outcome.as_ref().map(|o| o.report.clone()) else {
            panic!("{view:?}")
        };
        assert_eq!(run.exit_code, 143);
        // Cancelling an ended job changes nothing.
        let again = jobs.cancel(id).await.unwrap();
        assert_eq!(again.state, JobState::Cancelled);
    }

    #[tokio::test]
    async fn a_job_whose_qnx_mac_dies_of_the_cancel_says_so() {
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("qnx-mac");
        // No trap: SIGTERM ends it before it prints anything, as it would bash before its traps.
        std::fs::write(&script, "#!/bin/sh\nexec sleep 30\n").unwrap();
        std::fs::set_permissions(&script, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
        let jobs = Jobs::new(
            QnxMac::new(
                script,
                Arc::new(crate::process::Environment::from_process()),
            ),
            4,
        );
        let id = jobs.start(spec(jobs.qnx_mac(), 1)).unwrap();
        tokio::time::sleep(Duration::from_millis(200)).await;
        let view = jobs.cancel(id).await.unwrap();
        assert_eq!(view.state, JobState::Cancelled);
        let report = view.outcome.as_ref().map(|outcome| outcome.report.clone());
        assert_eq!(
            report,
            Some(Err(JobError::CancelledWithoutResult { status: None }))
        );
    }

    #[tokio::test]
    async fn the_run_limit_refuses_and_frees_its_slot() {
        let dir = tempfile::tempdir().unwrap();
        let jobs = Jobs::new(fake(dir.path()), 1);
        let first = jobs.start(spec(jobs.qnx_mac(), 2)).unwrap();
        assert_eq!(
            jobs.start(spec(jobs.qnx_mac(), 2)).err(),
            Some(StartError::RunsBusy(1))
        );
        jobs.wait(first, Duration::from_secs(10)).await.unwrap();
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(jobs.start(spec(jobs.qnx_mac(), 1)).is_ok());
    }

    #[tokio::test]
    async fn shutdown_cancels_running_jobs() {
        let dir = tempfile::tempdir().unwrap();
        let jobs = Jobs::new(fake(dir.path()), 4);
        jobs.start(spec(jobs.qnx_mac(), 300)).unwrap();
        tokio::time::sleep(Duration::from_millis(300)).await;
        let left = jobs
            .shutdown(tokio::time::Instant::now() + Duration::from_secs(10))
            .await;
        assert_eq!(left, 0);
        assert!(dir.path().join("got-term").exists());
        assert_eq!(
            jobs.start(spec(jobs.qnx_mac(), 1)).err(),
            Some(StartError::ShuttingDown)
        );
    }
}
