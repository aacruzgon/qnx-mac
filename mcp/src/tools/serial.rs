//! The serial tools, listed only with `--allow-serial` since they reach the user's hardware:
//! `qnx_serial_list`, `qnx_serial_attach`, `qnx_serial_detach` and `qnx_serial_reset` bridge Mac
//! serial devices into the persistent VM's ports (`qnx-mac vm serial`); `qnx_serial_record`,
//! `qnx_serial_info`, `qnx_serial_replay` and `qnx_serial_step` record a device's traffic and play
//! it back (docs/design/serial-bridge.md, docs/design/replay.md).

use std::path::Path;
use std::time::Duration;

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;

use super::jobs::start_and_wait;
use super::{JobReply, NoParams, advice, default_wait, in_range};
use crate::cli::CliError;
use crate::jobs::{JobKind, JobSpec, Slot};
use crate::limits;
use crate::paths::Use;
use crate::schema;
use crate::serial::{
    ReplayState, SerialAttached, SerialDetached, SerialInfo, SerialList, SerialRecorded,
    SerialReplay, SerialReply, SerialReset, SerialStep,
};
use crate::server::{Outcome, Server, refusal, structured};

/// The lowest and highest baud rates qnx-mac takes.
const BAUD_MIN: u64 = 50;
const BAUD_MAX: u64 = 4_000_000;
/// The longest label for a device in a recording.
const LABEL_MAX_BYTES: usize = 200;
/// Devices `qnx_serial_record` takes at once.
const RECORD_DEVICES_MAX: usize = 8;
/// The longest recording, in seconds.
const RECORD_SECONDS_MAX: u64 = 3600;
/// Packets one step may send.
const STEP_PACKETS_MAX: u64 = 100_000;
/// How long a quick serial command may take: attach waits up to 5 s for its helper, detach up to
/// 3 s per port, and a step until its packets are in the port.
const SERIAL_COMMAND_TIMEOUT: Duration = Duration::from_secs(40);

/// `qnx_serial_attach`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct AttachParams {
    /// The Mac serial device, a `/dev/cu.*` path as `qnx_serial_list` shows it.
    #[schemars(regex(pattern = r"^/dev/cu\.[A-Za-z0-9._-]+$"))]
    pub device: String,
    /// The port in the VM, 2 to 8 (default: the first free one, `/dev/ser3` first and `/dev/ser2`,
    /// the UART, last).
    #[schemars(range(min = 2, max = 8))]
    pub port: Option<u8>,
    /// The device's baud rate, 50 to 4,000,000 (default 115200).
    #[schemars(range(min = 50, max = 4_000_000))]
    pub baud: Option<u64>,
    /// Record both directions to this file, a new `.pcapng` path inside a root.
    pub record_path: Option<String>,
    /// Reboot the board after opening it (ESP32-style boards, whose DTR and RTS drive reset), so
    /// that the program sees its start-up. Default false: the control lines aren't touched.
    #[serde(default)]
    pub reset: bool,
}

/// A port, or a device, or every port.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct DetachParams {
    /// The port, 2 to 8.
    #[schemars(range(min = 2, max = 8))]
    pub port: Option<u8>,
    /// Or the Mac device bridged to a port.
    #[schemars(regex(pattern = r"^/dev/cu\.[A-Za-z0-9._-]+$"))]
    pub device: Option<String>,
    /// Or true for every port.
    #[serde(default)]
    pub all: bool,
}

/// A port, or a device.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct ResetParams {
    /// The port, 2 to 8.
    #[schemars(range(min = 2, max = 8))]
    pub port: Option<u8>,
    /// Or the Mac device bridged to a port.
    #[schemars(regex(pattern = r"^/dev/cu\.[A-Za-z0-9._-]+$"))]
    pub device: Option<String>,
}

