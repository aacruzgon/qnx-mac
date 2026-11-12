//! The `--json` results of `qnx-mac vm serial` and `qnx-mac serial`, read into typed values as
//! [`crate::cli`] reads the others: the golden files `serial-*.json` in `mcp/tests/golden/` are
//! parsed with these types, so a renamed or retyped field fails a test. A failure is
//! `{"ok": false, "error": ...}`. [`parse`] reads either into a [`SerialReply`], which is also what
//! the tools return, so that a failure has the same fields as a success.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::cli::CliError;

/// A serial command's result as the tools return it: `ok`, qnx-mac's `error` when it couldn't do
/// it, and the command's own fields when it could.
#[derive(Debug, Clone, PartialEq, Serialize, JsonSchema)]
pub struct SerialReply<T> {
    /// Whether qnx-mac did it.
    pub ok: bool,
    /// Why it couldn't, in qnx-mac's words: a port or device in use (naming the holder), a device
    /// that doesn't exist or another program has open, the VM not running.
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

/// Reads a serial command's JSON: its fields if `ok` is true (each one required as the type says),
/// else its error.
pub fn parse<T: serde::de::DeserializeOwned>(
    command: &'static str,
    line: &[u8],
) -> Result<SerialReply<T>, CliError> {
    let bad = |source| CliError::BadResult { command, source };
    let value: serde_json::Value = serde_json::from_slice(line).map_err(bad)?;
    let status: Status = serde_json::from_value(value.clone()).map_err(bad)?;
    if status.ok {
        Ok(SerialReply {
            ok: true,
            error: None,
            result: Some(serde_json::from_value(value).map_err(bad)?),
        })
    } else {
        Ok(SerialReply {
            ok: false,
            error: status.error,
            result: None,
        })
    }
}

/// The kind of a port in the VM.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum PortKind {
    /// `/dev/ser2`: QEMU's second PL011, driven by `devc-serpl011`; drops bytes above about 100 KB/s.
    Uart,
    /// `/dev/ser3` to `/dev/ser8`: virtio consoles, lossless, driven by `devc-virtio`.
    Virtio,
}

/// What holds a port.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum PortMode {
    /// A Mac serial device, bridged.
    Bridge,
    /// A recording, played back.
    Replay,
}

/// A bridged device's state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum DeviceState {
    /// Open: bytes flow.
    Open,
    /// Unplugged: the bridge opens it again when it is back; bytes for it are dropped and counted.
    Waiting,
    /// Closed: the bridge has ended.
    Closed,
}

/// How a replay plays.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum ReplayMode {
    /// In real time, or faster or slower by `speed`.
    Speed,
    /// As fast as QNX reads it.
    Max,
    /// A step at a time, with `qnx_serial_step`.
    Step,
}

/// Where a replay is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum ReplayState {
    /// Sending packets as they are due.
    Playing,
    /// Waiting for `qnx_serial_step`.
    WaitingForStep,
    /// Held back: the program in QNX isn't reading the port. Nothing is dropped.
    Stalled,
    /// Every packet sent; still recording what the program writes, until `qnx_serial_detach`.
    Capturing,
    /// Every packet sent.
    Finished,
    /// Ended (detached, or the VM went away).
    Ended,
}

/// Whether the VM is up, for `vm serial list`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum SerialVm {
    /// Running: its ports are listed.
    Running,
    /// Not running: no ports.
    Stopped,
}

/// The bytes a bridge has moved, and what it dropped.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct Counters {
    /// Bytes from the device delivered to QNX.
    pub bytes_to_vm: u64,
    /// Bytes from QNX delivered to the device.
    pub bytes_to_device: u64,
    /// Bytes from the device dropped because the program in QNX didn't read them (256 KiB are kept).
    pub dropped_to_vm: u64,
    /// Bytes from QNX dropped while the device was unplugged.
    pub dropped_to_device: u64,
    /// How many times the device came back after being unplugged.
    pub reopens: u64,
}

