//! What the model is told when something is refused: the one place where an error gets the advice
//! that names the tool to call next (docs/rust-style.md, rule 9). Every message is a full sentence.

use crate::build_args::BuildArgError;
use crate::cli::CliError;
use crate::jobs::{Forgotten, JobError, LookupError, StartError};
use crate::paths::{PathError, Roots};
use crate::program_env::EnvError;
use crate::tools::cargo::CargoParamError;

/// Starts a message with a capital, unless it starts with a name written in lowercase (qnx-mac,
/// `qnx_run`, `$_shell`), and ends it with a period if it has no closing punctuation.
fn sentence(mut text: String) -> String {
    let first_word = text.split_whitespace().next().unwrap_or_default();
    if !first_word.contains(['-', '_', '$']) {
        let first = text
            .chars()
            .next()
            .map(|c| c.to_uppercase().to_string())
            .unwrap_or_default();
        text = format!("{first}{}", text.chars().skip(1).collect::<String>());
    }
    if !text.ends_with(['.', '?', '!']) {
        text.push('.');
    }
    text
}

/// A path that was refused.
pub fn path(error: &PathError, roots: &Roots) -> String {
    let list = || {
        let roots: Vec<String> = roots
            .list()
            .iter()
            .map(|root| root.display().to_string())
            .collect();
        roots.join(", ")
    };
    match error {
        PathError::NoRoots => "This server has no root directories, so it can't use paths. Ask the user to add \
             --root <project directory> to the qnx-mac server in the client's configuration (qnx-mac mcp install \
             --client <client> --root <dir> writes it), then to restart the client."
            .to_owned(),
        PathError::Outside { .. } => sentence(format!(
            "{error}: use a path inside one of them ({}), or ask the user to add a root with --root",
            list()
        )),
        PathError::Protected { .. } => sentence(format!(
            "{error}: the server never uses the home directory's dot-directories, ~/Library, or dot-directories inside a \
             root such as .git"
        )),
        PathError::NotFound { .. } => sentence(format!(
            "{error}: relative paths start at the first root ({}); build the program first with qnx_build if it is one",
            roots.first().map(|root| root.display().to_string()).unwrap_or_default()
        )),
        PathError::ControlCharacter { .. } => sentence(format!("{error}: give the path without newlines or other control characters")),
        PathError::BadNewPath { .. } | PathError::WrongKind { .. } => sentence(error.to_string()),
    }
}

/// A build argument that was refused.
pub fn build_arg(error: &BuildArgError, roots: &Roots) -> String {
    match error {
        BuildArgError::Path(error) => path(error, roots),
        BuildArgError::NotAllowed(_) | BuildArgError::BadValue { .. } => sentence(format!(
            "{error}: qnx_build takes only an allowlist of common compiler options, include and library options, and \
             source files inside the roots. The qnx-mac build command itself takes any option, so a build that needs \
             this one is run with qnx-mac build in a terminal, outside MCP; a project with a Makefile or CMake is built \
             with those tools (qnx-mac env puts the compiler drivers on PATH)"
        )),
        BuildArgError::Empty => {
            "Give qnx_build gcc-style arguments, for example [\"main.cpp\", \"-g\", \"-O0\", \"-o\", \"build/main\"].".to_owned()
        }
        BuildArgError::TooMany { .. } | BuildArgError::TooLong { .. } | BuildArgError::MissingValue(_) => {
            sentence(error.to_string())
        }
    }
}

/// A job that couldn't be started.
pub fn start(error: &StartError) -> String {
    match error {
        StartError::RunsBusy(_) => sentence(format!(
            "{error}: wait for one with qnx_job_wait, or stop one with qnx_job_cancel, then call this again"
        )),
        StartError::OneShotQueueFull(_) => sentence(format!(
            "{error}: start the persistent VM with qnx_vm_start so that runs don't each boot QNX, or wait for the \
             others with qnx_job_wait"
        )),
        StartError::BuildQueueFull(_) => sentence(format!(
            "{error}: wait for them with qnx_job_wait, then build again"
        )),
        StartError::ShuttingDown => {
            "The server is shutting down and starts nothing new.".to_owned()
        }
    }
}

