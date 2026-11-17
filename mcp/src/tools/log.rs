//! `qnx_log`: QNX's system log (slog2) in the persistent VM, read with `qnx-mac log --json`
//! (docs/design/log.md). Read-only: qnx-mac's reader on QNX only reads the log. There is no follow
//! mode; a bounded wait for new entries (`qnx-mac log --wait`) takes its place.

use std::time::Duration;

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::{ErrorData, tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use super::{advice, in_range};
use crate::limits;
use crate::log::{LogEntry, LogReport, cut_messages, keep_newest_within};
use crate::schema;
use crate::server::{Outcome, Server, refusal, structured};

const fn default_lines() -> u64 {
    limits::LOG_ENTRIES_DEFAULT
}

/// The names qnx-mac log takes for programs and buffer sets.
const NAME_MAX_BYTES: usize = 64;
/// Names and process ids one call may give, of each kind.
const FILTER_ITEMS_MAX: usize = 16;

/// A severity of QNX's system log.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum Severity {
    /// An error that can't be recovered from.
    Critical,
    /// An error that can be recovered from.
    Error,
    /// An expected error.
    Warning,
    /// A warning.
    Notice,
    /// Information.
    Info,
    /// Debugging detail.
    Debug1,
    /// Finer debugging detail.
    Debug2,
}

impl Severity {
    const fn name(self) -> &'static str {
        match self {
            Self::Critical => "critical",
            Self::Error => "error",
            Self::Warning => "warning",
            Self::Notice => "notice",
            Self::Info => "info",
            Self::Debug1 => "debug1",
            Self::Debug2 => "debug2",
        }
    }
}

/// `qnx_log`'s parameters. Each filter given must match; within one, any of its items.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct LogParams {
    /// Only these programs' entries: a running process with this name, or a buffer set named after
    /// the program (as `syslog()` and most code name theirs), which is all an exited program leaves:
    /// as given or as slogger2 stores it, with `-` and `+` as `_` and a first character that isn't a
    /// letter or `_` as `_` (`9prog` logs to `_prog`). Letters, digits and `. _ + -`, at most 64 bytes, at most 16 names.
    #[serde(default)]
    pub program: Vec<String>,
    /// Only these buffer sets' entries, by exact name (`io_sock`, `devb_virtio`, or what a program
    /// gave `slog2_register()`). At most 16.
    #[serde(default)]
    pub buffer_set: Vec<String>,
    /// Only these processes' entries. At most 16.
    #[serde(default)]
    pub pid: Vec<u32>,
    /// Only entries this severe or more: `critical`, `error`, `warning`, `notice`, `info`, `debug1`
    /// or `debug2`. Default: all.
    #[serde(default)]
    pub severity: Option<Severity>,
    /// The last this many matching entries (1 to 100).
    #[serde(default = "default_lines")]
    #[schemars(range(min = 1, max = 100))]
    pub lines: u64,
    /// Then wait up to this many seconds for new matching entries (0 to 40), returning half a second
    /// after the first ones come: for a program just started that logs as it comes up. 0: don't wait.
    #[serde(default)]
    #[schemars(range(min = 0, max = 40))]
    pub wait_seconds: u64,
}

/// `qnx_log`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct LogResult {
    /// Whether the log could be read. No matching entry is not a failure: an empty list.
    pub ok: bool,
    /// The entries, oldest first: the time (UTC), the process and its name while it runs, the
    /// buffer set and buffer, the severity, the code and the message.
    pub entries: Vec<LogEntry>,
    /// The entries that matched the filters.
    pub matched: u64,
    /// Of those, the ones left out: older than `lines`, or beyond the 48 KiB of JSON a result holds.
    pub omitted: u64,
    /// Of `omitted`, the entries this server left out to keep the result within 48 KiB of JSON (a
    /// message's control characters take 6 bytes each): ask for fewer `lines`, or filter, for those.
    pub server_omitted: u64,
    /// With `wait_seconds`: the entries that came while waiting, the last ones of `entries`.
    pub new_entries: Option<u64>,
    /// Messages cut to their first 512 bytes.
    pub messages_cut: u64,
    /// Lines of qnx-mac's reader's output that weren't understood, and were left out.
    pub unparsed_lines: u64,
    /// What else qnx-mac noticed.
    pub warnings: Vec<String>,
    /// Why the log couldn't be read, and what to do: no persistent VM (`qnx_vm_start`), SSH not
    /// answering, qnx-mac's reader failing, or impossible to build or install.
    pub error: Option<String>,
}

impl LogResult {
    /// The result for `qnx-mac log`'s report, with messages cut and the newest entries that fit
    /// [`limits::LOG_JSON_MAX_BYTES`] kept.
    pub fn new(report: LogReport) -> Self {
        let mut entries = report.entries;
        let messages_cut = cut_messages(&mut entries);
        let server_omitted = keep_newest_within(&mut entries, limits::LOG_JSON_MAX_BYTES);
        Self {
            ok: report.ok,
            entries,
            matched: report.matched,
            omitted: report.omitted.saturating_add(server_omitted),
            server_omitted,
            new_entries: report.new_entries,
            messages_cut,
            unparsed_lines: report.unparsed_lines,
            warnings: report.warnings,
            error: report.error,
        }
    }
}

