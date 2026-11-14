//! The `--json` results of `qnx-mac vm forward`, read into typed values as [`crate::cli`] reads the
//! others: the golden files `forward-*.json` in `mcp/tests/golden/` are parsed with these types, so
//! a renamed or retyped field fails a test. A forward is also part of `vm start` and `vm status`
//! ([`crate::cli::VmStatus::forwards`]). A failure is `{"ok": false, "error": ...}`, with `holder`
//! when a port on the Mac is taken, and with the command's own fields too when it did part of the
//! work (`rm`'s `removed`); [`parse`] reads either into a [`ForwardReply`], which is also what the
//! tools return.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::cli::CliError;

/// A forward command's result as the tools return it: `ok`, qnx-mac's `error` (and the `holder` of
/// a taken port) when it couldn't do it, and the command's own fields when it could, or when it
/// couldn't finish but says what it did: a removal that failed partway keeps `removed`.
#[derive(Debug, Clone, PartialEq, Serialize, JsonSchema)]
pub struct ForwardReply<T> {
    /// Whether qnx-mac did it.
    pub ok: bool,
    /// Why it couldn't, in qnx-mac's words: a port on the Mac in use (naming the process), a port
    /// that isn't forwarded, ssh's own refusal, the VM's SSH not answering.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// The process that has the port on the Mac, when that is why.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub holder: Option<Holder>,
    /// When it couldn't: what else qnx-mac noticed, such as a line of the saved list it ignored.
    /// (When it could, or did part of it, the result's own `warnings`.)
    #[serde(skip_serializing_if = "Option::is_none")]
    pub warnings: Option<Vec<String>>,
    /// The result: always when it could, and when it couldn't if qnx-mac gave every field of it.
    #[serde(flatten)]
    pub result: Option<T>,
}

/// The `ok`, `error` and `holder` of qnx-mac's JSON.
#[derive(Debug, Deserialize)]
struct Status {
    ok: bool,
    #[serde(default)]
    error: Option<String>,
    #[serde(default)]
    holder: Option<Holder>,
    #[serde(default)]
    warnings: Option<Vec<String>>,
}

/// Reads a forward command's JSON: its fields if `ok` is true, else its error, with its fields too
/// when they are all there (a removal that failed partway says which forwards it did remove).
pub fn parse<T: serde::de::DeserializeOwned>(
    command: &'static str,
    line: &[u8],
) -> Result<ForwardReply<T>, CliError> {
    let bad = |source| CliError::BadResult { command, source };
    let value: serde_json::Value = serde_json::from_slice(line).map_err(bad)?;
    let status: Status = serde_json::from_value(value.clone()).map_err(bad)?;
    if status.ok {
        Ok(ForwardReply {
            ok: true,
            error: None,
            holder: None,
            warnings: None,
            result: Some(serde_json::from_value(value).map_err(bad)?),
        })
    } else {
        let result: Option<T> = serde_json::from_value(value).ok();
        Ok(ForwardReply {
            ok: false,
            error: status.error,
            holder: status.holder,
            // The result has its own, which would otherwise be written twice.
            warnings: if result.is_some() {
                None
            } else {
                status.warnings
            },
            result,
        })
    }
}

/// A forward's protocol: TCP only (SSH carries TCP; the VM's network stays isolated, with no UDP
/// way in).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum Proto {
    /// TCP, which carries HTTP and WebSocket.
    Tcp,
}

/// Where a forward is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum ForwardState {
    /// Open now: connections to the port on the Mac reach QNX.
    Active,
    /// Saved, for when the persistent VM runs.
    Waiting,
    /// The VM runs but the forward isn't open: its port on the Mac is taken, or its SSH connection
    /// ended (`qnx_vm_forward_list` opens it again); `error` says why.
    Failed,
    /// `qnx_vm_forward_remove`: just removed.
    Removed,
}

/// A port on the Mac's 127.0.0.1 that leads to a port on QNX in the persistent VM.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct Forward {
    /// `tcp`.
    pub proto: Proto,
    /// The address it listens on, on the Mac: always 127.0.0.1.
    pub address: String,
    /// The port on the Mac.
    pub host_port: u16,
    /// The port on QNX it leads to, at 127.0.0.1 there: the program must listen on 0.0.0.0
    /// (`INADDR_ANY`) or 127.0.0.1.
    pub guest_port: u16,
    /// `active`, `waiting`, `failed` or `removed`.
    pub state: ForwardState,
    /// `http://127.0.0.1:<host_port>/`, for an HTTP server; the forward carries any TCP.
    pub url: String,
    /// Why it failed, when it did.
    pub error: Option<String>,
}

/// A process that listens on a port on the Mac.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct Holder {
    /// Its process id.
    pub pid: u32,
    /// Its command name, as `netstat -anv` or `lsof` shows it.
    pub command: String,
}

/// A forward the VM's SSH connection has that qnx-mac didn't save, as a removal whose port didn't
/// close leaves.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ExtraRule {
    /// `tcp`: a forward is only ever TCP.
    pub proto: String,
    /// The address it listens on, on the Mac.
    pub address: String,
    /// The port on the Mac: `qnx_vm_forward_remove` with it removes the rule.
    pub host_port: u16,
    /// The port on QNX.
    pub guest_port: u16,
}

/// The persistent VM's state as `vm forward list` sees it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum ForwardVm {
    /// No VM: the forwards wait for `qnx_vm_start`.
    Stopped,
    /// Booting.
    Starting,
    /// Running.
    Running,
    /// `qnx_vm_stop` is shutting it down.
    Stopping,
}

/// `qnx-mac vm forward add --json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ForwardAdded {
    /// The forward.
    pub forward: Forward,
    /// Whether it was there already (the same ports added again).
    pub already: bool,
    /// The address the program on QNX listens on: `0.0.0.0` or `127.0.0.1` (reachable), another
    /// such as `10.0.2.15` (not reachable through a forward), or null when nothing listens yet or
    /// the VM isn't running.
    pub guest_listener: Option<String>,
    /// What to fix: nothing listening on QNX yet, a listener on another address only, a line of
    /// the saved list that was ignored.
    pub warnings: Vec<String>,
}

/// `qnx-mac vm forward list --json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ForwardList {
    /// The VM's state.
    pub vm: ForwardVm,
    /// The saved forwards, oldest first.
    pub forwards: Vec<Forward>,
    /// Forwards open that weren't saved.
    pub extra: Vec<ExtraRule>,
    /// A line of the saved list that was ignored.
    pub warnings: Vec<String>,
}

/// `qnx-mac vm forward rm --json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ForwardRemoved {
    /// The forwards removed, each with state `removed`. Also when the removal failed partway (`ok`
    /// false): the ones it did remove; the others are still saved.
    pub removed: Vec<Forward>,
    /// A line of the saved list that was ignored.
    pub warnings: Vec<String>,
}
