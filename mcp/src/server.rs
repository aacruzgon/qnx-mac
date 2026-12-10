//! The MCP server: rmcp's handler, the tool router, the start-up report, and how results and
//! errors become tool results.
//!
//! Tool results come in three kinds (docs/mcp.md, "Errors"): a protocol error for arguments that
//! don't match the schema (rmcp's), a refusal (`isError` with a sentence saying what to do) for an
//! operation the server won't or can't start, and a failed operation (`isError` with the normal
//! structured content) when qnx-mac ran but couldn't carry it out. A program that fails or
//! crashes is neither: the run succeeded in saying what happened.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use rmcp::handler::server::router::tool::ToolRouter;
use rmcp::model::{
    CallToolResult, ContentBlock, CustomRequest, CustomResult, DiscoverResult, ErrorCode,
    GetSkillRequestParams, GetSkillResult, Implementation, InitializeRequestParams,
    InitializeResult, ListResourcesResult, ListSkillsResult, PaginatedRequestParams,
    ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult, ReadResourceRequestParams,
    ReadResourceResponse, ServerCapabilities, ServerConfig,
};
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, ServerHandler, ServiceExt as _, tool_handler};
use serde::Serialize;

use crate::cli::QnxMac;
use crate::debug::manager::Sessions;
use crate::jobs::Jobs;
use crate::limits;
use crate::options::{OptIn, ServeOptions};
use crate::paths::Roots;
use crate::process::Environment;
use crate::skills::Skills;

/// The server's version.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// What the server tells clients about using it; Claude Code shows it to the model.
pub const INSTRUCTIONS: &str = "\
qnx-mac builds QNX 8.0 aarch64le programs on this Mac and runs them on QNX in QEMU.
- Start with qnx_status (and qnx_doctor if something fails). Start the persistent VM with \
qnx_vm_start once: runs then take about a second instead of a boot, and debugging needs it.
- Tools that take long return a job or session id within 45 seconds; while its state is running, \
call qnx_job_wait (jobs) or qnx_debug_wait (debug sessions) again.
- Build with qnx_build (gcc-style arguments; add -g -O0 to debug), run with qnx_run, debug with \
qnx_debug_start and the other qnx_debug_ tools, and end every debug session with qnx_debug_stop.
- Rust: build a cargo project with qnx_cargo_build and run its tests on QNX with qnx_cargo_test; \
its programs then go to qnx_run and qnx_debug_start like any other.
- A crash in qnx_run keeps its core file: when the result's core has an id, qnx_core_show with it \
gives every thread's stack, and qnx_debug_start with mode core and core_id opens it in GDB.
- Start a new QNX project (a resource manager, message passing, a timer, a serial sensor, plain C or \
C++) with qnx_project_templates and qnx_project_new, then build and test it with CMake as its reply says.
- Paths must be inside the server's root directories (qnx_status lists them).
- qnx-mac setup installs the QNX SDP with the user's myQNX login: only the user runs it, never you.";

/// The line added to [`INSTRUCTIONS`] when the server serves the skill (SEP-2640, "Pointer from
/// Server Instructions"), for clients that read instructions but not the skills extension.
pub const SKILL_POINTER: &str = "
- The qnx-mac skill, skill://qnx-mac/SKILL.md (a resource of this server), says how to use each \
feature; read it, and the references it links to, when a task needs more than these lines.";

/// The server's instructions: [`INSTRUCTIONS`], with [`SKILL_POINTER`] when the skill is served.
pub fn instructions(skill_served: bool) -> String {
    if skill_served {
        format!("{INSTRUCTIONS}{SKILL_POINTER}")
    } else {
        INSTRUCTIONS.to_owned()
    }
}

/// Everything the tools share.
#[derive(Debug)]
pub struct Context {
    /// `bin/qnx-mac`.
    pub qnx_mac: QnxMac,
    /// The root directories.
    pub roots: Roots,
    /// The jobs.
    pub jobs: Jobs,
    /// The debug sessions.
    pub sessions: Sessions,
    /// Whether `qnx_vm_shell` is listed.
    pub vm_shell: OptIn,
    /// Whether `qnx_debug_console` is listed.
    pub gdb_console: OptIn,
    /// Whether the `qnx_serial_` tools are listed.
    pub serial: OptIn,
    /// `$QNX_MAC_HOME`.
    pub qnx_mac_home: Option<PathBuf>,
    /// The Agent Skill served as resources, if its folder was found.
    pub skills: Skills,
}

