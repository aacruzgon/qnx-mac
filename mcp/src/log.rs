//! QNX's system log (slog2), as `qnx-mac log --json` and `run --json`'s `log` give it
//! (docs/design/log.md), read into typed values: the golden files `log-*.json` and
//! `run-persistent-log.json` in `mcp/tests/golden/` are parsed with these types, so a renamed or
//! retyped field fails a test. The server cuts their messages ([`cut_messages`]) and lists a run's
//! log in part ([`run_listed`]), so that a result stays within the clients' limits.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::cli::CliError;
use crate::limits;

/// One entry of QNX's system log.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct LogEntry {
    /// When it was written, in UTC (ISO 8601, milliseconds).
    pub time: String,
    /// The same, in milliseconds since the epoch.
    pub epoch_ms: u64,
    /// The process that wrote it.
    pub pid: u64,
    /// Its thread.
    pub tid: u64,
    /// The process's name, when it was still running; null once it has exited (`buffer_set` is
    /// usually named after the program).
    pub process: Option<String>,
    /// The buffer set: what the process registered with `slog2_register()`, or for `syslog()` the
    /// program's name with `-` as `_`.
    pub buffer_set: String,
    /// The buffer within the set.
    pub buffer: String,
    /// `shutdown`, `critical`, `error`, `warning`, `notice`, `info`, `debug1` or `debug2`.
    pub severity: String,
    /// The same as a number, 0 (shutdown) to 7 (debug2): lower is more severe.
    pub severity_level: u8,
    /// The code the program gave with the entry (0 when it gave none).
    pub code: u64,
    /// The message. slog2 keeps at most 500 bytes of one.
    pub message: String,
}

/// `qnx-mac log --json`'s result.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct LogReport {
    /// Whether the log could be read. No matching entry is not a failure: an empty list.
    pub ok: bool,
    /// The entries shown, oldest first.
    #[serde(default)]
    pub entries: Vec<LogEntry>,
    /// The entries that matched the filters.
    #[serde(default)]
    pub matched: u64,
    /// Of those, the ones left out (older than `lines`).
    #[serde(default)]
    pub omitted: u64,
    /// With a wait: the entries that came while waiting (the last ones of `entries`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new_entries: Option<u64>,
    /// Lines of qnx-mac's reader's output that weren't understood, and were left out.
    #[serde(default)]
    pub unparsed_lines: u64,
    /// What else qnx-mac noticed.
    #[serde(default)]
    pub warnings: Vec<String>,
    /// Why the log couldn't be read: no persistent VM, SSH, qnx-mac's reader failing, or impossible
    /// to build or install.
    #[serde(default)]
    pub error: Option<String>,
}

/// `run --json`'s `log` (`run --log`): what the program and its children wrote to the system log
/// during the run.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct RunLog {
    /// The entries, oldest first.
    pub entries: Vec<LogEntry>,
    /// The entries the run wrote.
    pub matched: u64,
    /// Of those, the ones left out (the oldest), by qnx-mac or by this server.
    pub omitted: u64,
    /// Entries the run wrote beyond what `run --log` brings back (1 MB of qnx-mac's reader's text in
    /// a one-shot run, 16 MB in the persistent VM), not in `matched`: the entries kept are the first.
    #[serde(default)]
    pub size_omitted: u64,
    /// Why the log is missing, such as a run that ended before it was read; the run's status is
    /// the program's all the same.
    pub error: Option<String>,
    /// Messages this server cut to their first 512 bytes.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub messages_cut: u64,
}

#[expect(
    clippy::trivially_copy_pass_by_ref,
    reason = "serde's skip_serializing_if passes a reference"
)]
const fn is_zero(n: &u64) -> bool {
    *n == 0
}

/// Reads `qnx-mac log --json`'s result.
pub fn parse(command: &'static str, line: &[u8]) -> Result<LogReport, CliError> {
    serde_json::from_slice(line).map_err(|source| CliError::BadResult { command, source })
}

/// A message cut to its first [`limits::LOG_MESSAGE_MAX_BYTES`], at a character's boundary.
/// Returns whether it was cut.
fn cut_message(entry: &mut LogEntry) -> bool {
    if entry.message.len() <= limits::LOG_MESSAGE_MAX_BYTES {
        return false;
    }
    let mut end = limits::LOG_MESSAGE_MAX_BYTES;
    while !entry.message.is_char_boundary(end) {
        end -= 1;
    }
    entry.message.truncate(end);
    true
}

/// Each message of `entries` cut to [`limits::LOG_MESSAGE_MAX_BYTES`]; returns how many were.
pub fn cut_messages(entries: &mut [LogEntry]) -> u64 {
    crate::convert::u64_of(
        entries
            .iter_mut()
            .map(cut_message)
            .filter(|&cut| cut)
            .count(),
    )
}

/// A run's log as the server returns it: at most [`limits::RUN_LOG_ENTRIES_MAX`] entries, the
/// newest, with `omitted` counting the rest, and messages cut ([`cut_messages`]).
pub fn run_listed(log: &RunLog) -> RunLog {
    let mut listed = log.clone();
    let extra = listed
        .entries
        .len()
        .saturating_sub(limits::RUN_LOG_ENTRIES_MAX);
    listed.entries.drain(..extra);
    listed.omitted = listed.omitted.saturating_add(crate::convert::u64_of(extra));
    listed.messages_cut = cut_messages(&mut listed.entries);
    listed
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(n: usize, message: &str) -> LogEntry {
        LogEntry {
            time: "2026-11-15T20:27:57.974Z".to_owned(),
            epoch_ms: 1_794_774_477_974,
            pid: 4242,
            tid: 1,
            process: None,
            buffer_set: "logprobe".to_owned(),
            buffer: "main".to_owned(),
            severity: "error".to_owned(),
            severity_level: 2,
            code: crate::convert::u64_of(n),
            message: message.to_owned(),
        }
    }

    #[test]
    fn a_run_s_log_keeps_its_newest_entries_and_counts_the_rest() {
        let log = RunLog {
            entries: (0..120).map(|n| entry(n, "m")).collect(),
            matched: 130,
            omitted: 10,
            size_omitted: 0,
            error: None,
            messages_cut: 0,
        };
        let listed = run_listed(&log);
        assert_eq!(listed.entries.len(), limits::RUN_LOG_ENTRIES_MAX);
        assert_eq!(listed.entries[0].code, 70);
        assert_eq!(listed.omitted, 80);
        assert_eq!(listed.matched, 130);
    }

    #[test]
    fn long_messages_are_cut_at_a_character() {
        let long = "é".repeat(limits::LOG_MESSAGE_MAX_BYTES);
        let mut entries = vec![entry(0, &long), entry(1, "short")];
        assert_eq!(cut_messages(&mut entries), 1);
        assert!(entries[0].message.len() <= limits::LOG_MESSAGE_MAX_BYTES);
        assert!(entries[0].message.chars().all(|c| c == 'é'));
        assert_eq!(entries[1].message, "short");
    }

    #[test]
    fn a_failure_reads_without_its_entries() {
        let report = parse(
            "log",
            br#"{"ok":false,"error":"the persistent VM isn't running","new":1}"#,
        )
        .unwrap();
        assert!(!report.ok);
        assert_eq!(report.entries, Vec::<LogEntry>::new());
        assert_eq!(
            report.error.as_deref(),
            Some("the persistent VM isn't running")
        );
    }
}
