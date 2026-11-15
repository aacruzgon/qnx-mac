//! The `--json` results of `qnx-mac core`, read into typed values as [`crate::cli`] reads the
//! others: the golden files `core-*.json` in `mcp/tests/golden/` are parsed with these types, so a
//! renamed or retyped field fails a test. A failure is `{"ok": false, "error": ...}`; [`parse`]
//! reads either into a [`CoreReply`], which is also what the tools return.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::cli::CliError;

/// A core command's result as the tools return it: `ok`, qnx-mac's `error` when it couldn't do it,
/// and the command's own fields when it could.
#[derive(Debug, Clone, PartialEq, Serialize, JsonSchema)]
pub struct CoreReply<T> {
    /// Whether qnx-mac did it.
    pub ok: bool,
    /// Why it couldn't, in qnx-mac's words: an id that names no kept core or several, a binary that
    /// isn't the one that crashed, GDB that couldn't read the core.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// The result.
    #[serde(flatten)]
    pub result: Option<T>,
}

/// The `ok` and `error` of qnx-mac's JSON.
#[derive(Debug, Deserialize)]
struct Status {
    ok: bool,
    #[serde(default)]
    error: Option<String>,
}

/// Reads a core command's JSON: its fields if `ok` is true, else its error.
pub fn parse<T: serde::de::DeserializeOwned>(
    command: &'static str,
    line: &[u8],
) -> Result<CoreReply<T>, CliError> {
    let bad = |source| CliError::BadResult { command, source };
    let value: serde_json::Value = serde_json::from_slice(line).map_err(bad)?;
    let status: Status = serde_json::from_value(value.clone()).map_err(bad)?;
    if status.ok {
        Ok(CoreReply {
            ok: true,
            error: None,
            result: Some(serde_json::from_value(value).map_err(bad)?),
        })
    } else {
        Ok(CoreReply {
            ok: false,
            error: status.error,
            result: None,
        })
    }
}

/// A kept core file, as `qnx-mac core list --json` lists it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct CoreEntry {
    /// Its id, for `qnx_core_show`, `qnx_core_delete` and `qnx_debug_start`'s `core_id`.
    pub id: String,
    /// When it was kept, in the Mac's time zone.
    pub created: Option<String>,
    /// The program that crashed, as its path on the Mac was when it ran; null for a core pulled
    /// from QNX.
    pub program: Option<String>,
    /// The signal that killed it, such as SIGSEGV.
    pub signal: Option<String>,
    /// The core file's size.
    pub bytes: Option<u64>,
    /// `persistent` or `one-shot`: where it ran.
    pub vm: Option<String>,
    /// The process id it had on QNX.
    pub pid: Option<u32>,
    /// Whether the binary that crashed was kept with it.
    pub has_binary: bool,
    /// The core file on the Mac.
    pub core: String,
    /// The kept binary, when there is one.
    pub binary: Option<String>,
    /// The kept copies of its `--file` files.
    pub files: Vec<String>,
}

/// `qnx-mac core list --json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct CoreList {
    /// The kept cores, newest first.
    pub cores: Vec<CoreEntry>,
    /// The bytes they take in all, binaries included.
    pub bytes_total: u64,
    /// The store's directory on the Mac.
    pub store: String,
}

/// A frame of a thread's stack.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct CoreFrame {
    /// 0 for the innermost frame.
    pub level: u32,
    /// The function, when GDB knows it.
    pub function: Option<String>,
    /// Its source file, when the binary has debug information for it.
    pub file: Option<String>,
    /// The line in it.
    pub line: Option<u32>,
    /// The frame's address.
    pub address: Option<String>,
    /// The library it is in, when GDB has no source for it.
    pub library: Option<String>,
}

/// A thread of the crashed process.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct CoreThread {
    /// Its id, as GDB numbers threads.
    pub id: u32,
    /// Its name, if it was given one.
    pub name: Option<String>,
    /// Its frames, innermost first.
    pub frames: Vec<CoreFrame>,
    /// Whether it had more frames than were asked for.
    pub more_frames: bool,
    /// The `UBSan` check that trapped in it, for a program built with `-fsanitize-trap`
    /// (`Array index out of bounds`), or null.
    #[serde(default)]
    pub ubsan_check: Option<String>,
}

/// `qnx-mac core show --json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct CoreShow {
    /// The kept core's id; null for a core file given by its path.
    pub id: Option<String>,
    /// The core file.
    pub core: String,
    /// The program, as its path on the Mac was when it ran.
    pub program: Option<String>,
    /// The binary GDB opened the core with: the kept copy of the one that crashed.
    pub binary: String,
    /// The signal that killed it.
    pub signal: Option<String>,
    /// Its process id on QNX.
    pub pid: Option<u32>,
    /// Its arguments, for a core kept by a run.
    pub args: Option<Vec<String>>,
    /// The command line on QNX, as the core records it.
    pub qnx_command: Option<String>,
    /// Whether the binary's build ID is the one in the core; null when it couldn't be checked.
    pub build_id_match: Option<bool>,
    /// The thread that received the signal.
    pub faulting_thread: Option<u32>,
    /// Every thread, with its stack.
    pub threads: Vec<CoreThread>,
    /// GDB's and qnx-mac's warnings, such as libraries that differ from the ones that ran.
    pub warnings: Vec<String>,
}

/// `qnx-mac core rm --json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct CoreRemoved {
    /// The ids removed.
    pub removed: Vec<String>,
}
