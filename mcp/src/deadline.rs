//! Every tool call returns within [`limits::CALL_DEADLINE`] (docs/mcp.md, "No tool call lasts more
//! than 45 seconds").
//!
//! [`run`] gives each call a deadline, as a task-local value, and runs the tool in a task of its
//! own. What a tool waits on itself (a job, a debug session's stop, GDB's answer) ends
//! [`limits::CALL_REPLY_MARGIN`] before the deadline, through [`budget`] and [`reply_by`], so that
//! the tool can still say what is going on. Anything else that is still working at the deadline (a
//! `vm stop` behind a session's stop, a hung `docker info`) goes on in its task, which nothing
//! drops halfway, and the call returns a refusal that says so.

use std::future::Future;
use std::time::Duration;

use rmcp::ErrorData;
use rmcp::model::{CallToolResponse, CallToolResult, ContentBlock};
use tokio::time::Instant;

use crate::limits;

tokio::task_local! {
    static DEADLINE: Instant;
}

/// Runs a tool call within the deadline, starting now.
pub async fn run<F>(tool: String, work: F) -> Result<CallToolResponse, ErrorData>
where
    F: Future<Output = Result<CallToolResponse, ErrorData>> + Send + 'static,
{
    run_within(tool, limits::CALL_DEADLINE, work).await
}

async fn run_within<F>(
    tool: String,
    limit: Duration,
    work: F,
) -> Result<CallToolResponse, ErrorData>
where
    F: Future<Output = Result<CallToolResponse, ErrorData>> + Send + 'static,
{
    let deadline = Instant::now() + limit;
    let task = tokio::spawn(DEADLINE.scope(deadline, work));
    match tokio::time::timeout_at(deadline, task).await {
        Ok(Ok(result)) => result,
        Ok(Err(error)) => Err(ErrorData::internal_error(
            format!("{tool} failed inside the server: {error}"),
            None,
        )),
        Err(_) => {
            tracing::warn!(tool, "a tool call reached its deadline; its work goes on");
            Ok(CallToolResponse::from(CallToolResult::error(vec![
                ContentBlock::text(late(&tool)),
            ])))
        }
    }
}

/// What a call that reached its deadline says.
pub fn late(tool: &str) -> String {
    format!(
        "{tool} is still working after {} seconds, the most a call to this server lasts, and goes on in \
         the background. Call qnx_status to see where it is, then call {tool} again if you still need its \
         result.",
        limits::CALL_DEADLINE.as_secs()
    )
}

/// When a tool's own waits must end so that it can still reply: the deadline less the margin, or
/// `None` outside a call (unit tests, shutdown).
pub fn reply_by() -> Option<Instant> {
    DEADLINE
        .try_with(|deadline| *deadline)
        .ok()
        .map(|deadline| deadline - limits::CALL_REPLY_MARGIN)
}

/// `wanted`, shortened to what is left before [`reply_by`].
pub fn budget(wanted: Duration) -> Duration {
    match reply_by() {
        Some(at) => wanted.min(at.saturating_duration_since(Instant::now())),
        None => wanted,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_call_past_its_deadline_returns_and_its_work_goes_on() {
        let (done, finished) = tokio::sync::oneshot::channel();
        let started = Instant::now();
        let limit = Duration::from_millis(200);
        let reply = run_within("qnx_slow".into(), limit, async move {
            tokio::time::sleep(limit * 2).await;
            let _sent = done.send(());
            Ok(CallToolResponse::from(CallToolResult::success(Vec::new())))
        })
        .await
        .unwrap();
        assert!(started.elapsed() < limit * 2, "{:?}", started.elapsed());
        let CallToolResponse::Complete(result) = reply else {
            panic!("not a result: {reply:?}");
        };
        assert_eq!(result.is_error, Some(true));
        assert!(format!("{:?}", result.content).contains("qnx_slow is still working"));
        finished.await.unwrap();
    }

    #[tokio::test]
    async fn waits_inside_a_call_end_before_its_deadline() {
        assert_eq!(budget(Duration::from_secs(600)), Duration::from_secs(600));
        let limit = limits::CALL_REPLY_MARGIN + Duration::from_secs(1);
        let left = run_within("qnx_wait".into(), limit, async {
            let left = budget(Duration::from_secs(600));
            Ok(CallToolResponse::from(CallToolResult::success(vec![
                ContentBlock::text(left.as_millis().to_string()),
            ])))
        })
        .await
        .unwrap();
        let CallToolResponse::Complete(result) = left else {
            panic!("not a result");
        };
        let text = format!("{:?}", result.content);
        let millis: u64 = text
            .split('"')
            .find_map(|part| part.parse().ok())
            .unwrap_or_else(|| panic!("{text}"));
        assert!((900..=1000).contains(&millis), "{millis} ms left");
    }
}