/// `qnx_serial_record`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct RecordParams {
    /// The Mac serial devices, 1 to 8 `/dev/cu.*` paths. Nothing is written to them.
    pub devices: Vec<String>,
    /// The recording, a new `.pcapng` path inside a root.
    pub output: String,
    /// Their baud rate, 50 to 4,000,000 (default 115200).
    #[schemars(range(min = 50, max = 4_000_000))]
    pub baud: Option<u64>,
    /// How long to record, 1 to 3600 seconds.
    #[schemars(range(min = 1, max = 3600))]
    pub duration_seconds: u64,
    /// A label for each device, in order, kept in the recording (at most 200 bytes each).
    pub labels: Option<Vec<String>>,
    /// How long this call waits before returning a running job for `qnx_job_wait` (0 to 45).
    #[serde(default = "default_wait")]
    #[schemars(range(min = 0, max = 45))]
    pub wait_seconds: u64,
}

/// `qnx_serial_info`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct InfoParams {
    /// The recording, a `.pcapng` file inside a root.
    pub file: String,
}

/// A recording's interface played into a port.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct Mapping {
    /// The interface: its index, device path or label, as `qnx_serial_info` shows them.
    pub interface: String,
    /// The port, 2 to 8.
    #[schemars(range(min = 2, max = 8))]
    pub port: u8,
}

/// `qnx_serial_replay`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct ReplayParams {
    /// The recording, a `.pcapng` file inside a root.
    pub file: String,
    /// The port, 2 to 8 (default: the first free one).
    #[schemars(range(min = 2, max = 8))]
    pub port: Option<u8>,
    /// Several interfaces into several ports, on one clock, instead of `port` and `interface`.
    pub map: Option<Vec<Mapping>>,
    /// The interface, if the recording has several: its index, device path or label.
    pub interface: Option<String>,
    /// Play faster or slower than recorded, 0.01 to 1000 (default 1, real time).
    pub speed: Option<f64>,
    /// Play as fast as QNX reads.
    #[serde(default)]
    pub max: bool,
    /// Send nothing until `qnx_serial_step` asks.
    #[serde(default)]
    pub step: bool,
    /// Start this many seconds into the recording.
    pub from_seconds: Option<f64>,
    /// Stop this many seconds into it.
    pub to_seconds: Option<f64>,
    /// Play the part again and again, until `qnx_serial_detach`. In real time, each pass ends at
    /// `to_seconds`, or one average packet interval after its last packet; a part of one packet
    /// needs `to_seconds` or `max`.
    #[serde(default, rename = "loop")]
    pub repeat: bool,
    /// Record what the program writes back (and what was played) to this new `.pcapng` path inside
    /// a root; the replay then keeps the port until `qnx_serial_detach`.
    pub capture_path: Option<String>,
}

/// `qnx_serial_step`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct StepParams {
    /// The port of a replay started with `step: true`. With several ports (`map`), each goes at its
    /// own pace: only this port's packets are sent, and the result counts this port's alone.
    #[schemars(range(min = 2, max = 8))]
    pub port: u8,
    /// Send this many packets, 1 to 100,000 (default 1).
    #[schemars(range(min = 1, max = 100_000))]
    pub packets: Option<u64>,
    /// Or this many seconds of the recording.
    pub seconds: Option<f64>,
}

