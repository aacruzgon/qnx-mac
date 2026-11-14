//! The port forward tools: `qnx_vm_forward_add`, `qnx_vm_forward_list` and
//! `qnx_vm_forward_remove` (`qnx-mac vm forward`, docs/design/forward.md). A forward opens a port
//! on the Mac's 127.0.0.1 that leads, through the VM's SSH, to a port on QNX in the persistent VM,
//! so that the model, or a browser, reaches a QNX program's HTTP or WebSocket server. They are listed by default: a forward
//! only opens a loopback port to a program the model could already run with `qnx_run`, and there
//! is no way to open one to the network.

use std::time::Duration;

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::{ErrorData, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;

use super::{NoParams, advice};
use crate::forward::{ForwardAdded, ForwardList, ForwardRemoved, ForwardReply};
use crate::schema;
use crate::server::{Outcome, Server, refusal, structured};

/// Host ports one call may remove.
const REMOVE_PORTS_MAX: usize = 64;
/// The lowest port on the Mac a forward may ask for: macOS keeps lower ones from ordinary users.
const HOST_PORT_MIN: u16 = 1024;
/// How long a forward command may take: opening the VM's SSH connection for the forwards, asking it
/// for each one (each ssh call has a limit of its own), and for add asking QNX who listens.
const FORWARD_COMMAND_TIMEOUT: Duration = Duration::from_secs(90);

/// `qnx_vm_forward_add`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct AddParams {
    /// The port on QNX, 1 to 65535, that the program listens on, on 0.0.0.0 (`INADDR_ANY`) or
    /// 127.0.0.1: the forward connects to 127.0.0.1 on QNX, so a program bound to 10.0.2.15 only
    /// can't be reached, which the result's warnings say.
    #[schemars(range(min = 1, max = 65535))]
    pub guest_port: u16,
    /// The port on the Mac's 127.0.0.1: 0 for any free one, or 1024 to 65535 (default: the guest
    /// port's number, or a free one for a guest port below 1024).
    pub host_port: Option<u16>,
}

/// `qnx_vm_forward_remove`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct RemoveParams {
    /// The ports on the Mac to stop forwarding (1 to 64 of them), as `qnx_vm_forward_list` shows
    /// them in `host_port`.
    pub host_ports: Option<Vec<u16>>,
    /// Or true to remove every forward.
    #[serde(default)]
    pub all: bool,
}

/// Why `qnx_vm_forward_add`'s parameters were refused, as a sentence for the model.
fn add_problem(params: &AddParams) -> Option<String> {
    if params.guest_port == 0 {
        return Some("guest_port must be from 1 to 65535, not 0.".to_owned());
    }
    match params.host_port {
        Some(port) if port != 0 && port < HOST_PORT_MIN => Some(format!(
            "host_port must be 0 (any free port) or from {HOST_PORT_MIN} to 65535, not {port}: \
             macOS doesn't let an ordinary user listen on lower ports."
        )),
        _ => None,
    }
}

/// The words of `vm forward <command> --json`, then `rest`.
fn words(command: &str, rest: impl IntoIterator<Item = String>) -> Vec<String> {
    let mut args = vec![
        "vm".to_owned(),
        "forward".to_owned(),
        command.to_owned(),
        "--json".to_owned(),
    ];
    args.extend(rest);
    args
}

impl Server {
    /// Runs a forward command and returns its result, failed if qnx-mac said it couldn't.
    async fn forward_call<T>(
        &self,
        command: &'static str,
        args: Vec<String>,
    ) -> Result<CallToolResult, ErrorData>
    where
        T: serde::de::DeserializeOwned + serde::Serialize,
    {
        match self
            .context()
            .qnx_mac
            .forward::<T>(command, args, FORWARD_COMMAND_TIMEOUT)
            .await
        {
            Ok(reply) => answer(&reply),
            Err(error) => refusal(advice::cli(&error)),
        }
    }
}

/// A forward command's reply as the tool's result: done, or failed with qnx-mac's error.
fn answer<T: serde::Serialize>(reply: &ForwardReply<T>) -> Result<CallToolResult, ErrorData> {
    let outcome = if reply.ok {
        Outcome::Done
    } else {
        Outcome::Failed
    };
    structured(reply, outcome)
}

