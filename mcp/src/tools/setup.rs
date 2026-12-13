//! `qnx_doctor` and `qnx_status`.

use std::path::{Path, PathBuf};
use std::time::SystemTime;

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::{ErrorData, tool, tool_router};
use schemars::JsonSchema;
use serde::Serialize;

use super::{NoParams, VmView, advice, round_seconds};
use crate::cli::{CheckStatus, DoctorCheck, DoctorReport, VmOutcome};
use crate::ids::JobId;
use crate::jobs::{JobKind, JobState};
use crate::options::OptIn;
use crate::schema;
use crate::server::{Outcome, Server, VERSION, refusal, structured};

/// A job, as `qnx_status` lists it.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct JobSummary {
    /// Its id, for `qnx_job_wait` and `qnx_job_cancel`.
    pub job: JobId,
    /// `run`, `build`, `vm_start`, `cargo_build` or `cargo_test`.
    pub kind: JobKind,
    /// `running`, `finished` or `cancelled`.
    pub state: JobState,
    /// How long it has run, or ran.
    pub elapsed_seconds: f64,
    /// The program it runs or builds.
    pub program: Option<String>,
}

/// Whether an opt-in tool is listed.
#[derive(Debug, Clone, Copy, Serialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum Listed {
    /// Listed: the user turned it on.
    Enabled,
    /// Not listed.
    Disabled,
}

impl From<OptIn> for Listed {
    fn from(opt_in: OptIn) -> Self {
        match opt_in {
            OptIn::Enabled => Self::Enabled,
            OptIn::Disabled => Self::Disabled,
        }
    }
}

/// The server itself.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct ServerSummary {
    /// Its version.
    pub version: String,
    /// The directories paths must be in; relative paths start at the first.
    pub roots: Vec<String>,
    /// Whether `qnx_vm_shell` (root commands on QNX) is listed.
    pub vm_shell: Listed,
    /// Whether `qnx_debug_console` (raw GDB commands) is listed.
    pub gdb_console: Listed,
    /// Whether the `qnx_serial_` tools (the Mac's serial devices) are listed.
    pub serial: Listed,
}

/// A serial port in the VM, as `qnx_status` shows it; `qnx_serial_list` has the details.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct SerialSummary {
    /// The port, 2 to 8.
    pub port: u8,
    /// The device a program opens on QNX.
    pub guest_device: String,
    /// What holds it: `bridge`, `replay`, or null if it is free.
    pub mode: Option<crate::serial::PortMode>,
    /// A bridge's Mac device.
    pub device: Option<String>,
    /// A bridge's device state: `open`, or `waiting` while it is unplugged.
    pub device_state: Option<crate::serial::DeviceState>,
}

/// `qnx_status`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct StatusOutput {
    /// The persistent VM; null if `vm_error` says why it couldn't be read.
    pub vm: Option<VmView>,
    /// Why the VM's state couldn't be read.
    pub vm_error: Option<String>,
    /// This server's jobs, oldest first: running ones, and finished ones for 15 minutes.
    pub jobs: Vec<JobSummary>,
    /// This server's debug sessions: open ones, and ended ones for 15 minutes.
    pub sessions: Vec<super::debug::SessionSummary>,
    /// The persistent VM's serial ports, with `--allow-serial` and the VM running; else null.
    pub serial: Option<Vec<SerialSummary>>,
    /// The server.
    pub server: ServerSummary,
}

/// The newest modification time of the server's sources under `mcp`.
fn newest_source(mcp: &Path) -> Option<SystemTime> {
    let mut newest = None;
    let mut pending = vec![mcp.join("src")];
    let mut files = vec![mcp.join("Cargo.toml"), mcp.join("Cargo.lock")];
    while let Some(dir) = pending.pop() {
        for entry in std::fs::read_dir(&dir).ok()?.flatten() {
            let path = entry.path();
            if path.is_dir() {
                pending.push(path);
            } else {
                files.push(path);
            }
        }
    }
    for file in files {
        let modified = std::fs::metadata(&file)
            .and_then(|meta| meta.modified())
            .ok();
        newest = newest.max(modified);
    }
    newest
}

