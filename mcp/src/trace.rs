//! `qnx-mac trace --json`'s result, and reading the trace file it writes (for `qnx_trace_query`).
//!
//! The trace file is the Chrome Trace Event Format that `libexec/qnx-mac/trace-json.pl` writes: one
//! event per line between a first line that opens `traceEvents` and a last line with `otherData`
//! (`"source": "qnx-mac trace"`). The query reads it a line at a time, so a trace of hundreds of
//! megabytes takes little memory, and keeps only the slices it returns.

use std::cmp::Ordering;
use std::collections::{BTreeMap, BinaryHeap, HashMap};
use std::io::{BufRead, Read};
use std::path::Path;

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::cli::RunReport;

/// `qnx-mac trace --json`: `run --json`'s fields, and the trace.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct TraceReport {
    /// The run's fields, as `qnx-mac run --json` gives them.
    #[serde(flatten)]
    pub run: RunReport,
    /// The trace, or null when none could be made (refused, interrupted).
    #[serde(default)]
    pub trace: Option<TraceSummary>,
}

/// What a trace holds, as `qnx-mac trace --json` summarises it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct TraceSummary {
    /// The trace file (JSON for ui.perfetto.dev and `qnx_trace_query`); null when the program ran but
    /// the trace couldn't be made (`error` says why).
    #[serde(default)]
    pub path: Option<String>,
    /// The raw `.kev` file kept on the Mac, if any (asked for, or left when decoding failed).
    #[serde(default)]
    pub kev_path: Option<String>,
    /// Kernel events in the trace.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub events: Option<u64>,
    /// The trace's length, in QNX's emulated clock.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seconds: Option<f64>,
    /// QNX's CPUs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cpus: Option<u32>,
    /// The trace clock's rate.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cycles_per_second: Option<u64>,
    /// The `.kev` file's size.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes_kev: Option<u64>,
    /// Whether the recording was cut: it stopped before the program ended, or a ring trace lost the
    /// program's start.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub truncated: Option<bool>,
    /// Why it was cut, if it was: `max_mb` (the file reached it), `seconds` (they ran out; the end
    /// is missing, in a ring too), `memory` (QNX's `/dev/shmem` filled up first), `tracelogger` (it
    /// failed: `tracelogger_error`), or `ring` (the ring lost the program's start).
    #[serde(default)]
    pub truncated_by: Option<String>,
    /// tracelogger's own error, when it failed during the run.
    #[serde(default)]
    pub tracelogger_error: Option<String>,
    /// `wide` (priorities and every kernel call argument) or `fast`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    /// Whether kernel calls were recorded.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kernel_calls: Option<bool>,
    /// Whether interrupts were recorded.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interrupts: Option<bool>,
    /// Always `emulated`: QEMU emulates the CPU, so durations aren't real-time ones.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timing: Option<String>,
    /// Lines of traceprinter's output the converter didn't understand and left out.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unparsed_lines: Option<u64>,
    /// The traced program's process; null for a trace of the whole system.
    #[serde(default)]
    pub process: Option<TraceProcess>,
    /// For a trace of the whole system: the ten busiest processes, by time running.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub processes: Option<Vec<TraceProcess>>,
    /// The first 200 user events (`trace_logf`, `trace_logi`), in order.
    #[serde(default)]
    pub user_events: Vec<TraceUserEvent>,
    /// User events after the first 200.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user_events_omitted: Option<u64>,
    /// The trace file's size.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes_json: Option<u64>,
    /// Set when the trace file is larger than about 500 MB: Perfetto may be slow to open it, or fail.
    #[serde(default)]
    pub warning: Option<String>,
    /// What went wrong when the program ran but its trace couldn't be made.
    #[serde(default)]
    pub error: Option<String>,
}