/// Why a name was refused, or None.
fn name_problem(what: &str, name: &str) -> Option<String> {
    let fine = !name.is_empty()
        && name.len() <= NAME_MAX_BYTES
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._+-".contains(&b));
    (!fine).then(|| {
        format!(
            "{what} {name:?}: a name uses letters, digits and . _ + -, at most {NAME_MAX_BYTES} bytes."
        )
    })
}

/// qnx-mac log's arguments for the parameters, or why they were refused.
pub(crate) fn log_args(params: &LogParams) -> Result<Vec<String>, String> {
    if params.program.len() > FILTER_ITEMS_MAX
        || params.buffer_set.len() > FILTER_ITEMS_MAX
        || params.pid.len() > FILTER_ITEMS_MAX
    {
        return Err(format!(
            "program, buffer_set and pid take at most {FILTER_ITEMS_MAX} items each."
        ));
    }
    let lines = in_range("lines", params.lines, 1, limits::LOG_ENTRIES_MAX)
        .map_err(|error| format!("{error}."))?;
    let wait = in_range(
        "wait_seconds",
        params.wait_seconds,
        0,
        limits::LOG_WAIT_MAX_SECONDS,
    )
    .map_err(|error| format!("{error}."))?;
    let mut args = vec!["--lines".to_owned(), lines.to_string()];
    for program in &params.program {
        if let Some(problem) = name_problem("program", program) {
            return Err(problem);
        }
        args.extend(["--program".to_owned(), program.clone()]);
    }
    for set in &params.buffer_set {
        if let Some(problem) = name_problem("buffer_set", set) {
            return Err(problem);
        }
        args.extend(["--buffer-set".to_owned(), set.clone()]);
    }
    for pid in &params.pid {
        if *pid == 0 {
            return Err("pid must be a process id, not 0.".to_owned());
        }
        args.extend(["--pid".to_owned(), pid.to_string()]);
    }
    if let Some(severity) = params.severity {
        args.extend(["--severity".to_owned(), severity.name().to_owned()]);
    }
    if wait > 0 {
        args.extend(["--wait".to_owned(), wait.to_string()]);
    }
    Ok(args)
}

#[tool_router(router = log_tools, vis = "pub(crate)")]
impl Server {
    /// Reads QNX's system log (slog2) in the persistent VM: what drivers, resource managers, system
    /// services (`io-sock`, `devc-*`, `devb-*`) and programs that call `slog2f()` or `syslog()`
    /// wrote, which is where they say why something failed and which `qnx_run`'s output doesn't
    /// show. Filters by program, buffer set, process and severity; returns the last `lines` entries,
    /// and with `wait_seconds` waits for new ones. QNX keeps the log in RAM, and an exited
    /// process's entries only until 16 more processes that logged have exited: for a program's own,
    /// `qnx_run` with `log: true` is surer. Needs the persistent VM (`qnx_vm_start`). A second.
    #[tool(
        name = "qnx_log",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<LogParams>(),
        output_schema = schema::output::<LogResult>(),
        meta = super::large_result_meta()
    )]
    pub(crate) async fn qnx_log(
        &self,
        Parameters(params): Parameters<LogParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let args = match log_args(&params) {
            Ok(args) => args,
            Err(problem) => return refusal(problem),
        };
        let timeout = limits::LOG_COMMAND_TIMEOUT + Duration::from_secs(params.wait_seconds);
        match self.context().qnx_mac.log(args, timeout).await {
            Ok(report) => {
                let outcome = if report.ok {
                    Outcome::Done
                } else {
                    Outcome::Failed
                };
                structured(&LogResult::new(report), outcome)
            }
            Err(error) => refusal(advice::cli(&error)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn params() -> LogParams {
        LogParams {
            program: Vec::new(),
            buffer_set: Vec::new(),
            pid: Vec::new(),
            severity: None,
            lines: default_lines(),
            wait_seconds: 0,
        }
    }

    #[test]
    fn parameters_become_qnx_mac_log_s_options() {
        assert_eq!(log_args(&params()).unwrap(), ["--lines", "50"]);
        let all = LogParams {
            program: vec!["io-sock".to_owned()],
            buffer_set: vec!["logprobe".to_owned()],
            pid: vec![143_372],
            severity: Some(Severity::Warning),
            lines: 100,
            wait_seconds: 5,
        };
        assert_eq!(
            log_args(&all).unwrap(),
            [
                "--lines",
                "100",
                "--program",
                "io-sock",
                "--buffer-set",
                "logprobe",
                "--pid",
                "143372",
                "--severity",
                "warning",
                "--wait",
                "5"
            ]
        );
    }

    #[test]
    fn out_of_range_and_odd_names_are_refused() {
        let refused = |change: fn(&mut LogParams)| {
            let mut p = params();
            change(&mut p);
            log_args(&p).unwrap_err()
        };
        assert!(refused(|p| p.lines = 0).contains("lines"));
        assert!(refused(|p| p.lines = 101).contains("lines"));
        assert!(refused(|p| p.wait_seconds = 41).contains("wait_seconds"));
        assert!(refused(|p| p.program = vec!["a b".to_owned()]).contains("letters"));
        assert!(refused(|p| p.buffer_set = vec!["a,b".to_owned()]).contains("letters"));
        assert!(refused(|p| p.program = vec![String::new()]).contains("letters"));
        assert!(refused(|p| p.pid = vec![0]).contains("not 0"));
        assert!(refused(|p| p.pid = vec![1; 17]).contains("at most 16"));
    }
}
