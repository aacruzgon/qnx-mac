//! `qnx_project_templates` and `qnx_project_new`: start a QNX project from one of qnx-mac's
//! templates (docs/design/new.md).

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::{ErrorData, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;

use super::{NoParams, advice};
use crate::cli::{self, CliError};
use crate::limits;
use crate::paths::Use;
use crate::process::Overflow;
use crate::project::{self, ProjectCreated, ProjectReply, TemplateList};
use crate::schema;
use crate::server::{Outcome, Server, refusal, structured};

/// `qnx_project_new`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct NewParams {
    /// The template: one of the names `qnx_project_templates` lists (`resmgr`, `msg`, `timer`,
    /// `sensor`, `c`, `cpp`).
    #[schemars(regex(pattern = r"^[a-z][a-z0-9_-]*$"))]
    pub template: String,
    /// The project's name: 1 to 32 characters, a lowercase letter first, then lowercase letters,
    /// digits, `-` and `_` (such as `sensor` or `temp-logger`). It names the programs, the
    /// directory by default, `/dev/<name>` for a resource manager, and the C identifiers (with `-`
    /// made `_`).
    #[schemars(regex(pattern = r"^[a-z][a-z0-9_-]{0,31}$"))]
    pub name: String,
    /// Where to write the project, inside a root: a directory that doesn't exist yet, or an empty
    /// one. Default: `<name>` in the first root.
    pub directory: Option<String>,
}

#[tool_router(router = project_tools, vis = "pub(crate)")]
impl Server {
    /// Lists the templates `qnx_project_new` can start a QNX project from: a resource manager, a
    /// message-passing server and client, a pulse-driven timer, a serial sensor served as a
    /// resource manager, and plain C and C++ programs, each with its version, description,
    /// programs and tests. A second.
    #[tool(
        name = "qnx_project_templates",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<NoParams>(),
        output_schema = schema::output::<ProjectReply<TemplateList>>()
    )]
    pub(crate) async fn qnx_project_templates(
        &self,
        Parameters(NoParams {}): Parameters<NoParams>,
    ) -> Result<CallToolResult, ErrorData> {
        match self.templates().await {
            Ok(reply) => answer(&reply),
            Err(error) => refusal(advice::cli(&error)),
        }
    }

    /// Writes a new QNX project from a template (see `qnx_project_templates`) into a directory that
    /// doesn't exist or is empty: CMake set up for qnx-mac with a `qnx` preset, clangd's and VS
    /// Code's files, a README, and tests that run on QNX. It configures the project once when CMake
    /// is installed. A few seconds. Then, in the project's directory, build with
    /// `cmake --build --preset qnx` and test on QNX with `ctest --preset qnx` (start the VM first
    /// with `qnx_vm_start` so each test takes a second); without a shell, `qnx_run` runs a program
    /// from `build/`. Generated code is the user's, under 0BSD.
    #[tool(
        name = "qnx_project_new",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<NewParams>(),
        output_schema = schema::output::<ProjectReply<ProjectCreated>>()
    )]
    pub(crate) async fn qnx_project_new(
        &self,
        Parameters(params): Parameters<NewParams>,
    ) -> Result<CallToolResult, ErrorData> {
        if !project::valid_name(&params.name) {
            return refusal(format!(
                "can't name a project '{}': a name is 1 to 32 characters, a lowercase letter first, then lowercase \
                 letters, digits, - and _ (such as sensor or temp-logger).",
                params.name
            ));
        }
        let list = match self.templates().await {
            Ok(ProjectReply {
                result: Some(list), ..
            }) => list,
            Ok(ProjectReply { error, .. }) => {
                return refusal(format!(
                    "qnx-mac couldn't list its templates: {}.",
                    error.unwrap_or_default()
                ));
            }
            Err(error) => return refusal(advice::cli(&error)),
        };
        if !list.templates.iter().any(|t| t.name == params.template) {
            let names: Vec<&str> = list.templates.iter().map(|t| t.name.as_str()).collect();
            return refusal(format!(
                "There is no template named '{}': use one of {} (qnx_project_templates describes them).",
                params.template,
                names.join(", ")
            ));
        }
        let directory = match self.project_directory(params.directory.as_deref(), &params.name) {
            Ok(directory) => directory,
            Err(problem) => return refusal(problem),
        };
        let args = vec![
            "new".to_owned(),
            "--json".to_owned(),
            "--".to_owned(),
            params.template,
            params.name,
            directory,
        ];
        match self.new_command::<ProjectCreated>(args).await {
            Ok(reply) => answer(&reply),
            Err(error) => refusal(advice::cli(&error)),
        }
    }
}

impl Server {
    /// `qnx-mac new --list --json`.
    async fn templates(&self) -> Result<ProjectReply<TemplateList>, CliError> {
        self.new_command(vec![
            "new".to_owned(),
            "--list".to_owned(),
            "--json".to_owned(),
        ])
        .await
    }

    /// The project's directory, checked: inside a root, and either new or an empty directory, so
    /// that nothing of the user's is ever touched. The refusal's text if not.
    fn project_directory(&self, directory: Option<&str>, name: &str) -> Result<String, String> {
        let roots = &self.context().roots;
        let checked = roots
            .check(
                "the project directory",
                directory.unwrap_or(name),
                None,
                Use::MayNotExist,
            )
            .map_err(|error| advice::path(&error, roots))?;
        if checked.exists() {
            let empty =
                std::fs::read_dir(&checked).is_ok_and(|mut entries| entries.next().is_none());
            if !checked.is_dir() || !empty {
                return Err(format!(
                    "{} already exists and isn't an empty directory: give a directory that doesn't exist yet. \
                     This server never writes into one that has files.",
                    checked.display()
                ));
            }
        }
        Ok(checked.display().to_string())
    }

    /// Runs a `qnx-mac new` command and reads its result.
    async fn new_command<T: serde::de::DeserializeOwned>(
        &self,
        args: Vec<String>,
    ) -> Result<ProjectReply<T>, CliError> {
        let qnx_mac = &self.context().qnx_mac;
        let captured = qnx_mac
            .capture(
                "new",
                qnx_mac.command(args),
                limits::QUICK_COMMAND_TIMEOUT,
                limits::CLI_JSON_MAX_BYTES,
            )
            .await?;
        if captured.stdout_overflow == Overflow::Yes {
            return Err(CliError::TooLarge {
                command: "new",
                max: limits::CLI_JSON_MAX_BYTES,
            });
        }
        let line = cli::last_line(&captured.stdout).ok_or_else(|| CliError::NoResult {
            command: "new",
            status: captured.status,
            stderr_tail: captured.stderr.last_lines(5),
        })?;
        project::parse("new", line)
    }
}

/// A `qnx-mac new` reply as the tool's result: done, or failed with qnx-mac's error.
fn answer<T: serde::Serialize>(reply: &ProjectReply<T>) -> Result<CallToolResult, ErrorData> {
    let outcome = if reply.ok {
        Outcome::Done
    } else {
        Outcome::Failed
    };
    structured(reply, outcome)
}