/// A process in a trace.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct TraceProcess {
    /// Its process id on QNX.
    pub pid: u64,
    /// Its program's name.
    pub name: Option<String>,
    /// Its threads, by thread id (with a whole-system trace, those that ran).
    pub threads: Vec<TraceThread>,
    /// Messages its threads sent (`MsgSend`, including the C library's to QNX's servers).
    pub messages_sent: u64,
    /// Pulses its threads received.
    pub pulses_received: u64,
    /// Its threads' time running, for a whole-system trace.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub running_seconds: Option<f64>,
}

/// A thread in a trace.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct TraceThread {
    /// Its thread id.
    pub tid: u64,
    /// Its name (`pthread_setname_np`), if it has one.
    pub name: Option<String>,
    /// The priorities it ran or waited at, inherited ones included, and its creator's, at which it
    /// starts until it sets its own (empty in fast mode).
    pub priorities: Vec<i64>,
    /// Seconds in each state: `RUNNING`, `READY` (could run, but the CPUs were taken), `MUTEX`,
    /// `SEND`, `REPLY`, `RECEIVE`, `NANOSLEEP`, `CONDVAR`, `JOIN` and the others.
    pub seconds: BTreeMap<String, f64>,
    /// The longest single time in a state other than `RUNNING`.
    pub longest_blocked: Option<TraceBlocked>,
}

/// A thread's longest wait.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct TraceBlocked {
    /// The state.
    pub state: String,
    /// How long, in the emulated clock.
    pub seconds: f64,
}

/// A user event (`trace_logf`, `trace_logi`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct TraceUserEvent {
    /// When, from the trace's start.
    pub seconds: f64,
    /// The process that logged it.
    pub pid: u64,
    /// The thread that logged it.
    pub tid: u64,
    /// Its code (0 to 1023).
    pub code: Option<u64>,
    /// Its string, when it holds one.
    pub text: Option<String>,
    /// Its words as numbers (`trace_logi`'s two values).
    #[serde(default)]
    pub values: Vec<u64>,
}

// ---------------------------------------------------------------------------------------- query

/// What `qnx_trace_query` returns of a slice: a thread state, a CPU's running thread, or an instant
/// (a message, a pulse, a user event, an interrupt, a kernel call).
#[derive(Debug, Clone, PartialEq, Serialize, JsonSchema)]
pub struct TraceSlice {
    /// `state` (a thread state), `cpu` (which thread a CPU ran), `ipc` (messages, pulses, signals),
    /// `user` (user events), `interrupt` or `kernel` (kernel calls).
    pub kind: String,
    /// The process (0 for a CPU's track).
    pub pid: u64,
    /// The thread's id on QNX (for a CPU's track, the CPU's number plus one).
    pub tid: u64,
    /// The track's id in the trace file: the thread id, except for a later thread that QNX gave an
    /// id an earlier one had, which has a track of its own.
    pub track: u64,
    /// The thread's or CPU's name, as the trace shows it.
    pub thread: Option<String>,
    /// What happened: `MUTEX 30`, `send`, `user 2: low: releasing the mutex`, `MSG_SENDV`, ...
    pub name: String,
    /// When it started, from the trace's start, in seconds of the emulated clock.
    pub start_seconds: f64,
    /// How long it lasted; null for an instant.
    pub seconds: Option<f64>,
    /// Its details: a state's CPU and priority, a message's rcvid, a kernel call's arguments.
    pub args: serde_json::Value,
}

/// What `qnx_trace_query` looks for.
#[derive(Debug, Clone, Default)]
pub struct TraceQuery {
    /// Only this process.
    pub pid: Option<u64>,
    /// Only this thread.
    pub tid: Option<u64>,
    /// Only slices that overlap the time from here.
    pub from_seconds: Option<f64>,
    /// ... to here.
    pub to_seconds: Option<f64>,
    /// Only these kinds (empty: all).
    pub kinds: Vec<String>,
    /// At most this many slices, the earliest.
    pub max_slices: usize,
}

