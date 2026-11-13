//! `qnx_job_wait` and `qnx_job_cancel`, and what every job tool shares: starting a job, waiting
//! for it with progress, and turning it into a reply.

use std::time::Duration;

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use tokio_util::sync::CancellationToken;

use super::build::BuildResult;
use super::cargo::CargoResult;
use super::run::RunResult;
use super::trace::TraceResult;
use super::vm::VmStartResult;
use super::{JobReply, advice, default_wait, in_range};
use crate::ids::JobId;
use crate::jobs::{JobError, JobReport, JobSpec, JobState, JobView};
use crate::limits;
use crate::schema;
use crate::server::{Outcome, Server, notify_progress, refusal, structured};

/// A job's result, whichever kind of job it is.
#[derive(Debug, Clone, Serialize, JsonSchema)]
#[serde(untagged)]
pub enum JobResult {
    /// A run's result (`kind` is `run`).
    Run(RunResult),
    /// A build's result (`kind` is `build`).
    Build(BuildResult),
    /// A VM start's result (`kind` is `vm_start`).
    VmStart(VmStartResult),
    /// A cargo build's or test's result (`kind` is `cargo_build` or `cargo_test`).
    Cargo(CargoResult),
    /// A serial recording's result (`kind` is `serial_record`).
    SerialRecord(crate::serial::SerialReply<crate::serial::SerialRecorded>),
    /// A trace's result (`kind` is `trace`).
    Trace(Box<TraceResult>),
}

/// A job's result for the model, and whether qnx-mac failed to carry it out.
pub fn present(view: &JobView) -> (Option<JobResult>, Option<String>, Outcome) {
    let Some(outcome) = &view.outcome else {
        return (None, None, Outcome::Done);
    };
    match &outcome.report {
        Ok(JobReport::Run(report)) => {
            let failed = matches!(report.exit_code, 125 | 126);
            let result = RunResult::new(report, view.output_limit);
            (
                Some(JobResult::Run(result)),
                None,
                if failed {
                    Outcome::Failed
                } else {
                    Outcome::Done
                },
            )
        }
        Ok(JobReport::Build(report)) => (
            Some(JobResult::Build(BuildResult::new(report))),
            None,
            Outcome::Done,
        ),
        Ok(JobReport::VmStart(start)) => {
            let result = VmStartResult::new(start);
            let failed = !result.ok;
            (
                Some(JobResult::VmStart(result)),
                None,
                if failed {
                    Outcome::Failed
                } else {
                    Outcome::Done
                },
            )
        }
        Ok(JobReport::Cargo(report)) => {
            // 126: qnx-mac refused before cargo ran. A failed build or failed tests are results.
            let failed = report.exit_code == 126;
            (
                Some(JobResult::Cargo(CargoResult::new(
                    report,
                    view.output_limit,
                ))),
                None,
                if failed {
                    Outcome::Failed
                } else {
                    Outcome::Done
                },
            )
        }
        Ok(JobReport::Trace(report)) => {
            // 125 and 126: the VM went away, or qnx-mac couldn't make the trace (refused before the
            // program started, or the program ran but its trace failed). Anything else is the
            // program's own status, with its trace.
            let failed = matches!(report.run.exit_code, 125 | 126);
            (
                Some(JobResult::Trace(Box::new(TraceResult::new(
                    report,
                    view.output_limit,
                )))),
                None,
                if failed {
                    Outcome::Failed
                } else {
                    Outcome::Done
                },
            )
        }
        Ok(JobReport::SerialRecord(reply)) => (
            Some(JobResult::SerialRecord(reply.clone())),
            None,
            if reply.ok {
                Outcome::Done
            } else {
                Outcome::Failed
            },
        ),
        // A job cancelled before qnx-mac reported anything did what was asked.
        Err(error @ (JobError::CancelledBeforeStart | JobError::CancelledWithoutResult { .. })) => {
            (None, Some(advice::job(error)), Outcome::Done)
        }
        Err(error) => (None, Some(advice::job(error)), Outcome::Failed),
    }
}

/// The reply for a job of any kind.
pub fn reply(view: &JobView) -> Result<CallToolResult, ErrorData> {
    let (result, error, outcome) = present(view);
    structured(&JobReply::new(view, result, error), outcome)
}

