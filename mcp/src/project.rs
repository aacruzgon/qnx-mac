//! What `qnx-mac new --json` and `qnx-mac new --list --json` print, read with types of their own
//! (docs/design/new.md, "JSON output"), and the rule for a project's name.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::cli::CliError;

/// The longest project name qnx-mac takes.
pub const NAME_MAX_CHARS: usize = 32;

/// Whether `name` follows qnx-mac's rule for a project's name: 1 to 32 characters, a lowercase
/// letter first, then lowercase letters, digits, `-` and `_`. qnx-mac checks it again, and also
/// refuses names that CMake, C or C++ keep for themselves.
pub fn valid_name(name: &str) -> bool {
    let mut chars = name.chars();
    chars.next().is_some_and(|first| first.is_ascii_lowercase())
        && name.chars().count() <= NAME_MAX_CHARS
        && chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '_')
}

/// A template, as `qnx-mac new --list --json` lists it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct Template {
    /// Its name, which `qnx_project_new` takes as `template`.
    pub name: String,
    /// Its version, raised when what it writes changes in a way a user would care about.
    pub version: u32,
    /// What it makes.
    pub description: String,
    /// The programs a project built from it has, with `@name@` for the project's name.
    pub programs: Vec<String>,
    /// Its CTest tests, with `@name@` for the project's name.
    pub tests: Vec<String>,
}

/// `qnx-mac new --list --json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct TemplateList {
    /// The templates, in the order `--list` shows them.
    pub templates: Vec<Template>,
}

/// Which editor files `qnx-mac new` wrote, through `qnx-mac editor`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[expect(
    clippy::struct_excessive_bools,
    reason = "the fields of qnx-mac new's JSON, one flag per file it may write"
)]
pub struct EditorFiles {
    /// `.clangd`, so that clangd reads the code as qnx-clang compiles it.
    pub clangd: bool,
    /// `.vscode/settings.json`, `extensions.json` and `launch.json`.
    pub vscode: bool,
    /// `.zed/debug.json` (never asked for by this server).
    pub zed: bool,
    /// Whether the `.clangd` at the root of the target files, for the SDP's headers, is this
    /// checkout's: written now, or already so.
    #[serde(default)]
    pub clangd_target: bool,
    /// Why that `.clangd` was left as it is, when it was: another qnx-mac checkout wrote it, a
    /// symbolic link is on the target files' path, qnx-mac didn't write it, or it couldn't be written.
    /// The project's `.clangd` works without it.
    #[serde(default)]
    pub clangd_target_warning: Option<String>,
}

/// A project `qnx-mac new --json` wrote.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ProjectCreated {
    /// The template it came from.
    pub template: String,
    /// The template's version.
    pub template_version: u32,
    /// The project's name: its programs, `/dev/<name>` for a resource manager, the name a
    /// message-passing server attaches.
    pub name: String,
    /// The project's directory, absolute.
    pub directory: String,
    /// The files written, relative to the directory.
    pub files: Vec<String>,
    /// Files that were already there and were left as they were (always empty here: this server
    /// only writes into a directory that doesn't exist or is empty).
    pub kept: Vec<String>,
    /// Whether `cmake --preset qnx` configured the project into `build/`.
    pub configured: bool,
    /// Why it wasn't configured: CMake missing, or its error. The project is written all the same.
    pub configure_error: Option<String>,
    /// The editor files written.
    pub editor: EditorFiles,
    /// Why the editor files weren't all written, if they weren't.
    pub editor_error: Option<String>,
    /// The commands to run next, in the project's directory.
    pub next: Vec<String>,
}

/// A `qnx-mac new` result as the tools return it: `ok`, qnx-mac's `error` when it refused, and the
/// command's own fields when it didn't.
#[derive(Debug, Clone, PartialEq, Serialize, JsonSchema)]
pub struct ProjectReply<T> {
    /// Whether qnx-mac did it.
    pub ok: bool,
    /// Why it didn't, in qnx-mac's words: a bad name, an unknown template, a directory in the way.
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

/// Reads a `qnx-mac new` result: its fields if `ok` is true, else its error.
pub fn parse<T: serde::de::DeserializeOwned>(
    command: &'static str,
    line: &[u8],
) -> Result<ProjectReply<T>, CliError> {
    let bad = |source| CliError::BadResult { command, source };
    let value: serde_json::Value = serde_json::from_slice(line).map_err(bad)?;
    let status: Status = serde_json::from_value(value.clone()).map_err(bad)?;
    if status.ok {
        Ok(ProjectReply {
            ok: true,
            error: None,
            result: Some(serde_json::from_value(value).map_err(bad)?),
        })
    } else {
        Ok(ProjectReply {
            ok: false,
            error: status.error,
            result: None,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_follow_qnx_macs_rule() {
        for good in [
            "sensor",
            "temp-logger",
            "a",
            "x_1",
            "abcdefghijabcdefghijabcdefghij_2",
        ] {
            assert!(valid_name(good), "{good}");
        }
        for bad in [
            "",
            "Sensor",
            "1abc",
            "-x",
            "a b",
            "a.b",
            "x/y",
            "é",
            "abcdefghijabcdefghijabcdefghijabc",
        ] {
            assert!(!valid_name(bad), "{bad}");
        }
    }

    #[test]
    fn a_refusal_keeps_qnx_macs_error() {
        let reply =
            parse::<ProjectCreated>("new", br#"{"ok": false, "error": "unknown template: x"}"#)
                .unwrap();
        assert!(!reply.ok);
        assert_eq!(reply.error.as_deref(), Some("unknown template: x"));
        assert!(reply.result.is_none());
    }
}
