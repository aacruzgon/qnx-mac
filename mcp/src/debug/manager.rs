//! The debug sessions of this server: ids, the session limit, records of ended sessions, and the
//! way tools reach a session's actor.

use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use schemars::JsonSchema;
use serde::Serialize;
use tokio::sync::{mpsc, oneshot, watch};

use super::actor::{self, Message, SharedOutput, Wiring};
use super::machine::{EndReason, Machine, Mode, Outcome, Phase, Refusal, Request, Snapshot};
use crate::cli::QnxMac;
use crate::ids::SessionId;
use crate::limits;
use crate::process::Input;

/// How a session was started, as the tools report it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum ModeName {
    /// The server started the program.
    Launch,
    /// GDB attached to a running process.
    Attach,
    /// GDB examines a core file.
    Core,
}

/// What a session debugs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionInfo {
    /// How it was started.
    pub mode: ModeName,
    /// The program, on the Mac.
    pub program: String,
    /// The process attached to.
    pub pid: Option<u32>,
}

/// A session to start.
#[derive(Debug, Clone)]
pub struct StartSpec {
    /// The machine's mode, with its breakpoints.
    pub mode: Mode,
    /// What it debugs.
    pub info: SessionInfo,
    /// qnx-mac debug's arguments after `--interpreter mi2`.
    pub args: Vec<String>,
}

/// Why a session wasn't started, or isn't there.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum SessionError {
    /// The limit of sessions at once.
    #[error("{0} debug sessions are already open, the most this server allows")]
    Limit(usize),
    /// Another session of this server is attached to the process.
    #[error("process {pid} is already being debugged by session {session}")]
    AlreadyAttached {
        /// The process.
        pid: u32,
        /// The session attached to it.
        session: SessionId,
    },
    /// qnx-mac couldn't be started.
    #[error("qnx-mac debug couldn't be started: {0}")]
    Start(String),
    /// Not a session of this server.
    #[error("there is no debug session {0} in this server")]
    Unknown(SessionId),
    /// The server is shutting down.
    #[error("the server is shutting down")]
    ShuttingDown,
}

/// A live session, as tools reach it.
#[derive(Debug, Clone)]
pub struct Handle {
    messages: mpsc::Sender<Message>,
    snapshot: watch::Receiver<Snapshot>,
    output: SharedOutput,
    started: Instant,
}

impl Handle {
    /// The state now.
    pub fn snapshot(&self) -> Snapshot {
        self.snapshot.borrow().clone()
    }

    /// Takes the program's output since the last take, cut to the per-reply limit.
    pub fn take_output(&self) -> (String, u64) {
        actor::lock(&self.output).take(limits::DEBUG_OUTPUT_PER_REPLY_BYTES)
    }

    /// How long ago the session started.
    pub fn elapsed(&self) -> Duration {
        self.started.elapsed()
    }

    /// Sends a request and waits for its reply. If the call is dropped, the request still runs and
    /// its reply is dropped when it comes.
    /// Inside a tool call, the wait ends before the call's deadline with
    /// [`Refusal::StillWorking`], and the request goes on ([`crate::deadline`]).
    pub async fn request(&self, request: Request) -> Result<Outcome, Refusal> {
        let asked = async {
            let (reply, answer) = oneshot::channel();
            if self
                .messages
                .send(Message::Request(request, reply))
                .await
                .is_err()
            {
                return Err(self.ended_refusal());
            }
            answer.await.unwrap_or_else(|_| Err(self.ended_refusal()))
        };
        match crate::deadline::reply_by() {
            Some(at) => tokio::time::timeout_at(at, asked)
                .await
                .unwrap_or(Err(Refusal::StillWorking)),
            None => asked.await,
        }
    }

    fn ended_refusal(&self) -> Refusal {
        match self.snapshot().ended {
            Some(ended) => Refusal::Ended(Box::new(ended)),
            None => Refusal::Stopping,
        }
    }

    /// Restarts the idle timer.
    pub fn touch(&self) {
        // A full queue or a finished actor: the touch doesn't matter then.
        let _sent = self.messages.try_send(Message::Touch).is_ok();
    }

    /// Asks the session to stop without waiting for it (for a dropped start).
    pub fn stop_in_background(&self, reason: EndReason) {
        let (reply, _answer) = oneshot::channel();
        let _sent = self
            .messages
            .try_send(Message::Request(Request::Stop(reason), reply))
            .is_ok();
    }