/// A replay's progress, in `vm serial list` and `detach`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct ReplayProgress {
    /// The recording.
    pub file: String,
    /// Packets written into the port.
    pub sent_packets: u64,
    /// Bytes written into the port.
    pub sent_bytes: u64,
    /// Packets still to send in this pass.
    #[serde(default)]
    pub remaining_packets: Option<u64>,
    /// How late the latest packet was, at worst, in milliseconds.
    pub late_ms_max: f64,
    /// How long QNX held the replay back by not reading.
    pub stalled_seconds: f64,
    /// Passes completed, with `--loop`.
    #[serde(default)]
    pub loops: u64,
    /// The recording of what the program wrote back, if one was asked for.
    #[serde(default)]
    pub capture: Option<String>,
}

/// One of the VM's serial ports, in `vm serial list`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SerialPort {
    /// The port number, 2 to 8.
    pub port: u8,
    /// The device a program opens on QNX: `/dev/ser2` to `/dev/ser8`.
    pub guest_device: String,
    /// The driver's own name for it: `/dev/ser2`, or `/dev/vcon3` to `/dev/vcon8`.
    pub driver_device: String,
    /// `uart` or `virtio`.
    pub kind: PortKind,
    /// Whether a bridge or a replay holds it.
    pub attached: bool,
    /// What holds it.
    #[serde(default)]
    pub mode: Option<PortMode>,
    /// The helper's process id on the Mac.
    #[serde(default)]
    pub pid: Option<u32>,
    /// When it was attached (UTC).
    #[serde(default)]
    pub attached_at: Option<String>,
    /// A bridge's Mac device.
    #[serde(default)]
    pub device: Option<String>,
    /// A bridge's baud rate.
    #[serde(default)]
    pub baud: Option<u32>,
    /// A bridge's device state.
    #[serde(default)]
    pub device_state: Option<DeviceState>,
    /// A bridge's counters.
    #[serde(flatten)]
    pub counters: Option<Counters>,
    /// A bridge's last error, such as why the device went away.
    #[serde(default)]
    pub last_error: Option<String>,
    /// A bridge's recording.
    #[serde(default)]
    pub record: Option<String>,
    /// Why a bridge's recording, or a replay's capture, stopped being written (a full disk); the
    /// bridge or replay goes on. Absent or null while it is written.
    #[serde(default)]
    pub record_error: Option<String>,
    /// A replay's recording.
    #[serde(default)]
    pub file: Option<String>,
    /// The recording's interface a replay plays into this port.
    #[serde(default)]
    pub interface: Option<u32>,
    /// A replay's mode: `speed`, `max` or `step`.
    #[serde(default)]
    pub how: Option<ReplayMode>,
    /// A replay's speed factor.
    #[serde(default)]
    pub speed: Option<f64>,
    /// A replay's state.
    #[serde(default)]
    pub state: Option<ReplayState>,
    /// Where a replay is, in recorded seconds from the recording's start.
    #[serde(default)]
    pub position_seconds: Option<f64>,
    /// A replay's packets sent.
    #[serde(default)]
    pub sent_packets: Option<u64>,
    /// A replay's bytes sent.
    #[serde(default)]
    pub sent_bytes: Option<u64>,
    /// A replay's packets still to send.
    #[serde(default)]
    pub remaining_packets: Option<u64>,
    /// A replay's worst lateness, in milliseconds.
    #[serde(default)]
    pub late_ms_max: Option<f64>,
    /// How long QNX held a replay back.
    #[serde(default)]
    pub stalled_seconds: Option<f64>,
    /// A replay's completed passes.
    #[serde(default)]
    pub loops: Option<u64>,
    /// A replay's capture of what the program wrote.
    #[serde(default)]
    pub capture: Option<String>,
    /// On a free port, the result of the replay that last ended on its own there.
    #[serde(default)]
    pub last_replay: Option<LastReplay>,
}

/// How a replay ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub enum ReplayEnd {
    /// It sent every packet.
    #[serde(rename = "finished")]
    Finished,
    /// `vm serial detach` stopped it.
    #[serde(rename = "detached")]
    Detached,
    /// The VM stopped.
    #[serde(rename = "the VM went away")]
    VmGone,
}

