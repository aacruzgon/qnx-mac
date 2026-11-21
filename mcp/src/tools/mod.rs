//! The tools: their parameters, their outputs, and how qnx-mac's results become them.
//!
//! One module per family. Each parameters type refuses unknown fields and documents every field,
//! which the model reads as the schema's descriptions; each output type is an object whose fields
//! name themselves, since clients that show only text show the same JSON (docs/mcp.md, "Tool
//! conventions").

pub mod advice;
pub mod build;
pub mod cargo;
pub mod core;
pub mod coverage;
pub mod debug;
pub mod forward;
pub mod jobs;
pub mod log;
pub mod project;
pub mod run;
pub mod serial;
pub mod setup;
pub mod trace;
pub mod vm;

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::cli::{VmState, VmStatus};
use crate::ids::JobId;
use crate::jobs::{JobKind, JobState, JobView};
use crate::limits;

/// A tool without parameters.
#[derive(Debug, Clone, Default, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct NoParams {}

/// `wait_seconds` when it isn't given.
pub const fn default_wait() -> u64 {
    limits::WAIT_DEFAULT_SECONDS
}

/// A value out of its range, checked again after the schema.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{name} must be from {min} to {max}, not {value}")]
pub struct RangeError {
    /// The parameter.
    pub name: &'static str,
    /// The value given.
    pub value: u64,
    /// The least allowed.
    pub min: u64,
    /// The most allowed.
    pub max: u64,
}

/// Checks a number against its range.
pub fn in_range(name: &'static str, value: u64, min: u64, max: u64) -> Result<u64, RangeError> {
    if (min..=max).contains(&value) {
        Ok(value)
    } else {
        Err(RangeError {
            name,
            value,
            min,
            max,
        })
    }
}

/// The reply of every tool that starts or waits on a job.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct JobReply<R> {
    /// The job's id: pass it to `qnx_job_wait` while `state` is `running`, or to `qnx_job_cancel`.
    pub job: JobId,
    /// What the job does: `run`, `build`, `vm_start`, `cargo_build`, `cargo_test`, `serial_record`
    /// or `trace`.
    pub kind: JobKind,
    /// `running` (call `qnx_job_wait`), `finished` or `cancelled`.
    pub state: JobState,
    /// How long the job has run, or ran.
    pub elapsed_seconds: f64,
    /// What the job is doing while it runs, such as "booting QNX".
    pub activity: Option<String>,
    /// The result, once the job has finished or was cancelled; null while it runs.
    pub result: Option<R>,
    /// Why there is no result, when qnx-mac stopped without printing one.
    pub error: Option<String>,
}

impl<R> JobReply<R> {
    /// The reply for a job, with its result made by `result`.
    pub fn new(view: &JobView, result: Option<R>, error: Option<String>) -> Self {
        Self {
            job: view.id,
            kind: view.kind,
            state: view.state,
            elapsed_seconds: round_seconds(view.elapsed.as_secs_f64()),
            activity: view.activity.map(str::to_owned),
            result,
            error,
        }
    }
}

/// Seconds to one decimal, for reports.
pub fn round_seconds(seconds: f64) -> f64 {
    (seconds * 10.0).round() / 10.0
}

/// The persistent VM, as the tools show it: its SSH port, user, key and known-hosts paths are left
/// out, since the tools are the way in.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct VmView {
    /// `stopped`, `starting`, `running` or `unhealthy` (QEMU runs but SSH doesn't answer:
    /// `qnx_vm_stop`, then `qnx_vm_start`).
    pub state: VmState,
    /// Whether it is running and answering.
    pub healthy: bool,
    /// Its QEMU's process id.
    pub pid: Option<u32>,
    /// QNX's console log on the Mac, worth reading when the VM fails.
    pub console: Option<String>,
    /// Whether its image is out of date: `qnx_vm_stop` and `qnx_vm_start` rebuild it.
    pub image_stale: bool,
    /// The port forwards (`qnx_vm_forward_add`) and their state: `active`, `waiting` or `failed`.
    pub forwards: Vec<crate::forward::Forward>,
}

impl From<&VmStatus> for VmView {
    fn from(status: &VmStatus) -> Self {
        Self {
            state: status.state,
            healthy: status.healthy,
            pid: status.pid,
            console: (status.state != VmState::Stopped).then(|| status.console.clone()),
            image_stale: status.image_stale,
            forwards: status.forwards.clone(),
        }
    }
}

/// Tool metadata that lets Claude Code show a long result inline (up to 500,000 characters)
/// instead of saving text over 50,000 characters to a file.
pub fn large_result_meta() -> rmcp::model::MetaObject {
    let mut meta = rmcp::model::JsonObject::new();
    meta.insert(
        "anthropic/maxResultSizeChars".into(),
        serde_json::Value::from(500_000),
    );
    rmcp::model::MetaObject(meta)
}