/// The rmcp handler.
#[derive(Debug, Clone)]
pub struct Server {
    context: Arc<Context>,
    router: ToolRouter<Self>,
}

/// The serial tools, which reach the user's hardware: listed only with `--allow-serial`.
pub const SERIAL_TOOLS: [&str; 8] = [
    "qnx_serial_list",
    "qnx_serial_attach",
    "qnx_serial_detach",
    "qnx_serial_reset",
    "qnx_serial_record",
    "qnx_serial_info",
    "qnx_serial_replay",
    "qnx_serial_step",
];

/// The opt-in tools and the flags that list them.
pub const OPT_IN_TOOLS: [(&str, &str); 10] = [
    ("qnx_vm_shell", "--allow-vm-shell"),
    ("qnx_debug_console", "--allow-gdb-console"),
    ("qnx_serial_list", "--allow-serial"),
    ("qnx_serial_attach", "--allow-serial"),
    ("qnx_serial_detach", "--allow-serial"),
    ("qnx_serial_reset", "--allow-serial"),
    ("qnx_serial_record", "--allow-serial"),
    ("qnx_serial_info", "--allow-serial"),
    ("qnx_serial_replay", "--allow-serial"),
    ("qnx_serial_step", "--allow-serial"),
];

impl Server {
    /// A server for `context`, listing the opt-in tools only if they are enabled.
    pub fn new(context: Arc<Context>) -> Self {
        let mut router = Self::setup_tools()
            + Self::vm_tools()
            + Self::build_tools()
            + Self::run_tools()
            + Self::trace_tools()
            + Self::cargo_tools()
            + Self::job_tools()
            + Self::debug_tools()
            + Self::core_tools()
            + Self::serial_tools()
            + Self::forward_tools()
            + Self::log_tools()
            + Self::coverage_tools()
            + Self::project_tools();
        if context.serial == OptIn::Disabled {
            for tool in SERIAL_TOOLS {
                router.remove_route(tool);
            }
        }
        if context.vm_shell == OptIn::Disabled {
            router.remove_route("qnx_vm_shell");
        }
        if context.gdb_console == OptIn::Disabled {
            router.remove_route("qnx_debug_console");
        }
        Self { context, router }
    }

    /// The shared context.
    pub fn context(&self) -> &Context {
        &self.context
    }

    /// The tools this server lists.
    pub fn tools(&self) -> Vec<rmcp::model::Tool> {
        self.router.list_all()
    }
}

#[tool_handler(router = self.router)]
impl ServerHandler for Server {
    /// Every tool runs in a task of its own, within the call deadline ([`crate::deadline`]).
    async fn call_tool(
        &self,
        request: rmcp::model::CallToolRequestParams,
        context: RequestContext<RoleServer>,
    ) -> Result<rmcp::model::CallToolResponse, ErrorData> {
        let server = self.clone();
        let tool = request.name.to_string();
        crate::deadline::run(tool, async move {
            let call = rmcp::handler::server::tool::ToolCallContext::new(&server, request, context);
            server.router.call(call).await
        })
        .await
    }

    fn get_info(&self) -> ServerConfig {
        let served = self.context.skills.served();
        // Resources and the skills extension only when the skill is there to serve (SEP-2640:
        // the extension needs the resources capability).
        let capabilities = if served {
            ServerCapabilities::builder()
                .enable_tools()
                .enable_resources()
                .enable_skills_with_directory_read()
                .build()
        } else {
            ServerCapabilities::builder().enable_tools().build()
        };
        ServerConfig::new(capabilities)
            .with_server_info(Implementation::new("qnx-mac", VERSION))
            .with_instructions(instructions(served))
    }