/// `mcp-binary` for a server built from a checkout's `mcp/`: whether it is older than its sources.
fn binary_check(exe: Option<PathBuf>, mcp: Option<PathBuf>) -> DoctorCheck {
    match (exe, mcp.filter(|mcp| mcp.join("Cargo.toml").is_file())) {
        (Some(exe), Some(mcp)) => {
            let built = std::fs::metadata(&exe)
                .and_then(|meta| meta.modified())
                .ok();
            match (built, newest_source(&mcp)) {
                (Some(built), Some(source)) if source > built => DoctorCheck {
                    name: "mcp-binary".into(),
                    status: CheckStatus::Warn,
                    detail: format!(
                        "{} is older than its sources in {}",
                        exe.display(),
                        mcp.display()
                    ),
                    fix: Some("qnx-mac mcp build, then restart the client".into()),
                },
                _ => DoctorCheck {
                    name: "mcp-binary".into(),
                    status: CheckStatus::Ok,
                    detail: exe.display().to_string(),
                    fix: None,
                },
            }
        }
        (exe, _) => DoctorCheck {
            name: "mcp-binary".into(),
            status: CheckStatus::Skip,
            detail: format!(
                "{} isn't run from a qnx-mac checkout's mcp/ directory",
                exe.map(|exe| exe.display().to_string()).unwrap_or_default()
            ),
            fix: None,
        },
    }
}

/// `mcp-binary`: an installation's server (`libexec/qnx-mac/qnx-mac-mcp` beside the folder of the
/// qnx-mac it runs, which the Homebrew formula builds) came with it and has no sources to be older
/// than; a checkout's is checked against its sources in `mcp/`.
fn mcp_binary(qnx_mac: &Path, exe: Option<PathBuf>) -> DoctorCheck {
    let top = qnx_mac.parent().and_then(Path::parent);
    let installed = top
        .map(|prefix| prefix.join("libexec/qnx-mac/qnx-mac-mcp"))
        .and_then(|path| std::fs::canonicalize(path).ok());
    let exe_real = exe.as_ref().and_then(|exe| std::fs::canonicalize(exe).ok());
    if let (Some(exe), Some(installed)) = (&exe, &installed)
        && exe_real.as_ref() == Some(installed)
    {
        return DoctorCheck {
            name: "mcp-binary".into(),
            status: CheckStatus::Ok,
            detail: format!(
                "{} (built with this installation of qnx-mac)",
                exe.display()
            ),
            fix: None,
        };
    }
    binary_check(exe, top.map(|checkout| checkout.join("mcp")))
}

/// The server's own checks: its binary against its sources, the `PATH` its children get, its roots.
fn server_checks(server: &Server, exe: Option<PathBuf>) -> Vec<DoctorCheck> {
    let context = server.context();
    let mut checks = Vec::new();
    checks.push(mcp_binary(context.qnx_mac.path(), exe));

    let environment = context.qnx_mac.environment();
    let found = |program: &str| {
        environment
            .find(program)
            .map(|path| path.display().to_string())
    };
    let (docker, qemu) = (found("docker"), found("qemu-system-aarch64"));
    let added = if environment.added().is_empty() {
        String::new()
    } else {
        let dirs: Vec<String> = environment
            .added()
            .iter()
            .map(|dir| dir.display().to_string())
            .collect();
        format!("; the server added {} to PATH", dirs.join(":"))
    };
    let path_check = match (&docker, &qemu) {
        (Some(docker), Some(qemu)) => DoctorCheck {
            name: "mcp-path".into(),
            status: CheckStatus::Ok,
            detail: format!("docker at {docker}, QEMU at {qemu}{added}"),
            fix: None,
        },
        (None, _) => DoctorCheck {
            name: "mcp-path".into(),
            status: CheckStatus::Fail,
            detail: format!("docker isn't on the PATH the server's children get{added}"),
            fix: Some("install OrbStack or Docker Desktop, or add the directory that holds docker to env.PATH in the client's configuration (qnx-mac mcp install writes it)".into()),
        },
        (Some(_), None) => DoctorCheck {
            name: "mcp-path".into(),
            status: CheckStatus::Warn,
            detail: format!("qemu-system-aarch64 isn't on the PATH the server's children get{added}"),
            fix: Some("brew install qemu, or add its directory to env.PATH in the client's configuration".into()),
        },
    };
    checks.push(path_check);

    let roots: Vec<String> = context
        .roots
        .list()
        .iter()
        .map(|root| root.display().to_string())
        .collect();
    checks.push(if roots.is_empty() {
        DoctorCheck {
            name: "mcp-roots".into(),
            status: CheckStatus::Warn,
            detail: "no root directories: tools that take paths are refused".into(),
            fix: Some("add --root <project directory> to the server's arguments (qnx-mac mcp install --root <dir>)".into()),
        }
    } else {
        DoctorCheck { name: "mcp-roots".into(), status: CheckStatus::Ok, detail: roots.join(", "), fix: None }
    });
    checks
}