/// Starts a job and waits for it for `wait`, sending progress. If the client cancels the call (or
/// drops it), the job is cancelled: the client has no job id yet, so stopping the work is the only
/// thing that makes sense (docs/mcp.md, "Cancellation").
pub async fn start_and_wait(
    server: &Server,
    spec: JobSpec,
    wait: Duration,
    context: &RequestContext<RoleServer>,
) -> Result<CallToolResult, ErrorData> {
    let jobs = &server.context().jobs;
    let id = match jobs.start(spec) {
        Ok(id) => id,
        Err(error) => return refusal(advice::start(&error)),
    };
    let guard = jobs.cancel_token(id).map(CancellationToken::drop_guard);
    let waited = tokio::select! {
        view = wait_with_progress(server, id, wait, context) => view,
        () = context.ct.cancelled() => {
            tracing::info!(job = %id, "the tool call was cancelled; cancelling its job");
            jobs.cancel(id).await
        }
    };
    if let Some(guard) = guard {
        let _token = guard.disarm();
    }
    match waited {
        Ok(view) => reply(&view),
        Err(error) => refusal(advice::lookup(&error)),
    }
}

/// Waits for a job for up to `wait`, with a progress notification every two seconds while it runs.
async fn wait_with_progress(
    server: &Server,
    id: JobId,
    wait: Duration,
    context: &RequestContext<RoleServer>,
) -> Result<JobView, crate::jobs::LookupError> {
    let jobs = &server.context().jobs;
    let deadline = tokio::time::Instant::now() + crate::deadline::budget(wait);
    loop {
        let left = deadline.saturating_duration_since(tokio::time::Instant::now());
        let view = jobs.wait(id, left.min(limits::PROGRESS_INTERVAL)).await?;
        if view.state != JobState::Running || tokio::time::Instant::now() >= deadline {
            return Ok(view);
        }
        notify_progress(context, view.elapsed, view.activity.unwrap_or("working")).await;
    }
}

/// `qnx_job_wait`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct JobWaitParams {
    /// The job id that `qnx_run`, `qnx_trace`, `qnx_build`, `qnx_vm_start`, `qnx_cargo_build`,
    /// `qnx_cargo_test` or `qnx_serial_record` returned.
    pub job: JobId,
    /// How long to wait for it to finish before returning it still running (1 to 45).
    #[serde(default = "default_wait")]
    #[schemars(range(min = 1, max = 45))]
    pub wait_seconds: u64,
}

/// `qnx_job_cancel`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct JobCancelParams {
    /// The job id that `qnx_run`, `qnx_trace`, `qnx_build`, `qnx_vm_start`, `qnx_cargo_build`,
    /// `qnx_cargo_test` or `qnx_serial_record` returned.
    pub job: JobId,
}

#[tool_router(router = job_tools, vis = "pub(crate)")]
impl Server {
    /// Waits for a job from `qnx_run`, `qnx_trace`, `qnx_build`, `qnx_vm_start`, `qnx_cargo_build` or `qnx_cargo_test`,
    /// for up to `wait_seconds`, and returns
    /// it: its result once state is finished, or state running, in which case call `qnx_job_wait`
    /// again. Waiting changes nothing about the job; to stop it, use `qnx_job_cancel`.
    #[tool(
        name = "qnx_job_wait",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<JobWaitParams>(),
        output_schema = schema::output::<JobReply<JobResult>>(),
        meta = super::large_result_meta()
    )]
    pub(crate) async fn qnx_job_wait(
        &self,
        Parameters(params): Parameters<JobWaitParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let seconds = match in_range(
            "wait_seconds",
            params.wait_seconds,
            1,
            limits::WAIT_MAX_SECONDS,
        ) {
            Ok(seconds) => seconds,
            Err(error) => return refusal(format!("{error}.")),
        };
        // A cancelled wait only stops waiting: the job goes on.
        let waited = tokio::select! {
            view = wait_with_progress(self, params.job, Duration::from_secs(seconds), &context) => view,
            () = context.ct.cancelled() => self.context().jobs.get(params.job),
        };
        match waited {
            Ok(view) => reply(&view),
            Err(error) => refusal(advice::lookup(&error)),
        }
    }

    /// Stops a job: qnx-mac gets SIGTERM, stops the program on QNX (or the boot or the build), and
    /// reports what it got so far, which this returns with state cancelled (it waits up to 15
    /// seconds for that). A job that has already finished is returned as it is.
    #[tool(
        name = "qnx_job_cancel",
        annotations(read_only_hint = false, destructive_hint = true, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<JobCancelParams>(),
        output_schema = schema::output::<JobReply<JobResult>>(),
        meta = super::large_result_meta()
    )]
    pub(crate) async fn qnx_job_cancel(
        &self,
        Parameters(params): Parameters<JobCancelParams>,
    ) -> Result<CallToolResult, ErrorData> {
        // A cancelled call still finishes the cancel: stopping halfway is worse.
        match self.context().jobs.cancel(params.job).await {
            Ok(view) => reply(&view),
            Err(error) => refusal(advice::lookup(&error)),
        }
    }
}
