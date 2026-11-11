//! `qnx_build`: a QNX program built natively with qnx-clang or qnx-clang++.

use std::time::Duration;

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use super::jobs::start_and_wait;
use super::{JobReply, advice, default_wait, in_range};
use crate::build_args;
use crate::cli::BuildReport;
use crate::jobs::{JobKind, JobSpec, Slot};
use crate::limits;
use crate::paths::Use;
use crate::schema;
use crate::server::{Server, refusal};
use crate::truncate::head_and_tail;

/// `qnx_build`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct BuildParams {
    /// gcc-style compiler arguments, such as `["main.cpp", "-g", "-O0", "-o", "build/main"]`: source
    /// files, -o, -c, -g, -O, -std=, -W, -f, -D, -U, -I, -L, -l, -x, -pthread and similar. Paths
    /// must be inside a root; the directory of -o is created if needed. 1 to 256 arguments.
    pub args: Vec<String>,
    /// The directory to build in, which relative paths start from: a root or a directory inside
    /// one (default: the first root).
    pub cwd: Option<String>,
    /// How long this call waits for the build before returning a running job for `qnx_job_wait`
    /// (0 to 45).
    #[serde(default = "default_wait")]
    #[schemars(range(min = 0, max = 45))]
    pub wait_seconds: u64,
}

/// A build's result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct BuildResult {
    /// Whether the compiler succeeded. Compiler errors are a normal result: read diagnostics.
    pub ok: bool,
    /// The compiler's exit status.
    pub exit_code: i32,
    /// How long the build took.
    pub seconds: f64,
    /// The file the build wrote, or null if it wrote none.
    pub output: Option<String>,
    /// The compiler's warnings and errors.
    pub diagnostics: String,
    /// Bytes left out of diagnostics, when they were longer than 64 KiB.
    pub diagnostics_omitted_bytes: Option<u64>,
    /// For an executable or library, its machine: `AArch64` for QNX aarch64le.
    pub machine: Option<String>,
    /// For an executable, its program interpreter: /usr/lib/ldqnx-64.so.2 on QNX.
    pub interpreter: Option<String>,
    /// For an executable or library, the shared libraries it needs.
    pub needed: Option<Vec<String>>,
    /// For an executable or library, its size in bytes.
    pub bytes: Option<u64>,
}

impl BuildResult {
    /// The result for a report, with the diagnostics cut to their limit.
    pub fn new(report: &BuildReport) -> Self {
        let cut = head_and_tail(&report.diagnostics, limits::BUILD_DIAGNOSTICS_MAX_BYTES);
        Self {
            ok: report.ok,
            exit_code: report.exit_code,
            seconds: report.seconds,
            output: report.output.clone(),
            diagnostics: cut.text,
            diagnostics_omitted_bytes: (cut.omitted_bytes > 0)
                .then(|| u64::try_from(cut.omitted_bytes).unwrap_or(u64::MAX)),
            machine: report.machine.clone(),
            interpreter: report.interpreter.clone(),
            needed: report.needed.clone(),
            bytes: report.bytes,
        }
    }
}

#[tool_router(router = build_tools, vis = "pub(crate)")]
impl Server {
    /// Builds a QNX 8.0 aarch64le program natively on this Mac with qnx-clang or qnx-clang++ (chosen
    /// from the sources), taking gcc-style arguments. Add -g -O0 for a program to debug. Usually a
    /// few seconds; if longer than `wait_seconds`, this returns a running job for `qnx_job_wait`. A
    /// project with a Makefile or `CMake` is built outside MCP.
    #[tool(
        name = "qnx_build",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<BuildParams>(),
        output_schema = schema::output::<JobReply<BuildResult>>()
    )]
    pub(crate) async fn qnx_build(
        &self,
        Parameters(params): Parameters<BuildParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let wait = match in_range(
            "wait_seconds",
            params.wait_seconds,
            0,
            limits::WAIT_MAX_SECONDS,
        ) {
            Ok(wait) => wait,
            Err(error) => return refusal(format!("{error}.")),
        };
        let roots = &self.context().roots;
        let cwd = match &params.cwd {
            Some(cwd) => roots.check("the build directory", cwd, None, Use::ExistingDirectory),
            None => match roots.first() {
                Some(root) => Ok(root.to_owned()),
                None => Err(crate::paths::PathError::NoRoots),
            },
        };
        let cwd = match cwd {
            Ok(cwd) => cwd,
            Err(error) => return refusal(advice::path(&error, roots)),
        };
        let checked = match build_args::check(&params.args, roots, &cwd) {
            Ok(checked) => checked,
            Err(error) => return refusal(advice::build_arg(&error, roots)),
        };
        if let Some(parent) = checked.output.as_deref().and_then(std::path::Path::parent)
            && let Err(error) = tokio::fs::create_dir_all(parent).await
        {
            return refusal(format!(
                "The output directory {} couldn't be created: {error}.",
                parent.display()
            ));
        }
        let program = checked
            .output
            .as_ref()
            .map(|output| output.display().to_string());
        let spec = JobSpec {
            kind: JobKind::Build,
            spawn: self
                .context()
                .qnx_mac
                .command(["build", "--json"])
                .args(&checked.args)
                .cwd(&cwd),
            program,
            slot: Slot::Build,
            activity: "building",
            output_limit: 0,
        };
        start_and_wait(self, spec, Duration::from_secs(wait), &context).await
    }
}