/// A job id that isn't known.
pub fn lookup(error: &LookupError) -> String {
    match error {
        LookupError::Unknown(_) => sentence(format!(
            "{error}: job ids come from qnx_run, qnx_build and qnx_vm_start, and qnx_status lists the jobs kept"
        )),
        LookupError::Forgotten(_, Forgotten::Expired) => sentence(format!(
            "{error}: finished jobs are kept for 15 minutes; run it again if you need its result"
        )),
        LookupError::Forgotten(_, Forgotten::Displaced) => sentence(format!(
            "{error}: only the 32 most recent finished jobs are kept; run it again if you need its result"
        )),
    }
}

/// A job that ended without a result.
pub fn job(error: &JobError) -> String {
    match error {
        JobError::TooLarge { .. } => sentence(format!(
            "{error}: make the program print less, or redirect its output to a file on QNX"
        )),
        JobError::NoResult { .. } | JobError::BadResult(_) => {
            sentence(format!("{error}; qnx_doctor checks that qnx-mac is set up"))
        }
        JobError::Start(_)
        | JobError::CancelledBeforeStart
        | JobError::CancelledWithoutResult { .. } => sentence(error.to_string()),
    }
}

/// qnx-mac couldn't be run or read.
pub fn cli(error: &CliError) -> String {
    match error {
        CliError::Start { .. } => sentence(format!(
            "{error}: the server's --qnx-mac path is wrong; qnx-mac mcp install writes the right one"
        )),
        CliError::TimedOut { .. } => sentence(format!(
            "{error}; try again, and check qnx_doctor if it keeps happening"
        )),
        CliError::NoResult { .. }
        | CliError::BadResult { .. }
        | CliError::TooLarge { .. }
        | CliError::Read { .. } => {
            let source = std::error::Error::source(error)
                .map(|source| format!(" ({source})"))
                .unwrap_or_default();
            sentence(format!(
                "{error}{source}; qnx_doctor checks that qnx-mac is set up"
            ))
        }
    }
}

/// The persistent VM isn't running.
pub const NO_VM: &str =
    "No persistent VM is running: start it with qnx_vm_start, then call this again.";

/// An `env` that was refused.
pub fn env(error: &EnvError) -> String {
    match error {
        EnvError::BadName(_) => sentence(format!(
            "{error}: a name uses letters, digits and _, and doesn't start with a digit, such as RUST_BACKTRACE"
        )),
        EnvError::TooMany { .. } | EnvError::Nul(_) | EnvError::TooLong { .. } => {
            sentence(error.to_string())
        }
    }
}

/// A `qnx_cargo_build` or `qnx_cargo_test` parameter that was refused.
pub fn cargo_param(error: &CargoParamError) -> String {
    match error {
        CargoParamError::BadName { .. } | CargoParamError::BadFilter(_) => sentence(format!(
            "{error}. The cargo tools take only these fields, never cargo options; a build that needs others is run \
             with qnx-mac cargo in a terminal, outside MCP"
        )),
        CargoParamError::TooManyFeatures { .. } | CargoParamError::ReleaseAndProfile => {
            sentence(error.to_string())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn messages_are_sentences_that_name_a_tool() {
        assert_eq!(sentence("the job is gone".into()), "The job is gone.");
        assert_eq!(sentence("done?".into()), "Done?");
        assert_eq!(sentence("qnx-mac stopped".into()), "qnx-mac stopped.");
        let message = start(&StartError::RunsBusy(4));
        assert!(
            message.starts_with("4 runs are already going")
                && message.contains("qnx_job_wait")
                && message.ends_with('.')
        );
        let message = lookup(&LookupError::Forgotten(
            crate::ids::JobId::from_bits(1),
            Forgotten::Expired,
        ));
        assert!(message.contains("15 minutes"), "{message}");
        let roots = Roots::new(&[], std::path::Path::new("/"), None, None).0;
        let message = build_arg(&BuildArgError::NotAllowed("-fuse-ld=lld".into()), &roots);
        assert!(
            message.contains("-fuse-ld=lld")
                && message.contains("qnx-mac build command itself takes any option"),
            "{message}"
        );
    }
}