#[tool_router(router = setup_tools, vis = "pub(crate)")]
impl Server {
    /// Checks that everything qnx-mac needs is in place: the Mac, LLVM, the container runtime, the
    /// tools image, the SDP and its license, the target files and QEMU, then this server's own
    /// binary, PATH and root directories. A few seconds. A failed check has a fix; `qnx-mac setup`
    /// needs the user's myQNX login, so tell the user to run it rather than running it yourself.
    #[tool(
        name = "qnx_doctor",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<NoParams>(),
        output_schema = schema::output::<DoctorReport>()
    )]
    pub(crate) async fn qnx_doctor(
        &self,
        Parameters(NoParams {}): Parameters<NoParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let mut report = match self.context().qnx_mac.doctor().await {
            Ok(report) => report,
            Err(error) => return refusal(advice::cli(&error)),
        };
        let exe = std::env::current_exe().ok();
        let server = self.clone();
        let checks = tokio::task::spawn_blocking(move || server_checks(&server, exe))
            .await
            .unwrap_or_default();
        report.ok = report.ok && checks.iter().all(|check| check.status != CheckStatus::Fail);
        report.checks.extend(checks);
        let outcome = if report.ok {
            Outcome::Done
        } else {
            Outcome::Failed
        };
        structured(&report, outcome)
    }

    /// Shows what is running: the persistent VM, this server's jobs and debug sessions, and the
    /// server's root directories and opt-in tools. Start here. About a second.
    #[tool(
        name = "qnx_status",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<NoParams>(),
        output_schema = schema::output::<StatusOutput>()
    )]
    pub(crate) async fn qnx_status(
        &self,
        Parameters(NoParams {}): Parameters<NoParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let context = self.context();
        let (vm, vm_error) = match context.qnx_mac.vm_status().await {
            Ok(VmOutcome::Done(status)) => (Some(VmView::from(&status)), None),
            Ok(VmOutcome::Failed(failure)) => (None, Some(failure.error)),
            Err(error) => (None, Some(advice::cli(&error))),
        };
        let jobs = context
            .jobs
            .list()
            .into_iter()
            .map(|view| JobSummary {
                job: view.id,
                kind: view.kind,
                state: view.state,
                elapsed_seconds: round_seconds(view.elapsed.as_secs_f64()),
                program: view.program,
            })
            .collect();
        let serial = if context.serial == OptIn::Enabled && self.vm_running() {
            self.serial_summary().await
        } else {
            None
        };
        let output = StatusOutput {
            vm,
            vm_error,
            jobs,
            sessions: self.session_summaries(),
            serial,
            server: ServerSummary {
                version: VERSION.to_owned(),
                roots: context
                    .roots
                    .list()
                    .iter()
                    .map(|root| root.display().to_string())
                    .collect(),
                vm_shell: context.vm_shell.into(),
                gdb_console: context.gdb_console.into(),
                serial: context.serial.into(),
            },
        };
        structured(&output, Outcome::Done)
    }
}

impl Server {
    /// The VM's serial ports from `vm serial list`, or None if it couldn't be read.
    async fn serial_summary(&self) -> Option<Vec<SerialSummary>> {
        let reply = self
            .context()
            .qnx_mac
            .serial::<crate::serial::SerialList>(
                "vm serial list",
                vec!["vm".into(), "serial".into(), "list".into(), "--json".into()],
                crate::limits::QUICK_COMMAND_TIMEOUT,
            )
            .await
            .ok()?;
        let list = reply.result?;
        Some(
            list.ports
                .into_iter()
                .map(|port| SerialSummary {
                    port: port.port,
                    guest_device: port.guest_device,
                    mode: port.mode,
                    device: port.device,
                    device_state: port.device_state,
                })
                .collect(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_installation_s_server_came_with_it() {
        let scratch = tempfile::tempdir().unwrap();
        let prefix = std::fs::canonicalize(scratch.path()).unwrap();
        std::fs::create_dir_all(prefix.join("bin")).unwrap();
        std::fs::create_dir_all(prefix.join("libexec/qnx-mac")).unwrap();
        std::fs::write(prefix.join("bin/qnx-mac"), "").unwrap();
        let server = prefix.join("libexec/qnx-mac/qnx-mac-mcp");
        std::fs::write(&server, "").unwrap();
        let check = mcp_binary(&prefix.join("bin/qnx-mac"), Some(server));
        assert_eq!(check.status, CheckStatus::Ok, "{check:?}");
        assert!(
            check
                .detail
                .ends_with("(built with this installation of qnx-mac)")
        );
        // Another binary, with neither the installation's server nor sources: not checked.
        let other = mcp_binary(
            &prefix.join("bin/qnx-mac"),
            Some(prefix.join("bin/qnx-mac")),
        );
        assert_eq!(other.status, CheckStatus::Skip, "{other:?}");
    }
}
