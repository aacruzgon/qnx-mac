//! What the client and end-to-end tests share: starting the built server as a client does, and
//! talking MCP to it with rmcp's own client.

#![expect(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "test code: a failure is the test failing"
)]

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use rmcp::model::{
    CallToolRequestParams, CallToolResult, ClientRequest, ProgressNotificationParam,
    ProtocolVersion, Request,
};
use rmcp::service::{NotificationContext, PeerRequestOptions, RequestHandle, RunningService};
use rmcp::{
    ClientHandler, ClientLifecycleMode, ClientServiceExt as _, RoleClient, ServiceExt as _,
};
use serde_json::Value;
use tokio::io::AsyncReadExt as _;

/// The server binary cargo built for these tests.
pub const SERVER: &str = env!("CARGO_BIN_EXE_qnx-mac-mcp");

/// A client that keeps the progress notifications it gets.
#[derive(Debug, Clone, Default)]
pub struct Client {
    /// Every progress notification, in order.
    pub progress: Arc<Mutex<Vec<ProgressNotificationParam>>>,
}

impl ClientHandler for Client {
    async fn on_progress(
        &self,
        params: ProgressNotificationParam,
        _context: NotificationContext<RoleClient>,
    ) {
        self.progress.lock().unwrap().push(params);
    }
}

/// Which lifecycle the client uses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Era {
    /// `initialize`, as Codex and Zed do.
    Initialize,
    /// 2026-07-28, per request, as Claude Code does.
    Discover,
}

/// The built server, started as a client starts it, with an MCP client connected.
#[expect(
    missing_debug_implementations,
    reason = "rmcp's running service has no Debug"
)]
pub struct Server {
    /// The client's side of the connection.
    pub client: RunningService<RoleClient, Client>,
    /// The progress notifications the client got.
    pub progress: Arc<Mutex<Vec<ProgressNotificationParam>>>,
    /// The server process.
    pub child: tokio::process::Child,
    /// What the server wrote to standard error.
    pub stderr: Arc<Mutex<String>>,
    stderr_task: tokio::task::JoinHandle<()>,
}

/// How to start the server.
#[derive(Debug, Clone)]
pub struct Launch {
    /// The program clients run: the server itself, or a `qnx-mac` that runs `mcp serve`.
    pub program: PathBuf,
    /// Its arguments.
    pub args: Vec<String>,
    /// Its working directory.
    pub cwd: PathBuf,
    /// Its whole environment.
    pub env: Vec<(String, String)>,
    /// The lifecycle.
    pub era: Era,
}

