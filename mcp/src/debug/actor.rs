//! The tokio task that owns one session's `qnx-mac debug --interpreter mi2` child and drives its
//! [`Machine`]: it reads GDB's output line by line into the MI parser, keeps qnx-mac's standard
//! error, takes requests from tools, ticks the machine at its deadlines, and carries out the
//! actions it returns. Tools never touch the child; they send the actor a message and await the
//! reply, so a dropped tool call leaves nothing half-written (docs/rust-style.md, rule 22).

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Instant;

use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::sync::{mpsc, oneshot, watch};

use super::machine::{
    Action, ChildStatus, EndReason, Machine, Outcome, Refusal, Request, RequestId, Snapshot,
};
use super::mi::{LineReader, Record, StreamKind, parse_line};
use crate::limits;
use crate::process::{Child, Signal, Tail};
use crate::truncate::head_and_tail;

/// A message to the actor.
#[derive(Debug)]
pub enum Message {
    /// A request, and where to send its reply.
    Request(Request, oneshot::Sender<Result<Outcome, Refusal>>),
    /// A tool looked at the session: the idle timer starts again.
    Touch,
}

/// What the program wrote, between replies.
#[derive(Debug, Default)]
pub struct ProgramOutput {
    bytes: VecDeque<u8>,
    dropped: usize,
}

impl ProgramOutput {
    /// Adds text, dropping the oldest beyond [`limits::DEBUG_OUTPUT_RING_BYTES`].
    pub fn push(&mut self, text: &str) {
        self.bytes.extend(text.as_bytes());
        let excess = self
            .bytes
            .len()
            .saturating_sub(limits::DEBUG_OUTPUT_RING_BYTES);
        self.bytes.drain(..excess);
        self.dropped = self.dropped.saturating_add(excess);
    }

    /// Takes what was written since the last take, cut to `max` bytes, and the bytes left out.
    pub fn take(&mut self, max: usize) -> (String, u64) {
        let bytes: Vec<u8> = self.bytes.drain(..).collect();
        let cut = head_and_tail(&String::from_utf8_lossy(&bytes), max);
        let omitted = cut
            .omitted_bytes
            .saturating_add(std::mem::take(&mut self.dropped));
        (cut.text, u64::try_from(omitted).unwrap_or(u64::MAX))
    }
}

/// Shared between the actor and the tools that read the program's output.
pub type SharedOutput = Arc<Mutex<ProgramOutput>>;

/// Locks the output; nothing a panicking holder leaves halfway matters to it.
pub fn lock(output: &SharedOutput) -> std::sync::MutexGuard<'_, ProgramOutput> {
    output.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The actor's channels.
#[derive(Debug)]
pub struct Wiring {
    /// Requests from tools.
    pub messages: mpsc::Receiver<Message>,
    /// The state, published after every change.
    pub snapshot: watch::Sender<Snapshot>,
    /// The program's output.
    pub output: SharedOutput,
    /// The persistent VM's QEMU when the session started: once it is gone, GDB has lost the
    /// program, though it may not say so until it is asked something.
    pub vm: Option<rustix::process::Pid>,
}