/// Why a parameter was refused, as a sentence for the model.
fn device_problem(device: &str) -> Option<String> {
    let name = device.strip_prefix("/dev/cu.").unwrap_or_default();
    (name.is_empty()
        || !name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-')))
    .then(|| {
        format!(
            "{device} isn't a Mac serial device: give a /dev/cu.* path as qnx_serial_list shows it."
        )
    })
}

fn port_problem(port: u8) -> Option<String> {
    (!(2..=8).contains(&port)).then(|| format!("port must be from 2 to 8, not {port}."))
}

fn seconds_problem(name: &str, value: f64, min: f64, max: f64) -> Option<String> {
    (!(value.is_finite() && value >= min && value <= max))
        .then(|| format!("{name} must be from {min} to {max}, not {value}."))
}

/// A number for qnx-mac's command line.
fn number(value: f64) -> String {
    format!("{value}")
}

/// Whether a path names a `.pcapng` file.
fn is_pcapng(path: &Path) -> bool {
    path.extension()
        .is_some_and(|extension| extension == "pcapng")
}

impl Server {
    /// A recording path from the model: inside a root, `.pcapng`, and new, or the refusal's text.
    fn new_recording(&self, what: &'static str, path: &str) -> Result<String, String> {
        let roots = &self.context().roots;
        let checked = roots
            .check(what, path, None, Use::MayNotExist)
            .map_err(|error| advice::path(&error, roots))?;
        if !is_pcapng(&checked) {
            return Err(format!(
                "{what} must be a .pcapng file, not {}.",
                checked.display()
            ));
        }
        if checked.exists() {
            return Err(format!(
                "{} already exists: give the recording another name.",
                checked.display()
            ));
        }
        Ok(checked.display().to_string())
    }

    /// An existing recording from the model, or the refusal's text.
    fn recording(&self, path: &str) -> Result<String, String> {
        let roots = &self.context().roots;
        let checked = roots
            .check("the recording", path, None, Use::ExistingFile)
            .map_err(|error| advice::path(&error, roots))?;
        if !is_pcapng(&checked) {
            return Err(format!(
                "the recording must be a .pcapng file, not {}.",
                checked.display()
            ));
        }
        Ok(checked.display().to_string())
    }

    /// Runs a serial command and returns its result, failed if qnx-mac said it couldn't.
    async fn serial_call<T>(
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
            .serial::<T>(command, args, SERIAL_COMMAND_TIMEOUT)
            .await
        {
            Ok(reply) => answer(&reply),
            Err(error) => refusal(advice::cli(&error)),
        }
    }
}

/// A serial command's reply as the tool's result: done, or failed with qnx-mac's error.
fn answer<T: serde::Serialize>(reply: &SerialReply<T>) -> Result<CallToolResult, ErrorData> {
    let outcome = if reply.ok {
        Outcome::Done
    } else {
        Outcome::Failed
    };
    structured(reply, outcome)
}

/// What to say when a step didn't finish in time. Trying again would only queue more packets, so
/// say why it is slow: a replay that is stalled is held back by a program in QNX that isn't reading
/// the port; otherwise its packets are still going in.
fn step_timeout_advice(error: &CliError, port: u8, list: Option<&SerialList>) -> String {
    let state = list
        .and_then(|list| list.ports.iter().find(|entry| entry.port == port))
        .and_then(|entry| entry.state);
    if state == Some(ReplayState::Stalled) {
        format!(
            "{error}: the replay into port {port} is stalled, because the program in QNX isn't \
             reading /dev/ser{port}; the step's packets stay queued and go in when it reads. Don't \
             step again: start or fix the program that reads the port, then check qnx_serial_list."
        )
    } else {
        format!(
            "{error}: the step's packets are still going in. Don't step again yet: check \
             qnx_serial_list, and step once port {port}'s state is waiting_for_step."
        )
    }
}

/// The words of a `vm serial` command line, `--json` included.
fn words(command: &[&str]) -> Vec<String> {
    let mut args: Vec<String> = command.iter().map(|word| (*word).to_owned()).collect();
    args.push("--json".to_owned());
    args
}

#[tool_router(router = serial_tools, vis = "pub(crate)")]
impl Server {
    /// Lists the persistent VM's serial ports (`/dev/ser2`, a UART, and `/dev/ser3` to `/dev/ser8`,
    /// virtio ports) with what is bridged or replaying on each and its byte counts, and the Mac's
    /// serial devices (`/dev/cu.*`), none of them opened. Works with the VM stopped (no ports then).
    /// A second.
    #[tool(
        name = "qnx_serial_list",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<NoParams>(),
        output_schema = schema::output::<SerialReply<SerialList>>()
    )]
    pub(crate) async fn qnx_serial_list(
        &self,
        Parameters(NoParams {}): Parameters<NoParams>,
    ) -> Result<CallToolResult, ErrorData> {
        self.serial_call::<SerialList>("vm serial list", words(&["vm", "serial", "list"]))
            .await
    }

    /// Bridges a Mac serial device (a board on USB, `/dev/cu.*`) to a serial port in the persistent
    /// VM, where a program opens `guest_device` (such as `/dev/ser3`) as on hardware; it must set raw
    /// mode itself, and the baud rate is the Mac side's (`baud`). The bridge runs until
    /// `qnx_serial_detach` or `qnx_vm_stop`, survives unplugging, and keeps other programs off the
    /// device. Needs the VM running. A second.
    #[tool(
        name = "qnx_serial_attach",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<AttachParams>(),
        output_schema = schema::output::<SerialReply<SerialAttached>>()
    )]
    pub(crate) async fn qnx_serial_attach(
        &self,
        Parameters(params): Parameters<AttachParams>,
    ) -> Result<CallToolResult, ErrorData> {
        if let Some(problem) =
            device_problem(&params.device).or_else(|| params.port.and_then(port_problem))
        {
            return refusal(problem);
        }
        if let Some(baud) = params.baud
            && let Err(error) = in_range("baud", baud, BAUD_MIN, BAUD_MAX)
        {
            return refusal(format!("{error}."));
        }
        if !self.vm_running() {
            return refusal(advice::NO_VM);
        }
        let mut args = words(&["vm", "serial", "attach"]);
        args.push(params.device);
        if let Some(port) = params.port {
            args.extend(["--port".to_owned(), port.to_string()]);
        }
        if let Some(baud) = params.baud {
            args.extend(["--baud".to_owned(), baud.to_string()]);
        }
        if let Some(path) = &params.record_path {
            match self.new_recording("record_path", path) {
                Ok(path) => args.extend(["--record".to_owned(), path]),
                Err(problem) => return refusal(problem),
            }
        }
        if params.reset {
            args.push("--reset".to_owned());
        }
        self.serial_call::<SerialAttached>("vm serial attach", args)
            .await
    }

    /// Stops a bridge or a replay: give `port`, `device`, or `all: true`. The result has each
    /// port's byte counts, or a replay's result; detaching a free port gives an empty list. A
    /// recording or capture is closed. A few seconds at most.
    #[tool(
        name = "qnx_serial_detach",
        annotations(read_only_hint = false, destructive_hint = true, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<DetachParams>(),
        output_schema = schema::output::<SerialReply<SerialDetached>>()
    )]
    pub(crate) async fn qnx_serial_detach(
        &self,
        Parameters(params): Parameters<DetachParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let mut args = words(&["vm", "serial", "detach"]);
        match (params.port, params.device, params.all) {
            (Some(port), None, false) => {
                if let Some(problem) = port_problem(port) {
                    return refusal(problem);
                }
                args.push(port.to_string());
            }
            (None, Some(device), false) => {
                if let Some(problem) = device_problem(&device) {
                    return refusal(problem);
                }
                args.push(device);
            }
            (None, None, true) => args.push("--all".to_owned()),
            _ => return refusal("Give one of port, device or all: true."),
        }
        self.serial_call::<SerialDetached>("vm serial detach", args)
            .await
    }

    /// Reboots the board bridged to a port (ESP32-style boards, whose DTR and RTS drive reset:
    /// DTR off for 100 ms, then RTS off, then both on), without detaching it, so that the program
    /// in QNX sees the board start up again. Give `port` or `device`. Needs the VM running.
    #[tool(
        name = "qnx_serial_reset",
        annotations(read_only_hint = false, destructive_hint = true, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<ResetParams>(),
        output_schema = schema::output::<SerialReply<SerialReset>>()
    )]
    pub(crate) async fn qnx_serial_reset(
        &self,
        Parameters(params): Parameters<ResetParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let mut args = words(&["vm", "serial", "reset"]);
        match (params.port, params.device) {
            (Some(port), None) => {
                if let Some(problem) = port_problem(port) {
                    return refusal(problem);
                }
                args.push(port.to_string());
            }
            (None, Some(device)) => {
                if let Some(problem) = device_problem(&device) {
                    return refusal(problem);
                }
                args.push(device);
            }
            _ => return refusal("Give one of port or device."),
        }
        if !self.vm_running() {
            return refusal(advice::NO_VM);
        }
        self.serial_call::<SerialReset>("vm serial reset", args)
            .await
    }

    /// Records what Mac serial devices send, without the VM, to a pcapng file for
    /// `qnx_serial_replay` later, for `duration_seconds`; nothing is written to them. Starts a job:
    /// while its state is running, call `qnx_job_wait`; `qnx_job_cancel` ends the recording early,
    /// keeping what was recorded.
    #[tool(
        name = "qnx_serial_record",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<RecordParams>(),
        output_schema = schema::output::<JobReply<SerialReply<SerialRecorded>>>()
    )]
    pub(crate) async fn qnx_serial_record(
        &self,
        Parameters(params): Parameters<RecordParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        if params.devices.is_empty() || params.devices.len() > RECORD_DEVICES_MAX {
            return refusal(format!(
                "devices must have 1 to {RECORD_DEVICES_MAX} /dev/cu.* paths."
            ));
        }
        if let Some(problem) = params
            .devices
            .iter()
            .find_map(|device| device_problem(device))
        {
            return refusal(problem);
        }
        let labels = params.labels.unwrap_or_default();
        if labels.len() > params.devices.len() {
            return refusal(
                "There are more labels than devices: labels name the devices in order.",
            );
        }
        if labels
            .iter()
            .any(|label| label.len() > LABEL_MAX_BYTES || label.chars().any(char::is_control))
        {
            return refusal(format!(
                "Each label must be at most {LABEL_MAX_BYTES} bytes, without control characters."
            ));
        }
        let checked = in_range(
            "duration_seconds",
            params.duration_seconds,
            1,
            RECORD_SECONDS_MAX,
        )
        .and_then(|seconds| {
            in_range(
                "wait_seconds",
                params.wait_seconds,
                0,
                limits::WAIT_MAX_SECONDS,
            )
            .map(|wait| (seconds, wait))
        })
        .and_then(|values| match params.baud {
            Some(baud) => in_range("baud", baud, BAUD_MIN, BAUD_MAX).map(|_| values),
            None => Ok(values),
        });
        let (seconds, wait) = match checked {
            Ok(values) => values,
            Err(error) => return refusal(format!("{error}.")),
        };
        let output = match self.new_recording("output", &params.output) {
            Ok(output) => output,
            Err(problem) => return refusal(problem),
        };
        let mut args = vec![
            "serial".to_owned(),
            "record".to_owned(),
            "--json".to_owned(),
            "--output".to_owned(),
            output.clone(),
            "--duration".to_owned(),
            seconds.to_string(),
        ];
        if let Some(baud) = params.baud {
            args.extend(["--baud".to_owned(), baud.to_string()]);
        }
        for label in labels {
            args.extend(["--label".to_owned(), label]);
        }
        args.extend(params.devices);
        let spec = JobSpec {
            kind: JobKind::SerialRecord,
            spawn: self.context().qnx_mac.command(args),
            program: Some(output),
            slot: Slot::None,
            activity: "recording serial devices",
            output_limit: 0,
        };
        start_and_wait(self, spec, Duration::from_secs(wait), &context).await
    }

    /// Says what a pcapng recording holds: its interfaces (devices, labels, baud rates) with
    /// packets and bytes each way, its start and span, and its events (unplugged, back, reset).
    /// Use it to choose `interface`, `map`, `from_seconds` and `to_seconds` for `qnx_serial_replay`.
    /// Needs no VM. A second.
    #[tool(
        name = "qnx_serial_info",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<InfoParams>(),
        output_schema = schema::output::<SerialReply<SerialInfo>>()
    )]
    pub(crate) async fn qnx_serial_info(
        &self,
        Parameters(params): Parameters<InfoParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let file = match self.recording(&params.file) {
            Ok(file) => file,
            Err(problem) => return refusal(problem),
        };
        let mut args = words(&["serial", "info"]);
        args.push(file);
        self.serial_call::<SerialInfo>("serial info", args).await
    }

    /// Plays what a recording's device sent into a port in the persistent VM, in the background:
    /// in real time (or `speed` faster or slower), as fast as QNX reads (`max`), or only when asked
    /// (`step`, then `qnx_serial_step`). Bytes are never dropped: a program that doesn't read holds
    /// the replay back. It ends after its last packet (with `capture_path`, at `qnx_serial_detach`).
    /// Then run the program under test with `qnx_run`. Needs the VM running.
    #[tool(
        name = "qnx_serial_replay",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<ReplayParams>(),
        output_schema = schema::output::<SerialReply<SerialReplay>>()
    )]
    pub(crate) async fn qnx_serial_replay(
        &self,
        Parameters(params): Parameters<ReplayParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let file = match self.recording(&params.file) {
            Ok(file) => file,
            Err(problem) => return refusal(problem),
        };
        let modes = usize::from(params.speed.is_some())
            + usize::from(params.max)
            + usize::from(params.step);
        if modes > 1 {
            return refusal("Give at most one of speed, max and step.");
        }
        let problem = params
            .speed
            .and_then(|speed| seconds_problem("speed", speed, 0.01, 1000.0))
            .or_else(|| {
                params
                    .from_seconds
                    .and_then(|from| seconds_problem("from_seconds", from, 0.0, 1e9))
            })
            .or_else(|| {
                params
                    .to_seconds
                    .and_then(|to| seconds_problem("to_seconds", to, 0.0, 1e9))
            })
            .or_else(|| params.port.and_then(port_problem));
        if let Some(problem) = problem {
            return refusal(problem);
        }
        let mut args = words(&["vm", "serial", "replay"]);
        args.push(file);
        if let Some(map) = &params.map {
            if params.port.is_some() || params.interface.is_some() {
                return refusal("Give map, or port and interface, not both.");
            }
            if map.is_empty() || map.len() > 7 {
                return refusal("map must have 1 to 7 entries.");
            }
            for mapping in map {
                if let Some(problem) = port_problem(mapping.port) {
                    return refusal(problem);
                }
                if mapping.interface.is_empty()
                    || mapping.interface.contains('=')
                    || mapping.interface.chars().any(char::is_control)
                {
                    return refusal(
                        "Each map entry's interface is an index, a device path or a label, without = or control characters.",
                    );
                }
                args.extend([
                    "--map".to_owned(),
                    format!("{}={}", mapping.interface, mapping.port),
                ]);
            }
        }
        if let Some(port) = params.port {
            args.extend(["--port".to_owned(), port.to_string()]);
        }
        if let Some(interface) = &params.interface {
            if interface.chars().any(char::is_control) {
                return refusal("interface has a control character.");
            }
            args.extend(["--interface".to_owned(), interface.clone()]);
        }
        if let Some(speed) = params.speed {
            args.extend(["--speed".to_owned(), number(speed)]);
        }
        if params.max {
            args.push("--max".to_owned());
        }
        if params.step {
            args.push("--step".to_owned());
        }
        if let Some(from) = params.from_seconds {
            args.extend(["--from".to_owned(), number(from)]);
        }
        if let Some(to) = params.to_seconds {
            args.extend(["--to".to_owned(), number(to)]);
        }
        if params.repeat {
            args.push("--loop".to_owned());
        }
        if let Some(path) = &params.capture_path {
            match self.new_recording("capture_path", path) {
                Ok(path) => args.extend(["--capture".to_owned(), path]),
                Err(problem) => return refusal(problem),
            }
        }
        if !self.vm_running() {
            return refusal(advice::NO_VM);
        }
        self.serial_call::<SerialReplay>("vm serial replay", args)
            .await
    }

    /// Advances a replay started with `step: true`: the next packet, `packets` packets, or
    /// `seconds` of the recording, and returns once they are in the port, with where the replay is
    /// and how many packets are left. Read the program's output after each step.
    #[tool(
        name = "qnx_serial_step",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<StepParams>(),
        output_schema = schema::output::<SerialReply<SerialStep>>()
    )]
    pub(crate) async fn qnx_serial_step(
        &self,
        Parameters(params): Parameters<StepParams>,
    ) -> Result<CallToolResult, ErrorData> {
        if let Some(problem) = port_problem(params.port) {
            return refusal(problem);
        }
        let mut args = words(&["vm", "serial", "step"]);
        args.push(params.port.to_string());
        match (params.packets, params.seconds) {
            (Some(_), Some(_)) => return refusal("Give packets or seconds, not both."),
            (Some(packets), None) => {
                if let Err(error) = in_range("packets", packets, 1, STEP_PACKETS_MAX) {
                    return refusal(format!("{error}."));
                }
                args.extend(["--packets".to_owned(), packets.to_string()]);
            }
            (None, Some(seconds)) => {
                if let Some(problem) = seconds_problem("seconds", seconds, 0.000_001, 1e9) {
                    return refusal(problem);
                }
                args.extend(["--seconds".to_owned(), number(seconds)]);
            }
            (None, None) => {}
        }
        if !self.vm_running() {
            return refusal(advice::NO_VM);
        }
        let qnx_mac = &self.context().qnx_mac;
        match qnx_mac
            .serial::<SerialStep>("vm serial step", args, SERIAL_COMMAND_TIMEOUT)
            .await
        {
            Err(error @ CliError::TimedOut { .. }) => {
                let list = qnx_mac
                    .serial::<SerialList>(
                        "vm serial list",
                        words(&["vm", "serial", "list"]),
                        SERIAL_COMMAND_TIMEOUT,
                    )
                    .await
                    .ok()
                    .and_then(|reply| reply.result);
                refusal(step_timeout_advice(&error, params.port, list.as_ref()))
            }
            Err(error) => refusal(advice::cli(&error)),
            Ok(reply) => answer(&reply),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_cu_devices_are_taken() {
        assert_eq!(device_problem("/dev/cu.usbserial-01AB23CD"), None);
        for bad in [
            "/dev/tty.usbserial-1",
            "/dev/cu.",
            "/dev/cu.a b",
            "/dev/cu.a/../b",
            "/dev/cu.x\n",
            "/tmp/cu.x",
        ] {
            assert!(device_problem(bad).is_some(), "{bad:?} was taken");
        }
    }

    #[test]
    fn numbers_reach_qnx_mac_as_written() {
        assert_eq!(number(4.0), "4");
        assert_eq!(number(0.25), "0.25");
        assert!(seconds_problem("speed", 0.0, 0.01, 1000.0).is_some());
        assert!(seconds_problem("speed", f64::NAN, 0.01, 1000.0).is_some());
        assert_eq!(seconds_problem("speed", 4.0, 0.01, 1000.0), None);
    }

    #[test]
    fn a_step_that_times_out_says_why_instead_of_try_again() -> Result<(), serde_json::Error> {
        let error = CliError::TimedOut {
            command: "vm serial step",
            seconds: 40,
        };
        let list: SerialList = serde_json::from_str(
            r#"{"vm": "running", "devices": [], "ports": [{"port": 5, "guest_device": "/dev/ser5",
                "driver_device": "/dev/vcon5", "kind": "virtio", "attached": true, "mode": "replay",
                "file": "/r.pcapng", "state": "stalled"}]}"#,
        )?;
        let stalled = step_timeout_advice(&error, 5, Some(&list));
        assert!(
            stalled.contains("is stalled, because the program in QNX isn't reading /dev/ser5"),
            "{stalled}"
        );
        for advice in [stalled, step_timeout_advice(&error, 5, None)] {
            assert!(advice.contains("Don't step again"), "{advice}");
            assert!(!advice.contains("try again"), "{advice}");
        }
        Ok(())
    }
}