    async fn list_skills(
        &self,
        request: Option<PaginatedRequestParams>,
        _context: RequestContext<RoleServer>,
    ) -> Result<ListSkillsResult, ErrorData> {
        self.context.skills.list(cursor(request.as_ref())).await
    }

    async fn get_skill(
        &self,
        request: GetSkillRequestParams,
        _context: RequestContext<RoleServer>,
    ) -> Result<GetSkillResult, ErrorData> {
        self.context.skills.get(&request.uri).await
    }

    async fn list_resources(
        &self,
        request: Option<PaginatedRequestParams>,
        _context: RequestContext<RoleServer>,
    ) -> Result<ListResourcesResult, ErrorData> {
        self.context.skills.resources(cursor(request.as_ref()))
    }

    async fn read_resource(
        &self,
        request: ReadResourceRequestParams,
        _context: RequestContext<RoleServer>,
    ) -> Result<ReadResourceResponse, ErrorData> {
        self.context.skills.read(&request.uri).map(Into::into)
    }

    async fn read_resource_directory(
        &self,
        request: ReadResourceDirectoryRequestParams,
        _context: RequestContext<RoleServer>,
    ) -> Result<ReadResourceDirectoryResult, ErrorData> {
        self.context
            .skills
            .directory(&request.uri, request.cursor.as_deref())
    }

    /// A request rmcp couldn't read as a method it knows: a skills or resources method whose
    /// parameters are wrong gets `-32602` (rmcp would say `-32601`, method not found); anything
    /// else `-32601`, as rmcp answers it.
    async fn on_custom_request(
        &self,
        request: CustomRequest,
        _context: RequestContext<RoleServer>,
    ) -> Result<CustomResult, ErrorData> {
        let CustomRequest { method, params, .. } = request;
        Err(self
            .context
            .skills
            .unreadable_params(&method, params.as_ref())
            .unwrap_or_else(|| ErrorData::new(ErrorCode::METHOD_NOT_FOUND, method, None)))
    }

    async fn initialize(
        &self,
        request: InitializeRequestParams,
        context: RequestContext<RoleServer>,
    ) -> Result<InitializeResult, ErrorData> {
        context.peer.set_peer_info(request.clone());
        let result = self.negotiate_initialize(&request)?;
        tracing::info!(
            client = %request.client_info.name,
            client_version = %request.client_info.version,
            protocol = %result.protocol_version,
            "client connected"
        );
        Ok(result)
    }

    async fn discover(
        &self,
        _context: RequestContext<RoleServer>,
    ) -> Result<DiscoverResult, ErrorData> {
        tracing::info!(
            "client discovered the server: the protocol is given per request (2026-07-28)"
        );
        Ok(DiscoverResult::from_server_info(
            self.supported_protocol_versions().into_owned(),
            self.get_info(),
        ))
    }
}

/// A list request's cursor.
fn cursor(request: Option<&PaginatedRequestParams>) -> Option<&str> {
    request.and_then(|request| request.cursor.as_deref())
}

// ------------------------------------------------------------------------------------- results

/// Whether an operation qnx-mac carried out succeeded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// It did, or it told the model what happened (a failing program).
    Done,
    /// qnx-mac couldn't carry it out: `isError` with the structured content.
    Failed,
}

/// A result with structured content and the same JSON as text.
pub fn structured<T: Serialize>(value: &T, outcome: Outcome) -> Result<CallToolResult, ErrorData> {
    let json = serde_json::to_value(value).map_err(|error| {
        ErrorData::internal_error(
            format!("the result couldn't be written as JSON: {error}"),
            None,
        )
    })?;
    Ok(match outcome {
        Outcome::Done => CallToolResult::structured(json),
        Outcome::Failed => CallToolResult::structured_error(json),
    })
}

/// A refusal: `isError` with one sentence saying what to do.
pub fn refusal(message: impl Into<String>) -> Result<CallToolResult, ErrorData> {
    Ok(CallToolResult::error(vec![ContentBlock::text(
        message.into(),
    )]))
}