/// A replay that has ended, as its port remembers it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct LastReplay {
    /// The recording.
    pub file: String,
    /// The ports it played into.
    pub ports: Vec<u8>,
    /// How it ended.
    pub ended: ReplayEnd,
    /// Packets written into the ports.
    pub sent_packets: u64,
    /// Bytes written.
    pub sent_bytes: u64,
    /// Packets not sent.
    pub remaining_packets: u64,
    /// How late a packet was, at worst, in milliseconds.
    pub late_ms_max: f64,
    /// How long QNX held it back by not reading.
    pub stalled_seconds: f64,
    /// Passes completed, with `loop`.
    pub loops: u64,
    /// Why its capture stopped being written before the end, if it did.
    #[serde(default)]
    pub record_error: Option<String>,
    /// When it ended (UTC).
    pub finished_at: String,
}

/// A serial device on the Mac, in `vm serial list`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct MacDevice {
    /// Its path, `/dev/cu.*`.
    pub path: String,
    /// The port it is bridged to, if any.
    pub port: Option<u8>,
    /// For a USB device: whether its name comes from the chip's serial number, which follows it to
    /// any USB port (true), or from the USB port it is in (false).
    pub stable_name: Option<bool>,
}

/// `qnx-mac vm serial list --json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SerialList {
    /// Whether the VM is running.
    pub vm: SerialVm,
    /// The VM's ports; empty when it isn't running.
    pub ports: Vec<SerialPort>,
    /// The Mac's serial devices, none of them opened to list them.
    pub devices: Vec<MacDevice>,
}

/// `qnx-mac vm serial attach --json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SerialAttached {
    /// The port, 2 to 8.
    pub port: u8,
    /// The device a program opens on QNX.
    pub guest_device: String,
    /// The driver's own name for it.
    pub driver_device: String,
    /// `uart` or `virtio`.
    pub kind: PortKind,
    /// The Mac device.
    pub device: String,
    /// Its baud rate.
    pub baud: u32,
    /// The bridge's process id on the Mac.
    pub pid: u32,
    /// The recording, if one was asked for.
    pub record: Option<String>,
    /// Whether the board was reset after opening it.
    pub reset: bool,
    /// The device's state: `open`.
    pub device_state: DeviceState,
    /// When it was attached (UTC).
    pub attached_at: String,
    /// Things worth knowing, such as a device name that depends on its USB port.
    #[serde(default)]
    pub warnings: Vec<String>,
}

/// A port that `vm serial detach` freed.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct DetachedPort {
    /// The port.
    pub port: u8,
    /// What held it.
    pub mode: PortMode,
    /// A bridge's device.
    #[serde(default)]
    pub device: Option<String>,
    /// A bridge's counters.
    #[serde(flatten)]
    pub counters: Option<Counters>,
    /// A bridge's recording, now closed.
    #[serde(default)]
    pub record: Option<String>,
    /// Why the recording or capture stopped being written before the end (a full disk), if it did.
    #[serde(default)]
    pub record_error: Option<String>,
    /// A replay's result.
    #[serde(flatten)]
    pub replay: Option<ReplayProgress>,
}

/// `qnx-mac vm serial detach --json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SerialDetached {
    /// The ports freed; empty if nothing was attached.
    pub detached: Vec<DetachedPort>,
}

/// `qnx-mac vm serial reset --json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SerialReset {
    /// The port.
    pub port: u8,
    /// The device that was reset.
    pub device: String,
    /// Always true here.
    pub reset: bool,
}

/// Why `serial record` stopped.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum RecordStop {
    /// Its `--duration` passed.
    Duration,
    /// It was stopped (Ctrl-C, SIGTERM, a cancelled job).
    Signal,
}

/// A device in a `serial record` result.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct RecordedDevice {
    /// Its interface in the recording.
    pub index: u32,
    /// Its path.
    pub device: String,
    /// Its label.
    pub label: Option<String>,
    /// Its baud rate.
    pub baud: u32,
    /// Packets (reads) recorded.
    pub packets: u64,
    /// Bytes recorded.
    pub bytes: u64,
    /// How many times it came back after being unplugged.
    pub reopens: u64,
}

/// `qnx-mac serial record --json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SerialRecorded {
    /// The recording.
    pub output: String,
    /// How long it recorded.
    pub seconds: f64,
    /// Why it stopped.
    pub stopped_by: RecordStop,
    /// Why the recording stopped early, such as a full disk.
    pub error: Option<String>,
    /// The devices.
    pub interfaces: Vec<RecordedDevice>,
}