    /// Waits until `done` holds for the state, or `budget` passes, and returns the state.
    pub async fn wait_until(&self, budget: Duration, done: impl Fn(&Snapshot) -> bool) -> Snapshot {
        let mut receiver = self.snapshot.clone();
        let reached = tokio::time::timeout(
            budget,
            receiver.wait_for(|snapshot| done(snapshot) || snapshot.phase == Phase::Ended),
        )
        .await;
        match reached {
            Ok(Ok(snapshot)) => snapshot.clone(),
            _ => self.snapshot(),
        }
    }
}

#[derive(Debug)]
struct Entry {
    id: SessionId,
    info: SessionInfo,
    handle: Handle,
    task: Option<tokio::task::JoinHandle<()>>,
    last_used: Instant,
    ended_at: Option<Instant>,
}

/// A session, as `qnx_status` lists it.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct SessionSummary {
    /// Its id, for the `qnx_debug`_ tools.
    pub session: SessionId,
    /// `starting`, `stopped`, `running`, `exited` or `ended`.
    pub state: Phase,
    /// `launch`, `attach` or `core`.
    pub mode: ModeName,
    /// The program.
    pub program: String,
    /// The process attached to.
    pub pid: Option<u32>,
    /// How long since a tool last used it; it is stopped after the server's idle timeout.
    pub idle_seconds: f64,
}

/// The sessions of this server.
#[derive(Debug)]
pub struct Sessions {
    qnx_mac: QnxMac,
    qnx_mac_home: Option<PathBuf>,
    max: usize,
    idle_timeout: Duration,
    entries: Mutex<Vec<Entry>>,
    issued: Mutex<VecDeque<SessionId>>,
    closed: std::sync::atomic::AtomicBool,
}

impl Sessions {
    /// No sessions yet; at most `max` at once, each stopped after `idle_timeout` unused.
    pub fn new(
        qnx_mac: QnxMac,
        qnx_mac_home: Option<PathBuf>,
        max: usize,
        idle_timeout: Duration,
    ) -> Self {
        Self {
            qnx_mac,
            qnx_mac_home,
            max,
            idle_timeout,
            entries: Mutex::new(Vec::new()),
            issued: Mutex::new(VecDeque::new()),
            closed: std::sync::atomic::AtomicBool::new(false),
        }
    }

    fn entries(&self) -> std::sync::MutexGuard<'_, Vec<Entry>> {
        // The table holds no invariant a panicking holder could break halfway.
        self.entries.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Forgets ended sessions kept longer than [`limits::SESSION_RETENTION`], and records when
    /// sessions ended.
    fn prune(entries: &mut Vec<Entry>, now: Instant) {
        for entry in entries.iter_mut() {
            if entry.ended_at.is_none() && entry.handle.snapshot().phase == Phase::Ended {
                entry.ended_at = Some(now);
            }
        }
        entries.retain(|entry| {
            entry
                .ended_at
                .is_none_or(|at| now.saturating_duration_since(at) < limits::SESSION_RETENTION)
        });
    }

    /// Starts a session.
    pub fn start(&self, spec: StartSpec) -> Result<(SessionId, Handle), SessionError> {
        if self.closed.load(std::sync::atomic::Ordering::SeqCst) {
            return Err(SessionError::ShuttingDown);
        }
        let mut entries = self.entries();
        let now = Instant::now();
        Self::prune(&mut entries, now);
        let live = entries
            .iter()
            .filter(|entry| entry.ended_at.is_none())
            .count();
        if live >= self.max {
            return Err(SessionError::Limit(self.max));
        }
        // QNX lets one debugger at a time attach; a second gets only "Failed to attach".
        if spec.info.mode == ModeName::Attach
            && let Some(pid) = spec.info.pid
            && let Some(holder) = entries.iter().find(|entry| {
                entry.ended_at.is_none()
                    && entry.info.mode == ModeName::Attach
                    && entry.info.pid == Some(pid)
            })
        {
            return Err(SessionError::AlreadyAttached {
                pid,
                session: holder.id,
            });
        }
        let id = {
            let mut issued = self.issued.lock().unwrap_or_else(PoisonError::into_inner);
            issue(&mut issued)
        };
        let spawn = self
            .qnx_mac
            .command(["debug", "--interpreter", "mi2"])
            .args(&spec.args)
            .input(Input::Piped);
        tracing::info!(session = %id, command = %spawn.describe(), "starting a debug session");
        let child = spawn
            .start(self.qnx_mac.environment())
            .map_err(|error| SessionError::Start(error.to_string()))?;
        let machine = Machine::new(spec.mode, now, self.idle_timeout);
        let (messages, receiver) = mpsc::channel(limits::SESSION_QUEUE * 2 + 4);
        let (snapshot_sender, snapshot) = watch::channel(machine.snapshot());
        let output = SharedOutput::default();
        let wiring = Wiring {
            messages: receiver,
            snapshot: snapshot_sender,
            output: Arc::clone(&output),
            vm: self
                .qnx_mac_home
                .as_deref()
                .and_then(crate::jobs::persistent_vm_pid),
        };
        let task = tokio::spawn(actor::run(child, machine, wiring));
        let handle = Handle {
            messages,
            snapshot,
            output,
            started: now,
        };
        entries.push(Entry {
            id,
            info: spec.info,
            handle: handle.clone(),
            task: Some(task),
            last_used: now,
            ended_at: None,
        });
        Ok((id, handle))
    }