/// The slices a query found, the earliest first.
#[derive(Debug, Clone, PartialEq, Serialize, JsonSchema)]
pub struct TraceQueryResult {
    /// The slices, by start time.
    pub slices: Vec<TraceSlice>,
    /// Slices that matched after the ones returned: narrow the window to see them.
    pub omitted: u64,
    /// The trace's length.
    pub trace_seconds: Option<f64>,
    /// Always `emulated`: QEMU emulates the CPU, so the durations show order, not real time.
    pub timing: String,
}

/// Why a trace couldn't be read.
#[derive(Debug, thiserror::Error)]
pub enum TraceFileError {
    /// The file couldn't be read.
    #[error("couldn't read {path}: {source}")]
    Read {
        /// The file.
        path: String,
        /// Why.
        source: std::io::Error,
    },
    /// The file isn't one `qnx-mac trace` wrote.
    #[error("{path} isn't a trace written by qnx-mac trace (qnx_trace)")]
    NotATrace {
        /// The file.
        path: String,
    },
}

/// One event of the trace file, as the query needs it.
#[derive(Debug, Deserialize)]
struct Event {
    ph: String,
    #[serde(default)]
    pid: u64,
    #[serde(default)]
    tid: u64,
    #[serde(default)]
    ts: f64,
    #[serde(default)]
    dur: Option<f64>,
    #[serde(default)]
    name: String,
    #[serde(default)]
    cat: Option<String>,
    #[serde(default)]
    args: serde_json::Value,
}

/// A slice kept by the query, ordered by its start (the heap keeps the earliest).
#[derive(Debug)]
struct Kept {
    start: f64,
    order: u64,
    event: Event,
}

impl PartialEq for Kept {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}
impl Eq for Kept {}
impl PartialOrd for Kept {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for Kept {
    fn cmp(&self, other: &Self) -> Ordering {
        self.start
            .total_cmp(&other.start)
            .then(self.order.cmp(&other.order))
    }
}

/// The trace's first line, which `trace-json.pl` writes.
const FIRST_LINE: &str = r#"{"displayTimeUnit":"ms","traceEvents":["#;

/// The longest line the query reads: `trace-json.pl` writes one event per line, a few hundred bytes
/// each. A longer line means a file it didn't write, which isn't read any further, so that a large
/// file without newlines takes no more memory than this.
const MAX_LINE: u64 = 1 << 20;

/// Reads a line of at most `limit` bytes into `buffer`: `Ok(false)` at the end of the file,
/// `Ok(true)` for a line, and `NotATrace` for a longer one.
fn read_line<R: BufRead>(
    reader: &mut R,
    buffer: &mut Vec<u8>,
    limit: u64,
    shown: &str,
) -> Result<bool, TraceFileError> {
    buffer.clear();
    let read = reader
        .by_ref()
        .take(limit)
        .read_until(b'\n', buffer)
        .map_err(|source| TraceFileError::Read {
            path: shown.to_owned(),
            source,
        })?;
    if read == 0 {
        return Ok(false);
    }
    if buffer.last() != Some(&b'\n') && crate::convert::u64_of(read) >= limit {
        return Err(TraceFileError::NotATrace {
            path: shown.to_owned(),
        });
    }
    Ok(true)
}

/// The QNX thread id of an event's track: the track id unless its name says otherwise.
fn tid_of(threads: &HashMap<(u64, u64), ThreadName>, event: &Event) -> u64 {
    threads
        .get(&(event.pid, event.tid))
        .and_then(|thread| thread.tid)
        .unwrap_or(event.tid)
}

/// Microseconds (the format's unit) as seconds.
fn seconds_of(us: f64) -> f64 {
    (us / 1e6 * 1e6).round() / 1e6
}

/// A thread's name and its id on QNX, from the file's `thread_name` metadata, which comes before
/// the events.
struct ThreadName {
    name: String,
    tid: Option<u64>,
}

impl TraceQuery {
    /// Whether an event, of a thread whose id on QNX is `tid`, is one the query asks for.
    fn wants(&self, event: &Event, tid: u64, kind: &str) -> bool {
        if !self.kinds.is_empty() && !self.kinds.iter().any(|k| k == kind) {
            return false;
        }
        if self.pid.is_some_and(|pid| pid != event.pid) || self.tid.is_some_and(|t| t != tid) {
            return false;
        }
        let start = event.ts / 1e6;
        let end = start + event.dur.unwrap_or(0.0) / 1e6;
        if self.from_seconds.is_some_and(|from| end < from) {
            return false;
        }
        !self.to_seconds.is_some_and(|to| start > to)
    }