/// Runs a session until its child has exited and the machine has ended.
pub async fn run(mut child: Child, mut machine: Machine, mut wiring: Wiring) {
    let pid = child.pid();
    let mut stdin = child.stdin.take();
    let mut stdout = child.stdout.take();
    let mut stderr = child.stderr.take();
    let mut lines = LineReader::new();
    let mut tail = Tail::new(limits::STDERR_TAIL_BYTES);
    let mut pending: HashMap<RequestId, oneshot::Sender<Result<Outcome, Refusal>>> = HashMap::new();
    let mut next_id = 1_u64;
    let mut exited: Option<ChildStatus> = None;
    let mut out_buffer = vec![0_u8; 64 * 1024];
    let mut err_buffer = vec![0_u8; 16 * 1024];
    let mut messages_open = true;
    // Once qnx-mac has exited, how long its output may stay open (a helper that outlived it).
    let mut exit_grace: Option<tokio::time::Instant> = None;
    let mut vm_watch = tokio::time::interval(limits::VM_WATCH_INTERVAL);
    vm_watch.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        let now = Instant::now();
        let deadline = machine.next_deadline().map(tokio::time::Instant::from_std);
        let mut actions = Vec::new();
        tokio::select! {
            message = wiring.messages.recv(), if messages_open => match message {
                Some(Message::Request(request, reply)) => {
                    let id = RequestId::new(next_id);
                    next_id += 1;
                    pending.insert(id, reply);
                    actions = machine.submit(id, request, now);
                }
                Some(Message::Touch) => machine.touch(now),
                None => {
                    // Every handle is gone: the server is going away without a shutdown.
                    messages_open = false;
                    actions = machine.submit(RequestId::new(0), Request::Stop(EndReason::ServerShutdown), now);
                }
            },
            read = read_some(&mut stdout, &mut out_buffer), if stdout.is_some() => {
                if let Some(n) = read {
                    lines.push(out_buffer.get(..n).unwrap_or_default());
                    actions = feed_lines(&mut lines, &mut machine, &wiring.output, now);
                } else {
                    stdout = None;
                    if let Some(rest) = lines.finish() {
                        actions = feed(&rest, &mut machine, &wiring.output, now);
                    }
                    actions.extend(machine.on_output_closed(now));
                    if let Some(status) = exited {
                        actions.extend(machine.on_exit(status, tail.last_lines(20), now));
                    }
                }
            },
            read = read_some(&mut stderr, &mut err_buffer), if stderr.is_some() => {
                if let Some(n) = read {
                    let bytes = err_buffer.get(..n).unwrap_or_default();
                    tracing::debug!(pid, stderr = %String::from_utf8_lossy(bytes).trim_end(), "qnx-mac debug");
                    tail.push(bytes);
                } else {
                    stderr = None;
                }
            },
            status = child.wait(), if exited.is_none() => {
                let status = status.unwrap_or_default();
                tracing::info!(pid, code = ?status.code, signal = ?status.signal, "qnx-mac debug exited");
                exited = Some(status);
                // GDB's last records are read first; the machine hears of the exit once standard
                // output closes, or now if it already has.
                if stdout.is_none() {
                    actions = machine.on_exit(status, tail.last_lines(20), now);
                } else {
                    exit_grace = Some(tokio::time::Instant::now() + std::time::Duration::from_secs(2));
                }
            },
            () = sleep_until(exit_grace), if exit_grace.is_some() && stdout.is_some() => {
                tracing::warn!(pid, "qnx-mac debug exited but its output stayed open");
                stdout = None;
                actions = machine.on_output_closed(now);
                if let Some(status) = exited {
                    actions.extend(machine.on_exit(status, tail.last_lines(20), now));
                }
            },
            () = sleep_until(deadline), if deadline.is_some() => actions = machine.on_tick(now),
            _ = vm_watch.tick(), if wiring.vm.is_some() && !machine.is_ended() => {
                if let Some(vm) = wiring.vm.filter(|vm| !crate::jobs::process_alive(*vm)) {
                    tracing::warn!(pid, qemu = vm.as_raw_nonzero().get(), "the persistent VM's QEMU is gone");
                    wiring.vm = None;
                    actions = machine.on_vm_gone(now);
                }
            },
        }
        // The state goes out before the replies, so that a tool that gets "resumed" never reads
        // the state from before.
        let snapshot = machine.snapshot();
        wiring.snapshot.send_if_modified(|current| {
            if *current == snapshot {
                false
            } else {
                *current = snapshot;
                true
            }
        });
        for action in actions {
            match action {
                Action::Write(line) => {
                    tracing::debug!(pid, command = %line.trim_end(), "to GDB");
                    if let Some(input) = &mut stdin {
                        let written = tokio::time::timeout(
                            limits::STOP_COMMAND_WAIT,
                            input.write_all(line.as_bytes()),
                        )
                        .await;
                        if !matches!(written, Ok(Ok(()))) {
                            tracing::warn!(pid, "GDB's input couldn't be written");
                        }
                    }
                }
                Action::Reply(id, result) => {
                    if let Some(reply) = pending.remove(&id) {
                        // A tool call that was cancelled has dropped its receiver; that is fine.
                        let _delivered = reply.send(result).is_ok();
                    }
                }
                Action::CloseInput => stdin = None,
                Action::Terminate => child.signal(Signal::Terminate),
                Action::Kill => child.signal(Signal::Kill),
            }
        }
        if machine.is_ended() && exited.is_some() {
            break;
        }
    }
    for (_, reply) in pending.drain() {
        let _delivered = reply.send(Err(Refusal::Stopping)).is_ok();
    }
    tracing::info!(pid, "debug session ended");
}

async fn read_some(
    stream: &mut Option<impl tokio::io::AsyncRead + Unpin>,
    buffer: &mut [u8],
) -> Option<usize> {
    let stream = stream.as_mut()?;
    match stream.read(buffer).await {
        Ok(0) | Err(_) => None,
        Ok(n) => Some(n),
    }
}

async fn sleep_until(deadline: Option<tokio::time::Instant>) {
    match deadline {
        Some(deadline) => tokio::time::sleep_until(deadline).await,
        None => std::future::pending().await,
    }
}

fn feed_lines(
    lines: &mut LineReader,
    machine: &mut Machine,
    output: &SharedOutput,
    now: Instant,
) -> Vec<Action> {
    let mut actions = Vec::new();
    while let Some(line) = lines.next_line() {
        match line {
            Ok(line) => actions.extend(feed(&line, machine, output, now)),
            Err(error) => {
                tracing::error!(%error, "the session can't go on");
                actions.extend(machine.on_protocol_error(now));
                return actions;
            }
        }
    }
    actions
}

fn feed(line: &[u8], machine: &mut Machine, output: &SharedOutput, now: Instant) -> Vec<Action> {
    match parse_line(line) {
        Ok(Record::Stream {
            kind: StreamKind::Target,
            text,
        }) => {
            lock(output).push(&text);
            Vec::new()
        }
        Ok(Record::Unknown(bytes)) => {
            tracing::warn!(line = %String::from_utf8_lossy(&bytes), "a line from qnx-mac debug that isn't GDB/MI");
            Vec::new()
        }
        Ok(record) => machine.on_record(&record, now),
        Err(error) => {
            tracing::warn!(%error, line = %String::from_utf8_lossy(line), "a GDB/MI line that couldn't be read");
            Vec::new()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn program_output_is_taken_once_and_cut() {
        let mut output = ProgramOutput::default();
        output.push("hello\n");
        assert_eq!(output.take(100), ("hello\n".into(), 0));
        assert_eq!(output.take(100), (String::new(), 0));
        output.push(&"x\n".repeat(limits::DEBUG_OUTPUT_RING_BYTES));
        let (text, omitted) = output.take(1000);
        assert!(text.len() < 1100);
        assert_eq!(
            usize::try_from(omitted).unwrap() + text.lines().filter(|l| *l == "x").count() * 2,
            limits::DEBUG_OUTPUT_RING_BYTES * 2
        );
    }
}