/// Sends a progress notification if the request asked for them.
pub async fn notify_progress(
    context: &RequestContext<RoleServer>,
    elapsed: Duration,
    message: &str,
) {
    let Some(token) = context.meta.get_progress_token() else {
        return;
    };
    let params = rmcp::model::ProgressNotificationParam::new(token, elapsed.as_secs_f64())
        .with_message(message);
    if let Err(error) = context.peer.notify_progress(params).await {
        tracing::debug!(%error, "a progress notification couldn't be sent");
    }
}

// ------------------------------------------------------------------------------------- serving

/// How serving ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Served {
    /// Children still running when the shutdown budget ran out.
    pub children_left: usize,
}

/// Why serving couldn't start.
#[derive(Debug, thiserror::Error)]
pub enum ServeError {
    /// The signal handlers couldn't be installed.
    #[error("couldn't install the signal handlers")]
    Signals(#[source] std::io::Error),
    /// The working directory couldn't be read.
    #[error("couldn't read the working directory")]
    WorkingDirectory(#[source] std::io::Error),
}

/// The context for `options`, with the start-up report on standard error.
pub fn context(options: &ServeOptions) -> Result<Context, ServeError> {
    let environment = Arc::new(Environment::from_process());
    let cwd = std::env::current_dir().map_err(ServeError::WorkingDirectory)?;
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let qnx_mac_home = crate::jobs::qnx_mac_home();
    let sysroot = std::env::var_os("QNX_MAC_SYSROOT")
        .filter(|path| !path.is_empty())
        .map(PathBuf::from)
        .or_else(|| qnx_mac_home.as_ref().map(|home| home.join("qnx800")));
    let (roots, problems) = Roots::new(&options.roots, &cwd, home.as_deref(), sysroot.as_deref());
    for problem in &problems {
        tracing::warn!("{problem}");
    }
    let qnx_mac = QnxMac::new(options.qnx_mac.clone(), Arc::clone(&environment));

    tracing::info!(version = VERSION, qnx_mac = %options.qnx_mac.display(), "qnx-mac MCP server starting");
    if roots.list().is_empty() {
        tracing::warn!(
            "no root directories: tools that take paths are refused; start the server with --root <dir> (qnx-mac mcp install --root <dir>)"
        );
    } else {
        let list: Vec<String> = roots
            .list()
            .iter()
            .map(|root| root.display().to_string())
            .collect();
        tracing::info!(roots = %list.join(", "), "roots");
    }
    tracing::info!(
        vm_shell = options.vm_shell.as_str(),
        gdb_console = options.gdb_console.as_str(),
        serial = options.serial.as_str(),
        "opt-in tools"
    );
    if environment.added().is_empty() {
        tracing::info!("PATH has docker and QEMU, or nothing to add");
    } else {
        let added: Vec<String> = environment
            .added()
            .iter()
            .map(|dir| dir.display().to_string())
            .collect();
        tracing::info!(added = %added.join(":"), "added to PATH for children, which lacked docker or QEMU");
    }
    tracing::info!("protocol: logged when the client connects");
    // Before the client is served: the only blocking read of the skill's files outside a request.
    let skills = Skills::load(&options.qnx_mac);

    Ok(Context {
        jobs: Jobs::new(qnx_mac.clone(), options.max_runs),
        sessions: Sessions::new(
            qnx_mac.clone(),
            qnx_mac_home.clone(),
            options.max_sessions,
            options.session_idle_timeout,
        ),
        qnx_mac,
        roots,
        vm_shell: options.vm_shell,
        gdb_console: options.gdb_console,
        serial: options.serial,
        qnx_mac_home,
        skills,
    })
}

/// Serves MCP on standard input and output until the client closes it or a signal arrives, then
/// shuts down (docs/mcp.md, "Shutdown and cleanup").
pub async fn serve(options: ServeOptions) -> Result<Served, ServeError> {
    use tokio::signal::unix::{SignalKind, signal};
    let mut terminate = signal(SignalKind::terminate()).map_err(ServeError::Signals)?;
    let mut interrupt = signal(SignalKind::interrupt()).map_err(ServeError::Signals)?;
    let mut hangup = signal(SignalKind::hangup()).map_err(ServeError::Signals)?;
    let context = Arc::new(context(&options)?);
    let server = Server::new(Arc::clone(&context));
    let signalled = async {
        tokio::select! {
            _ = terminate.recv() => "SIGTERM",
            _ = interrupt.recv() => "SIGINT",
            _ = hangup.recv() => "SIGHUP",
        }
    };
    tokio::pin!(signalled);

    let running = tokio::select! {
        running = server.serve(rmcp::transport::stdio()) => running,
        name = &mut signalled => {
            tracing::info!(signal = name, "stopping before the client connected");
            return Ok(shutdown(&context).await);
        }
    };
    match running {
        Ok(running) => {
            let cancel = running.cancellation_token();
            tokio::select! {
                quit = running.waiting() => match quit {
                    Ok(reason) => tracing::info!(?reason, "the client closed the connection"),
                    Err(error) => tracing::warn!(%error, "the connection ended with an error"),
                },
                name = &mut signalled => {
                    tracing::info!(signal = name, "stopping");
                    cancel.cancel();
                }
            }
        }
        Err(error) => tracing::warn!(%error, "the client didn't complete the handshake"),
    }
    Ok(shutdown(&context).await)
}

/// The one shutdown path: stops every session and cancels every job in parallel, and waits for
/// them within [`limits::SHUTDOWN_BUDGET`].
pub async fn shutdown(context: &Context) -> Served {
    let deadline = tokio::time::Instant::now() + limits::SHUTDOWN_BUDGET;
    let (jobs, sessions) = tokio::join!(
        context.jobs.shutdown(deadline),
        context.sessions.shutdown(deadline)
    );
    let children_left = jobs + sessions;
    if children_left == 0 {
        tracing::info!("shut down; every child has exited");
    } else {
        tracing::warn!(
            children_left,
            "shut down with children still running; qnx-mac's own cleanup removes what they leave"
        );
    }
    Served { children_left }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::schema;

    /// The design's annotation table (docs/mcp.md, "Annotations"): read-only, destructive, idempotent.
    const ANNOTATIONS: &[(&str, bool, bool, bool)] = &[
        ("qnx_doctor", true, false, true),
        ("qnx_status", true, false, true),
        ("qnx_vm_processes", true, false, true),
        ("qnx_log", true, false, true),
        ("qnx_coverage_report", false, false, true),
        ("qnx_job_wait", true, false, true),
        ("qnx_vm_start", false, false, true),
        ("qnx_vm_stop", false, true, true),
        ("qnx_job_cancel", false, true, true),
        ("qnx_build", false, false, true),
        ("qnx_cargo_build", false, false, true),
        ("qnx_cargo_test", false, false, false),
        ("qnx_run", false, false, false),
        ("qnx_vm_shell", false, true, false),
        ("qnx_debug_wait", true, false, true),
        ("qnx_debug_stack", true, false, true),
        ("qnx_debug_variables", true, false, true),
        ("qnx_debug_memory", true, false, true),
        ("qnx_debug_stop", false, true, true),
        ("qnx_debug_start", false, false, false),
        ("qnx_debug_resume", false, false, false),
        ("qnx_debug_interrupt", false, false, false),
        ("qnx_debug_breakpoint", false, false, false),
        ("qnx_debug_evaluate", false, false, false),
        ("qnx_debug_console", false, true, false),
        ("qnx_core_list", true, false, true),
        ("qnx_core_show", true, false, true),
        ("qnx_core_delete", false, true, true),
        ("qnx_serial_list", true, false, true),
        ("qnx_serial_attach", false, false, false),
        ("qnx_serial_detach", false, true, true),
        ("qnx_serial_reset", false, true, false),
        ("qnx_serial_record", false, false, false),
        ("qnx_serial_info", true, false, true),
        ("qnx_serial_replay", false, false, false),
        ("qnx_serial_step", false, false, false),
        ("qnx_vm_forward_add", false, false, true),
        ("qnx_vm_forward_list", false, false, true),
        ("qnx_vm_forward_remove", false, true, true),
    ];

    pub(crate) fn context(vm_shell: OptIn, gdb_console: OptIn, serial: OptIn) -> Arc<Context> {
        let environment = Arc::new(Environment::from_process());
        let qnx_mac = QnxMac::new(PathBuf::from("/nonexistent/bin/qnx-mac"), environment);
        Arc::new(Context {
            jobs: Jobs::new(qnx_mac.clone(), limits::RUNS_DEFAULT),
            sessions: Sessions::new(
                qnx_mac.clone(),
                None,
                limits::SESSIONS_DEFAULT,
                limits::SESSION_IDLE_DEFAULT,
            ),
            qnx_mac,
            roots: Roots::default(),
            vm_shell,
            gdb_console,
            serial,
            qnx_mac_home: None,
            skills: Skills::none(),
        })
    }

    #[test]
    fn the_tools_match_the_design() {
        let server = Server::new(context(OptIn::Enabled, OptIn::Enabled, OptIn::Enabled));
        let tools = server.tools();
        let names: Vec<&str> = tools.iter().map(|tool| tool.name.as_ref()).collect();
        for (name, read_only, destructive, idempotent) in ANNOTATIONS {
            let tool = tools
                .iter()
                .find(|tool| tool.name == *name)
                .unwrap_or_else(|| panic!("{name} is missing from {names:?}"));
            let annotations = tool.annotations.as_ref().unwrap();
            assert_eq!(
                (
                    annotations.read_only_hint,
                    annotations.destructive_hint,
                    annotations.idempotent_hint,
                    annotations.open_world_hint
                ),
                (
                    Some(*read_only),
                    Some(*destructive),
                    Some(*idempotent),
                    Some(false)
                ),
                "{name}"
            );
        }
        for tool in &tools {
            assert!(
                tool.name.starts_with("qnx_") && tool.name.len() <= 25,
                "{}",
                tool.name
            );
            assert!(
                tool.name
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_'),
                "{}",
                tool.name
            );
            let description = tool.description.as_deref().unwrap_or_default();
            assert!(
                description.len() > 80 && description.ends_with('.'),
                "{}: {description}",
                tool.name
            );
            assert_eq!(
                schema::problems(&tool.input_schema),
                Vec::<String>::new(),
                "{} input",
                tool.name
            );
            let output = tool
                .output_schema
                .as_ref()
                .unwrap_or_else(|| panic!("{} has no output schema", tool.name));
            assert_eq!(
                schema::problems(output),
                Vec::<String>::new(),
                "{} output",
                tool.name
            );
            assert!(
                !serde_json::to_string(&*tool.input_schema)
                    .unwrap()
                    .contains("$ref")
            );
        }
    }

    #[test]
    fn opt_in_tools_are_listed_only_with_their_flags() {
        let all: Vec<String> = Server::new(context(OptIn::Enabled, OptIn::Enabled, OptIn::Enabled))
            .tools()
            .into_iter()
            .map(|t| t.name.into_owned())
            .collect();
        let default: Vec<String> =
            Server::new(context(OptIn::Disabled, OptIn::Disabled, OptIn::Disabled))
                .tools()
                .into_iter()
                .map(|t| t.name.into_owned())
                .collect();
        for (tool, _) in OPT_IN_TOOLS {
            assert!(all.contains(&tool.to_owned()));
            assert!(!default.contains(&tool.to_owned()));
        }
        // The design's counts: 33 by default, 43 with the opt-in tools (two, and eight serial ones).
        assert_eq!((default.len(), all.len()), (33, 43));
        let serial_only: Vec<String> =
            Server::new(context(OptIn::Disabled, OptIn::Disabled, OptIn::Enabled))
                .tools()
                .into_iter()
                .map(|t| t.name.into_owned())
                .collect();
        assert_eq!(serial_only.len(), 41);
        assert!(
            SERIAL_TOOLS
                .iter()
                .all(|tool| serial_only.contains(&(*tool).to_owned()))
        );
        let shell_only: Vec<String> =
            Server::new(context(OptIn::Enabled, OptIn::Disabled, OptIn::Disabled))
                .tools()
                .into_iter()
                .map(|t| t.name.into_owned())
                .collect();
        assert!(
            shell_only.contains(&"qnx_vm_shell".to_owned())
                && !shell_only.contains(&"qnx_debug_console".to_owned())
        );
    }
}