    /// Reads a trace file and returns what the query asks for.
    pub fn run(&self, path: &Path) -> Result<TraceQueryResult, TraceFileError> {
        let shown = path.display().to_string();
        let file = std::fs::File::open(path).map_err(|source| TraceFileError::Read {
            path: shown.clone(),
            source,
        })?;
        self.read(std::io::BufReader::new(file), &shown)
    }

    /// Reads a trace, a line at a time, each of at most [`MAX_LINE`] bytes.
    fn read<R: BufRead>(
        &self,
        mut reader: R,
        shown: &str,
    ) -> Result<TraceQueryResult, TraceFileError> {
        let not_a_trace = || TraceFileError::NotATrace {
            path: shown.to_owned(),
        };
        let mut buffer = Vec::new();
        // The first line is short: no more than it is read before the file is refused.
        let first_limit = crate::convert::u64_of(FIRST_LINE.len()) + 2;
        if !read_line(&mut reader, &mut buffer, first_limit, shown)?
            || String::from_utf8_lossy(&buffer).trim_end() != FIRST_LINE
        {
            return Err(not_a_trace());
        }
        let mut kept: BinaryHeap<Kept> = BinaryHeap::new();
        let mut omitted = 0_u64;
        let mut order = 0_u64;
        let mut threads: HashMap<(u64, u64), ThreadName> = HashMap::new();
        let mut other: Option<serde_json::Value> = None;
        while read_line(&mut reader, &mut buffer, MAX_LINE, shown)? {
            let line = String::from_utf8_lossy(&buffer);
            let text = line.trim_end().trim_end_matches(',');
            // The last line: otherData's object, then the file's closing brace.
            if let Some(rest) = text.strip_prefix(r#"],"otherData":"#) {
                other = rest
                    .strip_suffix('}')
                    .and_then(|inner| serde_json::from_str(inner).ok());
                continue;
            }
            let Ok(event) = serde_json::from_str::<Event>(text) else {
                continue;
            };
            match event.ph.as_str() {
                "M" => {
                    if event.name == "thread_name"
                        && let Some(name) = event.args.get("name").and_then(|n| n.as_str())
                    {
                        let tid = event.args.get("tid").and_then(serde_json::Value::as_u64);
                        threads.insert(
                            (event.pid, event.tid),
                            ThreadName {
                                name: name.to_owned(),
                                tid,
                            },
                        );
                    }
                }
                "X" | "i" => {
                    let kind = event.cat.clone().unwrap_or_default();
                    let tid = tid_of(&threads, &event);
                    if !self.wants(&event, tid, &kind) {
                        continue;
                    }
                    order += 1;
                    kept.push(Kept {
                        start: event.ts,
                        order,
                        event,
                    });
                    if kept.len() > self.max_slices {
                        kept.pop();
                        omitted += 1;
                    }
                }
                _ => {}
            }
        }
        let Some(other) =
            other.filter(|o| o.get("source").and_then(|s| s.as_str()) == Some("qnx-mac trace"))
        else {
            return Err(not_a_trace());
        };
        let mut slices: Vec<Kept> = kept.into_vec();
        slices.sort();
        Ok(TraceQueryResult {
            slices: slices
                .into_iter()
                .map(|kept| {
                    let event = kept.event;
                    let tid = tid_of(&threads, &event);
                    TraceSlice {
                        kind: event.cat.unwrap_or_default(),
                        pid: event.pid,
                        tid,
                        track: event.tid,
                        thread: threads
                            .get(&(event.pid, event.tid))
                            .map(|thread| thread.name.clone()),
                        name: event.name,
                        start_seconds: seconds_of(event.ts),
                        seconds: event.dur.map(seconds_of),
                        args: event.args,
                    }
                })
                .collect(),
            omitted,
            trace_seconds: other.get("seconds").and_then(serde_json::Value::as_f64),
            timing: "emulated".to_owned(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A trace as trace-json.pl writes it.
    fn trace_file(events: &[&str]) -> tempfile::NamedTempFile {
        let mut text = format!("{FIRST_LINE}\n");
        text.push_str(&events.join(",\n"));
        text.push_str("\n],\"otherData\":{\"seconds\":0.5,\"source\":\"qnx-mac trace\",\"timing\":\"emulated\"}}\n");
        let file = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(file.path(), text).unwrap();
        file
    }

    const EVENTS: &[&str] = &[
        r#"{"ph":"M","pid":8,"tid":2,"name":"thread_name","args":{"name":"high-30","tid":2}}"#,
        r#"{"ph":"X","pid":8,"tid":2,"ts":300.000,"dur":100.000,"name":"MUTEX 30","cat":"state","args":{"cpu":0,"priority":30}}"#,
        r#"{"ph":"X","pid":8,"tid":1,"ts":100.000,"dur":50.000,"name":"RUNNING 10","cat":"state","args":{"cpu":1,"priority":10}}"#,
        r#"{"ph":"i","s":"t","pid":8,"tid":1,"ts":120.000,"name":"user 1: hello","cat":"user","args":{"STR":"hello"}}"#,
        r#"{"ph":"X","pid":0,"tid":1,"ts":0.000,"dur":100.000,"name":"probe/main","cat":"cpu","args":{"pid":8,"tid":1}}"#,
        r#"{"ph":"s","id":1,"pid":8,"tid":1,"ts":130.000,"name":"message","cat":"ipc"}"#,
    ];

    fn query() -> TraceQuery {
        TraceQuery {
            max_slices: 500,
            ..TraceQuery::default()
        }
    }

    #[test]
    fn every_slice_by_start_with_names() {
        let file = trace_file(EVENTS);
        let result = query().run(file.path()).unwrap();
        let names: Vec<&str> = result.slices.iter().map(|s| s.name.as_str()).collect();
        assert_eq!(
            names,
            ["probe/main", "RUNNING 10", "user 1: hello", "MUTEX 30"]
        );
        assert_eq!(result.omitted, 0);
        assert_eq!(result.trace_seconds, Some(0.5));
        let mutex = &result.slices[3];
        assert_eq!(mutex.thread.as_deref(), Some("high-30"));
        assert_eq!((mutex.start_seconds, mutex.seconds), (0.0003, Some(0.0001)));
        assert_eq!(mutex.args["priority"], 30);
        assert_eq!(result.slices[2].seconds, None);
    }

    #[test]
    fn a_thread_a_window_and_kinds() {
        let file = trace_file(EVENTS);
        let thread = TraceQuery {
            pid: Some(8),
            tid: Some(1),
            ..query()
        }
        .run(file.path())
        .unwrap();
        assert_eq!(thread.slices.len(), 2);
        let window = TraceQuery {
            from_seconds: Some(0.00014),
            to_seconds: Some(0.00035),
            ..query()
        }
        .run(file.path())
        .unwrap();
        let names: Vec<&str> = window.slices.iter().map(|s| s.name.as_str()).collect();
        assert_eq!(names, ["RUNNING 10", "MUTEX 30"]);
        let users = TraceQuery {
            kinds: vec!["user".into()],
            ..query()
        }
        .run(file.path())
        .unwrap();
        assert_eq!(users.slices.len(), 1);
        assert_eq!(users.slices[0].kind, "user");
    }

    #[test]
    fn a_reused_thread_id_is_its_tid_on_its_own_track() {
        let mut events = EVENTS.to_vec();
        events.insert(
            0,
            r#"{"ph":"M","pid":8,"tid":1000002,"name":"thread_name","args":{"name":"second (tid 2)","tid":2}}"#,
        );
        events.push(
            r#"{"ph":"X","pid":8,"tid":1000002,"ts":500.000,"dur":10.000,"name":"RUNNING 10","cat":"state","args":{"cpu":0,"priority":10}}"#,
        );
        let file = trace_file(&events);
        let result = TraceQuery {
            pid: Some(8),
            tid: Some(2),
            ..query()
        }
        .run(file.path())
        .unwrap();
        let found: Vec<(u64, u64, Option<&str>)> = result
            .slices
            .iter()
            .map(|s| (s.tid, s.track, s.thread.as_deref()))
            .collect();
        assert_eq!(
            found,
            [
                (2, 2, Some("high-30")),
                (2, 1_000_002, Some("second (tid 2)"))
            ]
        );
    }

    #[test]
    fn the_earliest_are_kept_and_the_rest_counted() {
        let file = trace_file(EVENTS);
        let result = TraceQuery {
            max_slices: 2,
            ..query()
        }
        .run(file.path())
        .unwrap();
        let names: Vec<&str> = result.slices.iter().map(|s| s.name.as_str()).collect();
        assert_eq!(names, ["probe/main", "RUNNING 10"]);
        assert_eq!(result.omitted, 2);
    }

    /// A reader that counts the bytes read from it.
    struct Counted<R> {
        inner: R,
        read: std::rc::Rc<std::cell::Cell<u64>>,
    }

    impl<R: Read> Read for Counted<R> {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            let n = self.inner.read(buf)?;
            self.read.set(self.read.get() + crate::convert::u64_of(n));
            Ok(n)
        }
    }

    #[test]
    fn a_long_line_is_refused_after_a_bounded_read() {
        for first in [&b""[..], format!("{FIRST_LINE}\n").as_bytes()] {
            let read = std::rc::Rc::new(std::cell::Cell::new(0));
            let source = first.chain(std::io::repeat(b'x').take(64 << 20));
            let reader = std::io::BufReader::new(Counted {
                inner: source,
                read: std::rc::Rc::clone(&read),
            });
            assert!(matches!(
                query().read(reader, "big.json"),
                Err(TraceFileError::NotATrace { .. })
            ));
            assert!(
                read.get() <= MAX_LINE + (64 << 10),
                "read {} bytes",
                read.get()
            );
        }
    }

    #[test]
    fn a_file_qnx_mac_trace_did_not_write_is_refused() {
        let other = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(other.path(), "{\"traceEvents\":[]}\n").unwrap();
        assert!(matches!(
            query().run(other.path()),
            Err(TraceFileError::NotATrace { .. })
        ));
        // The right first line, but no qnx-mac otherData at the end (cut short, or another tool's).
        let cut = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(cut.path(), format!("{FIRST_LINE}\n{}\n", EVENTS[0])).unwrap();
        assert!(matches!(
            query().run(cut.path()),
            Err(TraceFileError::NotATrace { .. })
        ));
        // The same layout, written by another tool.
        let foreign = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(
            foreign.path(),
            format!(
                "{FIRST_LINE}\n{}\n],\"otherData\":{{\"source\":\"another tool\"}}}}\n",
                EVENTS[0]
            ),
        )
        .unwrap();
        assert!(matches!(
            query().run(foreign.path()),
            Err(TraceFileError::NotATrace { .. })
        ));
        assert!(matches!(
            query().run(Path::new("/nonexistent/trace.json")),
            Err(TraceFileError::Read { .. })
        ));
    }
}