    /// A session's handle, marking it used.
    pub fn get(&self, id: SessionId) -> Result<Handle, SessionError> {
        let mut entries = self.entries();
        Self::prune(&mut entries, Instant::now());
        let entry = entries
            .iter_mut()
            .find(|entry| entry.id == id)
            .ok_or(SessionError::Unknown(id))?;
        entry.last_used = Instant::now();
        Ok(entry.handle.clone())
    }

    /// The sessions kept, for `qnx_status`.
    pub fn list(&self) -> Vec<SessionSummary> {
        let mut entries = self.entries();
        let now = Instant::now();
        Self::prune(&mut entries, now);
        entries
            .iter()
            .map(|entry| SessionSummary {
                session: entry.id,
                state: entry.handle.snapshot().phase,
                mode: entry.info.mode,
                program: entry.info.program.clone(),
                pid: entry.info.pid,
                idle_seconds: crate::tools::round_seconds(
                    now.saturating_duration_since(entry.last_used).as_secs_f64(),
                ),
            })
            .collect()
    }

    fn live(&self) -> Vec<(SessionId, Handle)> {
        let mut entries = self.entries();
        Self::prune(&mut entries, Instant::now());
        entries
            .iter()
            .filter(|entry| entry.ended_at.is_none())
            .map(|entry| (entry.id, entry.handle.clone()))
            .collect()
    }

    /// Stops every live session for `reason`, all at once, and waits for them, returning their ids.
    pub async fn stop_all(&self, reason: EndReason) -> Vec<SessionId> {
        let live = self.live();
        let mut answers = Vec::with_capacity(live.len());
        for (_, handle) in &live {
            let (reply, answer) = oneshot::channel();
            if handle
                .messages
                .send(Message::Request(Request::Stop(reason), reply))
                .await
                .is_ok()
            {
                answers.push(answer);
            }
        }
        let deadline =
            tokio::time::Instant::now() + limits::SESSION_STOP_BUDGET + Duration::from_secs(5);
        for answer in answers {
            let _stopped = tokio::time::timeout_at(deadline, answer).await.is_ok();
        }
        live.into_iter().map(|(id, _)| id).collect()
    }

    /// Stops every session and waits for their actors until `deadline`. Returns how many children
    /// were still running then.
    pub async fn shutdown(&self, deadline: tokio::time::Instant) -> usize {
        self.closed.store(true, std::sync::atomic::Ordering::SeqCst);
        for (_, handle) in self.live() {
            handle.stop_in_background(EndReason::ServerShutdown);
        }
        let tasks: Vec<_> = self
            .entries()
            .iter_mut()
            .filter_map(|entry| entry.task.take())
            .collect();
        let mut left = 0;
        for task in tasks {
            let abort = task.abort_handle();
            if tokio::time::timeout_at(deadline, task).await.is_err() {
                // The actor's child gets SIGTERM from its owner's drop when the actor is aborted.
                abort.abort();
                left += 1;
            }
        }
        left
    }

    /// The program path of a session, for messages.
    pub fn program(&self, id: SessionId) -> Option<PathBuf> {
        self.entries()
            .iter()
            .find(|entry| entry.id == id)
            .map(|entry| PathBuf::from(&entry.info.program))
    }
}

/// A session id not issued before, as far as `issued` remembers. Ids aren't reused while a
/// session or its record may still be asked about; the oldest are forgotten, long after their
/// sessions were.
fn issue(issued: &mut VecDeque<SessionId>) -> SessionId {
    let mut id = SessionId::random();
    while issued.contains(&id) {
        id = SessionId::random();
    }
    if issued.len() >= limits::SESSION_IDS_KEPT {
        issued.pop_front();
    }
    issued.push_back(id);
    id
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn issued_ids_are_new_and_their_list_is_bounded() {
        let mut issued = VecDeque::new();
        let first = issue(&mut issued);
        for _ in 0..limits::SESSION_IDS_KEPT * 2 {
            let id = issue(&mut issued);
            assert_eq!(issued.iter().filter(|kept| **kept == id).count(), 1);
        }
        assert_eq!(issued.len(), limits::SESSION_IDS_KEPT);
        assert!(!issued.contains(&first), "the oldest is forgotten");
    }
}