#[tool_router(router = forward_tools, vis = "pub(crate)")]
impl Server {
    /// Forwards a port on the Mac's 127.0.0.1 to a TCP port on QNX in the persistent VM, so that
    /// the program there (an HTTP or WebSocket server) can be reached from the Mac at `url`. It
    /// applies now if the VM is running, and at every `qnx_vm_start` until removed. The program
    /// must listen on 0.0.0.0 or 127.0.0.1; the result's `guest_listener` and `warnings` say when
    /// nothing listens yet, or it listens on another address only (unreachable). Adding the same
    /// forward again is a no-op, `host_port: 0` included. A second or two.
    #[tool(
        name = "qnx_vm_forward_add",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<AddParams>(),
        output_schema = schema::output::<ForwardReply<ForwardAdded>>()
    )]
    pub(crate) async fn qnx_vm_forward_add(
        &self,
        Parameters(params): Parameters<AddParams>,
    ) -> Result<CallToolResult, ErrorData> {
        if let Some(problem) = add_problem(&params) {
            return refusal(problem);
        }
        let mut rest = Vec::new();
        if let Some(port) = params.host_port {
            rest.extend(["--host-port".to_owned(), port.to_string()]);
        }
        rest.push(params.guest_port.to_string());
        self.forward_call::<ForwardAdded>("vm forward add", words("add", rest))
            .await
    }

    /// Lists the port forwards: each one's port on the Mac, port on QNX, `url`, and `state`
    /// (`active`, open now; `waiting`, for `qnx_vm_start`; `failed`, with the `error`). Not
    /// read-only: with the VM running it first re-opens every saved forward that isn't open (its
    /// SSH connection ended, or an add was interrupted), starting a new SSH connection to the VM
    /// if needed, and closes forwards that aren't saved. Works with the VM stopped. A second.
    #[tool(
        name = "qnx_vm_forward_list",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<NoParams>(),
        output_schema = schema::output::<ForwardReply<ForwardList>>()
    )]
    pub(crate) async fn qnx_vm_forward_list(
        &self,
        Parameters(NoParams {}): Parameters<NoParams>,
    ) -> Result<CallToolResult, ErrorData> {
        self.forward_call::<ForwardList>("vm forward list", words("list", []))
            .await
    }

    /// Removes port forwards: give `host_ports` (their ports on the Mac) or `all: true`. Their
    /// ports on the Mac close at once, which it checks. If one stays open the call fails, and
    /// `removed` still lists the ones it did remove. A second.
    #[tool(
        name = "qnx_vm_forward_remove",
        annotations(read_only_hint = false, destructive_hint = true, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<RemoveParams>(),
        output_schema = schema::output::<ForwardReply<ForwardRemoved>>()
    )]
    pub(crate) async fn qnx_vm_forward_remove(
        &self,
        Parameters(params): Parameters<RemoveParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let rest = match (params.host_ports, params.all) {
            (Some(ports), false) => {
                if ports.is_empty() || ports.len() > REMOVE_PORTS_MAX {
                    return refusal(format!(
                        "host_ports must have 1 to {REMOVE_PORTS_MAX} ports, as qnx_vm_forward_list shows them."
                    ));
                }
                if ports.contains(&0) {
                    return refusal("host_ports are from 1 to 65535: 0 is no forward's port.");
                }
                ports.iter().map(u16::to_string).collect()
            }
            (None, true) => vec!["--all".to_owned()],
            _ => return refusal("Give one of host_ports or all: true."),
        };
        self.forward_call::<ForwardRemoved>("vm forward rm", words("rm", rest))
            .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn add_refuses_ports_macos_keeps_from_users() {
        let params = |guest_port, host_port| AddParams {
            guest_port,
            host_port,
        };
        assert!(add_problem(&params(80, None)).is_none());
        assert!(add_problem(&params(8080, Some(0))).is_none());
        assert!(add_problem(&params(8080, Some(1024))).is_none());
        assert!(add_problem(&params(8080, Some(1023))).is_some());
        assert!(add_problem(&params(0, None)).is_some());
    }

    #[test]
    fn the_command_line_ends_with_the_ports() {
        assert_eq!(
            words(
                "add",
                ["--host-port".to_owned(), "0".to_owned(), "80".to_owned()]
            ),
            ["vm", "forward", "add", "--json", "--host-port", "0", "80"]
        );
    }
}
