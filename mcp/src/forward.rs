//! The `--json` results of `qnx-mac vm forward`, read into typed values as [`crate::cli`] reads the
//! others: the golden files `forward-*.json` in `mcp/tests/golden/` are parsed with these types, so
//! a renamed or retyped field fails a test. A forward is also part of `vm start` and `vm status`
//! ([`crate::cli::VmStatus::forwards`]). A failure is `{"ok": false, "error": ...}`, with `holder`
//! when a port on the Mac is taken; [`parse`] reads either into a [`ForwardReply`], which is also
//! what the tools return.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::cli::CliError;

/// A forward command's result as the tools return it: `ok`, qnx-mac's `error` (and the `holder` of
/// a taken port) when it couldn't do it, and the command's own fields when it could.
#[derive(Debug, Clone, PartialEq, Serialize, JsonSchema)]
pub struct ForwardReply<T> {
    /// Whether qnx-mac did it.
    pub ok: bool,
    /// Why it couldn't, in qnx-mac's words: a port on the Mac in use (naming the process), a port
    /// that isn't forwarded, QEMU's own refusal.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// The process that has the port on the Mac, when that is why.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub holder: Option<Holder>,
    /// The result.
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
}

/// Reads a forward command's JSON: its fields if `ok` is true, else its error.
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
            result: Some(serde_json::from_value(value).map_err(bad)?),
        })
    } else {
        Ok(ForwardReply {
            ok: false,
            error: status.error,
            holder: status.holder,
            result: None,
        })
    }
}

/// A forward's protocol: TCP only (QEMU's user network drops the replies of forwarded UDP while
/// the VM is isolated).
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
    /// In QEMU now: connections to the port on the Mac reach QNX.
    Active,
    /// Saved, for when the persistent VM runs (it isn't, or it was started by an older qnx-mac).
    Waiting,
    /// The VM runs but QEMU couldn't listen on the port on the Mac; `error` says why.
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
    /// The port on QNX it leads to. The program must listen on 0.0.0.0 (`INADDR_ANY`): one bound to
    /// 127.0.0.1 on QNX can't be reached.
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
    /// Its command name, as `lsof` shows it.
    pub command: String,
}

/// A rule QEMU has that qnx-mac didn't save, as an interrupted add leaves.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ExtraRule {
    /// `tcp` or `udp`.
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
    /// The address the program on QNX listens on: `0.0.0.0` (reachable), `127.0.0.1` (not
    /// reachable through a forward), or null when nothing listens yet or the VM isn't running.
    pub guest_listener: Option<String>,
    /// What to fix: nothing listening on QNX yet, a listener on 127.0.0.1 only, a VM to restart.
    pub warnings: Vec<String>,
}

/// `qnx-mac vm forward list --json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ForwardList {
    /// The VM's state.
    pub vm: ForwardVm,
    /// The saved forwards, oldest first.
    pub forwards: Vec<Forward>,
    /// Rules QEMU has that weren't saved.
    pub extra: Vec<ExtraRule>,
    /// A VM to restart before its forwards apply.
    pub warnings: Vec<String>,
}

/// `qnx-mac vm forward rm --json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ForwardRemoved {
    /// The forwards removed, each with state `removed`.
    pub removed: Vec<Forward>,
    /// A VM started by an older qnx-mac.
    pub warnings: Vec<String>,
}