/// An interface (a device) in `serial info`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct RecordingInterface {
    /// Its index, for `interface` and `map` in `qnx_serial_replay`.
    pub index: u32,
    /// The device it recorded.
    pub device: Option<String>,
    /// Its label.
    pub label: Option<String>,
    /// Its baud rate.
    pub baud: Option<u64>,
    /// Its pcapng link type (147 for qnx-mac's recordings).
    pub link_type: u32,
    /// Packets from the device: what a replay plays.
    pub packets_from_device: u64,
    /// Bytes from the device.
    pub bytes_from_device: u64,
    /// Packets to the device: what a program wrote at recording time.
    pub packets_to_device: u64,
    /// Bytes to the device.
    pub bytes_to_device: u64,
    /// Its first packet, in seconds from the recording's start.
    pub first_seconds: Option<f64>,
    /// Its last packet.
    pub last_seconds: Option<f64>,
}

/// An event in a recording.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct RecordingEvent {
    /// The interface.
    pub interface: u32,
    /// When, in seconds from the recording's start.
    pub seconds: f64,
    /// `device gone`, `device back`, `reset` or `recording stopped`.
    pub event: Option<String>,
    /// Packets dropped so far on the interface (`isb_ifdrop`): chunks read from the device or the
    /// VM that the bridge couldn't pass on, in whole or in part. Recordings made before qnx-mac
    /// counted packets here hold bytes.
    pub dropped: Option<u64>,
}

/// `qnx-mac serial info --json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SerialInfo {
    /// The recording.
    pub file: String,
    /// When it started (UTC), or null with no packets.
    pub start: Option<String>,
    /// Its span, in seconds.
    pub duration_seconds: f64,
    /// The command that recorded it.
    pub recorded_by: Option<String>,
    /// The program that wrote it.
    pub application: Option<String>,
    /// Its pcapng sections.
    pub sections: u32,
    /// Its interfaces (devices).
    pub interfaces: Vec<RecordingInterface>,
    /// Its events.
    pub events: Vec<RecordingEvent>,
    /// Blocks of kinds qnx-mac doesn't read, skipped.
    pub unknown_blocks: u64,
    /// Whether it was cut off (read up to its last whole block).
    pub truncated: bool,
    /// Blocks too short for what they say they hold (a packet longer than its block, an option
    /// running past it), skipped. Absent from older qnx-mac versions.
    #[serde(default)]
    pub corrupt_blocks: u64,
}

/// A port a replay plays into.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ReplayPort {
    /// The port.
    pub port: u8,
    /// The device a program opens on QNX.
    pub guest_device: String,
    /// The recording's interface played into it.
    pub interface: u32,
    /// The device it recorded.
    pub device: Option<String>,
    /// Its label.
    pub label: Option<String>,
    /// Packets to play.
    pub packets: u64,
    /// Bytes to play.
    pub bytes: u64,
}

/// `qnx-mac vm serial replay --json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SerialReplay {
    /// The recording.
    pub file: String,
    /// The ports and what goes into each.
    pub ports: Vec<ReplayPort>,
    /// `speed`, `max` or `step`.
    pub mode: ReplayMode,
    /// The speed factor, for `speed`.
    pub speed: Option<f64>,
    /// The part played, in recorded seconds.
    pub duration_seconds: f64,
    /// Where the part starts, in seconds from the recording's start.
    pub from_seconds: f64,
    /// Where it ends.
    pub to_seconds: Option<f64>,
    /// Whether it repeats.
    #[serde(rename = "loop")]
    pub repeat: bool,
    /// Packets to play in a pass.
    pub packets: u64,
    /// The replay's process id on the Mac.
    pub pid: u32,
    /// The recording of what the program writes back, if asked for.
    pub capture: Option<String>,
    /// When it started (UTC).
    pub attached_at: String,
}

/// `qnx-mac vm serial step --json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SerialStep {
    /// The port.
    pub port: u8,
    /// Packets this step sent.
    pub sent_packets: u64,
    /// Bytes this step sent.
    pub sent_bytes: u64,
    /// Where the replay is now, in recorded seconds from the recording's start.
    pub position_seconds: f64,
    /// Packets left.
    pub remaining_packets: u64,
    /// Whether the replay has sent everything.
    pub done: bool,
}