impl Server {
    /// Starts the server and connects to it.
    pub async fn start(launch: Launch) -> Self {
        #[expect(
            clippy::disallowed_methods,
            reason = "the test starts the server as a client does"
        )]
        let mut command = tokio::process::Command::new(&launch.program);
        command
            .args(&launch.args)
            .current_dir(&launch.cwd)
            .env_clear()
            .envs(launch.env.iter().map(|(k, v)| (k.as_str(), v.as_str())))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            // Its own process group, so a test can kill the group as a client does.
            .process_group(0)
            .kill_on_drop(true);
        let mut child = command.spawn().expect("the server starts");
        let stdin = child.stdin.take().unwrap();
        let stdout = child.stdout.take().unwrap();
        let mut stderr_pipe = child.stderr.take().unwrap();
        let stderr = Arc::new(Mutex::new(String::new()));
        let collected = Arc::clone(&stderr);
        let stderr_task = tokio::spawn(async move {
            let mut buffer = vec![0_u8; 8192];
            while let Ok(n) = stderr_pipe.read(&mut buffer).await {
                if n == 0 {
                    break;
                }
                collected
                    .lock()
                    .unwrap()
                    .push_str(&String::from_utf8_lossy(&buffer[..n]));
            }
        });
        let handler = Client::default();
        let progress = Arc::clone(&handler.progress);
        let transport = (stdout, stdin);
        let client = match launch.era {
            Era::Initialize => handler.serve(transport).await,
            Era::Discover => {
                handler
                    .serve_with_lifecycle(
                        transport,
                        ClientLifecycleMode::Discover {
                            preferred_versions: vec![ProtocolVersion::V_2026_07_28],
                        },
                    )
                    .await
            }
        };
        let client = client.unwrap_or_else(|error| {
            panic!(
                "the client couldn't connect: {error}\n{}",
                stderr.lock().unwrap()
            )
        });
        Self {
            client,
            progress,
            child,
            stderr,
            stderr_task,
        }
    }

    /// Calls a tool and returns its result.
    pub async fn call(&self, name: &'static str, arguments: Value) -> CallToolResult {
        let Value::Object(arguments) = arguments else {
            panic!("arguments must be an object")
        };
        let started = Instant::now();
        let result = self
            .client
            .call_tool(CallToolRequestParams::new(name).with_arguments(arguments))
            .await
            .unwrap_or_else(|error| {
                panic!("{name} failed: {error}\n{}", self.stderr.lock().unwrap())
            });
        // docs/mcp.md: no tool call lasts more than 45 seconds, on real QNX too.
        let took = started.elapsed();
        assert!(took < Duration::from_secs(45), "{name} took {took:?}");
        result
    }

    /// Starts a tool call that the test may cancel.
    pub async fn start_call(
        &self,
        name: &'static str,
        arguments: Value,
    ) -> RequestHandle<RoleClient> {
        let Value::Object(arguments) = arguments else {
            panic!("arguments must be an object")
        };
        let request = ClientRequest::CallToolRequest(Request::new(
            CallToolRequestParams::new(name).with_arguments(arguments),
        ));
        self.client
            .send_cancellable_request(request, PeerRequestOptions::no_options())
            .await
            .unwrap()
    }

    /// The server's process id.
    pub fn pid(&self) -> i32 {
        i32::try_from(self.child.id().unwrap()).unwrap()
    }

    /// Sends a signal to the server process.
    pub fn signal(&self, signal: rustix::process::Signal) {
        rustix::process::kill_process(rustix::process::Pid::from_raw(self.pid()).unwrap(), signal)
            .unwrap();
    }

    /// Closes the connection (the server's standard input) and waits for the server to exit,
    /// returning its status and how long it took.
    pub async fn close(self) -> (std::process::ExitStatus, Duration, String) {
        let Self {
            client,
            mut child,
            stderr,
            stderr_task,
            ..
        } = self;
        let start = Instant::now();
        let _quit = client.cancel().await;
        let status = tokio::time::timeout(Duration::from_secs(30), child.wait())
            .await
            .expect("the server exits")
            .unwrap();
        let _done = tokio::time::timeout(Duration::from_secs(5), stderr_task).await;
        let text = stderr.lock().unwrap().clone();
        (status, start.elapsed(), text)
    }

    /// Waits for the server process to exit after a signal.
    pub async fn wait_exit(mut self) -> (std::process::ExitStatus, Duration, String) {
        let start = Instant::now();
        let status = tokio::time::timeout(Duration::from_secs(30), self.child.wait())
            .await
            .expect("the server exits")
            .unwrap();
        let _done = tokio::time::timeout(Duration::from_secs(5), self.stderr_task).await;
        let text = self.stderr.lock().unwrap().clone();
        (status, start.elapsed(), text)
    }
}

/// The structured content of a result.
pub fn content(result: &CallToolResult) -> Value {
    result.structured_content.clone().unwrap_or(Value::Null)
}

/// The text of a result.
pub fn text(result: &CallToolResult) -> String {
    result
        .content
        .iter()
        .filter_map(|block| block.as_text().map(|text| text.text.clone()))
        .collect::<Vec<_>>()
        .join("\n")
}

/// Whether the result is an error.
pub fn is_error(result: &CallToolResult) -> bool {
    result.is_error == Some(true)
}

/// Waits until `check` holds, for up to `limit`.
pub async fn eventually(limit: Duration, mut check: impl FnMut() -> bool) -> bool {
    let end = Instant::now() + limit;
    while Instant::now() < end {
        if check() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    check()
}

/// Reads a file, or an empty string.
pub fn read(path: &Path) -> String {
    std::fs::read_to_string(path).unwrap_or_default()
}

/// Whether a process is alive.
pub fn alive(pid: i32) -> bool {
    rustix::process::Pid::from_raw(pid)
        .is_some_and(|pid| rustix::process::test_kill_process(pid).is_ok())
}
