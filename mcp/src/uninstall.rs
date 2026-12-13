//! `qnx-mac-mcp uninstall`: removes the `qnx-mac` entry that `install` wrote from a client's MCP
//! configuration (docs/mcp.md, "Shipping and installing"), for `qnx-mac uninstall`.
//!
//! Only an entry `install` wrote is removed: one named `qnx-mac` that runs a `bin/qnx-mac` as
//! `mcp serve`. Another program's entry of that name is left as it is, and so is every other key:
//! Claude Code's and Codex's entries go through their own commands (`claude mcp remove`, `codex mcp
//! remove`), as `install` added them, and JSON files are edited with a real parser that keeps the
//! rest of the file in order. What can't be edited safely (Zed's settings, which have comments;
//! Codex's TOML without its command; a file whose numbers wouldn't survive) is said, with what to
//! remove by hand.

use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use anyhow::Context as _;
use serde_json::{Map, Value};

use crate::install::{
    Backup, InstallEnv, MergeError, duplicate_key, is_own, lossy_number, run_cli, shell_words,
    write_file_backing_up,
};
use crate::options::{Client, Output, Scope, UninstallOptions};

/// What became of a client's entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State {
    /// There was no `qnx-mac` entry.
    Absent,
    /// The entry install wrote was removed.
    Removed,
    /// With `--print`: the entry install wrote would be removed.
    WouldRemove,
    /// A `qnx-mac` entry that another program wrote, left as it is.
    Foreign,
    /// An entry that has to be removed by hand: what to do is in the detail.
    Manual,
    /// Something failed.
    Error,
}

impl State {
    /// The name in the JSON.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Absent => "absent",
            Self::Removed => "removed",
            Self::WouldRemove => "would_remove",
            Self::Foreign => "foreign",
            Self::Manual => "manual",
            Self::Error => "error",
        }
    }
}

/// What `uninstall` did for one client.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome {
    /// The client.
    pub client: Client,
    /// The configuration's scope.
    pub scope: Scope,
    /// What became of the entry.
    pub state: State,
    /// The configuration file, when there is one.
    pub file: Option<PathBuf>,
    /// The command that removes the entry: run, or for the user to run.
    pub command: Option<String>,
    /// A sentence for the user.
    pub detail: String,
}

impl Outcome {
    fn new(options: &UninstallOptions, state: State, detail: impl Into<String>) -> Self {
        Self {
            client: options.client,
            scope: options.scope,
            state,
            file: None,
            command: None,
            detail: detail.into(),
        }
    }

    fn file(mut self, file: &Path) -> Self {
        self.file = Some(file.to_owned());
        self
    }

    fn command(mut self, command: String) -> Self {
        self.command = Some(command);
        self
    }

    /// Whether the entry is gone, or isn't qnx-mac's to remove.
    pub const fn ok(&self) -> bool {
        !matches!(self.state, State::Manual | State::Error)
    }

    /// The outcome as one JSON object.
    pub fn json(&self) -> Value {
        let mut map = Map::new();
        map.insert("ok".into(), self.ok().into());
        map.insert("client".into(), self.client.name().into());
        map.insert(
            "scope".into(),
            match self.scope {
                Scope::User => "user",
                Scope::Project => "project",
            }
            .into(),
        );
        map.insert("state".into(), self.state.as_str().into());
        map.insert(
            "file".into(),
            self.file
                .as_ref()
                .map_or(Value::Null, |file| file.display().to_string().into()),
        );
        map.insert(
            "command".into(),
            self.command.clone().map_or(Value::Null, Value::from),
        );
        map.insert("detail".into(), self.detail.clone().into());
        Value::Object(map)
    }
}

/// What [`remove_from`] found in a JSON file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Removal {
    /// No `qnx-mac` entry.
    Absent,
    /// A `qnx-mac` entry install didn't write, which runs this.
    Foreign(String),
    /// The file's text without install's entry.
    Removed(String),
}

/// Removes `<servers_key>.qnx-mac` from a JSON configuration's text when `install` wrote it,
/// keeping everything else and its order.
///
/// # Errors
///
/// A file that isn't strict JSON, isn't an object, holds a number that wouldn't be written back as
/// it is, or has an object with a key twice (one would be lost).
pub fn remove_from(text: &str, servers_key: &'static str) -> Result<Removal, MergeError> {
    let text = text.trim();
    if text.is_empty() {
        return Ok(Removal::Absent);
    }
    let Value::Object(mut root) =
        serde_json::from_str::<Value>(text).map_err(MergeError::NotJson)?
    else {
        return Err(MergeError::NotAnObject("the file"));
    };
    let Some(servers) = root.get_mut(servers_key) else {
        return Ok(Removal::Absent);
    };
    let Value::Object(servers) = servers else {
        return Err(MergeError::NotAnObject(servers_key));
    };
    let Some(entry) = servers.get("qnx-mac") else {
        return Ok(Removal::Absent);
    };
    if !is_own(entry) {
        let command = entry
            .get("command")
            .and_then(Value::as_str)
            .unwrap_or("something else")
            .to_owned();
        return Ok(Removal::Foreign(command));
    }
    if let Some(number) = lossy_number(text) {
        return Err(MergeError::LossyNumber(number));
    }
    if let Some(key) = duplicate_key(text) {
        return Err(MergeError::DuplicateKey(key));
    }
    servers.shift_remove("qnx-mac");
    let mut out =
        serde_json::to_string_pretty(&Value::Object(root)).map_err(MergeError::Serialize)?;
    out.push('\n');
    Ok(Removal::Removed(out))
}

/// The entry in a JSON file: removed, or said.
fn json_file(
    options: &UninstallOptions,
    file: &Path,
    servers_key: &'static str,
    name: &str,
) -> Outcome {
    let text = match std::fs::read_to_string(file) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Outcome::new(
                options,
                State::Absent,
                format!(
                    "{name}: no qnx-mac entry ({} doesn't exist)",
                    file.display()
                ),
            )
            .file(file);
        }
        Err(error) => {
            return Outcome::new(
                options,
                State::Error,
                format!("{name}: couldn't read {}: {error}", file.display()),
            )
            .file(file);
        }
    };
    let outcome = match remove_from(&text, servers_key) {
        Ok(Removal::Absent) => Outcome::new(
            options,
            State::Absent,
            format!("{name}: no qnx-mac entry in {}", file.display()),
        ),
        Ok(Removal::Foreign(command)) => Outcome::new(
            options,
            State::Foreign,
            format!(
                "{name}: left {}'s qnx-mac entry as it is: it runs {command}, which qnx-mac didn't write",
                file.display()
            ),
        ),
        Ok(Removal::Removed(_)) if options.output == Output::Print => Outcome::new(
            options,
            State::WouldRemove,
            format!(
                "{name}: would remove {servers_key}.qnx-mac from {}",
                file.display()
            ),
        ),
        Ok(Removal::Removed(text)) => match write_file_backing_up(file, &text, Backup::Uninstall) {
            Ok(written) => {
                let mut detail = format!(
                    "{name}: removed {servers_key}.qnx-mac from {}",
                    written.file.display()
                );
                if let Some(backup) = written.backup {
                    let _infallible = write!(
                        detail,
                        "; the file as it was is kept as {}",
                        backup.display()
                    );
                }
                Outcome::new(options, State::Removed, detail)
            }
            Err(error) => Outcome::new(options, State::Error, format!("{name}: {error:#}")),
        },
        Err(error) => Outcome::new(
            options,
            State::Manual,
            format!(
                "{name}: {} wasn't changed: {error}. Remove {servers_key}.qnx-mac from it yourself",
                file.display()
            ),
        ),
    };
    outcome.file(file)
}

/// Claude Code's user entry, through `claude mcp remove`; its project entry is `.mcp.json`.
async fn claude_code(options: &UninstallOptions, env: &InstallEnv) -> Outcome {
    if options.scope == Scope::Project {
        return json_file(
            options,
            &env.cwd.join(".mcp.json"),
            "mcpServers",
            "Claude Code",
        );
    }
    // Where `claude mcp add-json --scope user` wrote it, as install reads it.
    let config = env
        .claude_config_dir
        .clone()
        .unwrap_or_else(|| env.home.clone())
        .join(".claude.json");
    let existing = std::fs::read_to_string(&config)
        .ok()
        .and_then(|text| serde_json::from_str::<Value>(&text).ok())
        .and_then(|value| {
            value
                .get("mcpServers")
                .and_then(|servers| servers.get("qnx-mac"))
                .cloned()
        });
    let Some(entry) = existing else {
        return Outcome::new(
            options,
            State::Absent,
            format!(
                "Claude Code: no qnx-mac server in its user configuration ({})",
                config.display()
            ),
        )
        .file(&config);
    };
    if !is_own(&entry) {
        let command = entry
            .get("command")
            .and_then(Value::as_str)
            .unwrap_or("something else");
        return Outcome::new(
            options,
            State::Foreign,
            format!(
                "Claude Code: left its qnx-mac server as it is: it runs {command}, which qnx-mac didn't add"
            ),
        )
        .file(&config);
    }
    let remove = ["mcp", "remove", "--scope", "user", "qnx-mac"].map(str::to_owned);
    let command = format!("claude {}", shell_words(&remove));
    // Without claude, --print says what the removal would say: the person runs the command.
    let Some(claude) = env.find("claude") else {
        return Outcome::new(
            options,
            State::Manual,
            format!("Claude Code: the claude command isn't on PATH; run {command}"),
        )
        .file(&config)
        .command(command);
    };
    if options.output == Output::Print {
        return Outcome::new(
            options,
            State::WouldRemove,
            format!("Claude Code: would run {command}"),
        )
        .file(&config)
        .command(command);
    }
    match run_cli(env, &claude, &remove).await {
        Ok((true, _)) => Outcome::new(
            options,
            State::Removed,
            "Claude Code: removed qnx-mac from its user configuration",
        ),
        Ok((false, said)) => Outcome::new(
            options,
            State::Error,
            format!("Claude Code: {command} failed: {said}"),
        ),
        Err(error) => Outcome::new(options, State::Error, format!("Claude Code: {error:#}")),
    }
    .file(&config)
    .command(command)
}

/// Whether a TOML file has a `[mcp_servers.qnx-mac]` table, read as text: without the codex command
/// qnx-mac doesn't edit it, only says so.
fn toml_has_entry(file: &Path) -> bool {
    std::fs::read_to_string(file).is_ok_and(|text| {
        text.lines().any(|line| {
            let line = line.trim();
            line == "[mcp_servers.qnx-mac]" || line == "[mcp_servers.\"qnx-mac\"]"
        })
    })
}

/// Codex's user entry, through `codex mcp remove`. `install` writes no project entry (it prints
/// one), so a project's is only said.
async fn codex(options: &UninstallOptions, env: &InstallEnv) -> Outcome {
    if options.scope == Scope::Project {
        let file = env.cwd.join(".codex/config.toml");
        if toml_has_entry(&file) {
            return Outcome::new(
                options,
                State::Manual,
                format!(
                    "Codex: remove the [mcp_servers.qnx-mac] tables from {} yourself",
                    file.display()
                ),
            )
            .file(&file);
        }
        return Outcome::new(
            options,
            State::Absent,
            format!("Codex: no qnx-mac entry in {}", file.display()),
        )
        .file(&file);
    }
    let file = env
        .codex_home
        .clone()
        .unwrap_or_else(|| env.home.join(".codex"))
        .join("config.toml");
    let remove = ["mcp", "remove", "qnx-mac"].map(str::to_owned);
    let command = format!("codex {}", shell_words(&remove));
    let Some(codex) = env.find("codex") else {
        if toml_has_entry(&file) {
            return Outcome::new(
                options,
                State::Manual,
                format!(
                    "Codex: the codex command isn't on PATH; run {command}, or remove the [mcp_servers.qnx-mac] tables from {}",
                    file.display()
                ),
            )
            .file(&file)
            .command(command);
        }
        return Outcome::new(
            options,
            State::Absent,
            format!("Codex: no qnx-mac entry in {}", file.display()),
        )
        .file(&file);
    };
    let list = ["mcp", "list", "--json"].map(str::to_owned);
    let servers = match run_cli(env, &codex, &list).await {
        Ok((true, said)) => serde_json::from_str::<Value>(&said).ok(),
        Ok((false, said)) => {
            return Outcome::new(
                options,
                State::Error,
                format!("Codex: codex mcp list failed: {said}"),
            )
            .file(&file);
        }
        Err(error) => {
            return Outcome::new(options, State::Error, format!("Codex: {error:#}")).file(&file);
        }
    };
    let Some(Value::Array(servers)) = servers else {
        return Outcome::new(
            options,
            State::Error,
            "Codex: codex mcp list --json didn't print a list of servers",
        )
        .file(&file);
    };
    let Some(old) = servers
        .iter()
        .find(|server| server.get("name").and_then(Value::as_str) == Some("qnx-mac"))
    else {
        return Outcome::new(
            options,
            State::Absent,
            "Codex: no qnx-mac server (codex mcp list)",
        )
        .file(&file);
    };
    let transport = old.get("transport").cloned().unwrap_or(Value::Null);
    if !is_own(&transport) {
        let runs = transport
            .get("command")
            .and_then(Value::as_str)
            .unwrap_or("something else");
        return Outcome::new(
            options,
            State::Foreign,
            format!(
                "Codex: left its qnx-mac server as it is: it runs {runs}, which qnx-mac didn't add"
            ),
        )
        .file(&file);
    }
    if options.output == Output::Print {
        return Outcome::new(
            options,
            State::WouldRemove,
            format!("Codex: would run {command}"),
        )
        .file(&file)
        .command(command);
    }
    match run_cli(env, &codex, &remove).await {
        Ok((true, _)) => Outcome::new(options, State::Removed, "Codex: removed its qnx-mac server"),
        Ok((false, said)) => Outcome::new(
            options,
            State::Error,
            format!("Codex: {command} failed: {said}"),
        ),
        Err(error) => Outcome::new(options, State::Error, format!("Codex: {error:#}")),
    }
    .file(&file)
    .command(command)
}

/// Zed's settings are JSON with comments, which `install` printed for the user to paste: said only.
fn zed(options: &UninstallOptions, env: &InstallEnv) -> Outcome {
    let file = match options.scope {
        Scope::User => env.home.join(".config/zed/settings.json"),
        Scope::Project => env.cwd.join(".zed/settings.json"),
    };
    let mentions = std::fs::read_to_string(&file).is_ok_and(|text| text.contains("\"qnx-mac\""));
    if mentions {
        Outcome::new(
            options,
            State::Manual,
            format!(
                "Zed: its settings are JSON with comments, which qnx-mac doesn't edit: remove context_servers.qnx-mac from {} yourself",
                file.display()
            ),
        )
    } else {
        Outcome::new(
            options,
            State::Absent,
            format!("Zed: no qnx-mac entry in {}", file.display()),
        )
    }
    .file(&file)
}

/// Removes the entry for the chosen client, or says why it can't.
pub async fn uninstall_with(options: &UninstallOptions, env: &InstallEnv) -> Outcome {
    match options.client {
        Client::ClaudeCode => claude_code(options, env).await,
        Client::Codex => codex(options, env).await,
        Client::ClaudeDesktop => {
            if options.scope == Scope::Project {
                return Outcome::new(
                    options,
                    State::Absent,
                    "Claude Desktop has no project configuration",
                );
            }
            let file = env
                .home
                .join("Library/Application Support/Claude/claude_desktop_config.json");
            json_file(options, &file, "mcpServers", "Claude Desktop")
        }
        Client::VsCode => {
            let file = match options.scope {
                Scope::User => env
                    .copilot_home
                    .clone()
                    .unwrap_or_else(|| env.home.join(".copilot"))
                    .join("mcp-config.json"),
                Scope::Project => env.cwd.join(".mcp.json"),
            };
            json_file(options, &file, "mcpServers", "VS Code")
        }
        Client::Zed => zed(options, env),
    }
}

/// Uninstalls, printing the outcome on standard output (one JSON object with `--json`). Returns
/// whether the entry is gone or isn't qnx-mac's.
///
/// # Errors
///
/// When the surroundings can't be read (no `HOME`), or the outcome can't be printed.
pub fn uninstall(options: &UninstallOptions) -> anyhow::Result<bool> {
    use std::io::Write as _;
    let env = InstallEnv::from_process()?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .context("couldn't start the async runtime")?;
    let outcome = runtime.block_on(uninstall_with(options, &env));
    #[expect(
        clippy::disallowed_methods,
        reason = "uninstall isn't serving MCP: standard output is the user's terminal"
    )]
    let mut stdout = std::io::stdout().lock();
    if options.json {
        writeln!(stdout, "{}", outcome.json()).context("couldn't print the outcome")?;
    } else {
        writeln!(stdout, "{}", outcome.detail).context("couldn't print the outcome")?;
    }
    Ok(outcome.ok())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt as _;

    struct Scratch {
        _dir: tempfile::TempDir,
        root: PathBuf,
        env: InstallEnv,
    }

    fn scratch() -> Scratch {
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap();
        let home = root.join("home");
        let project = home.join("project");
        for path in [&project, &root.join("bin")] {
            std::fs::create_dir_all(path).unwrap();
        }
        let path = std::env::join_paths([root.join("bin"), PathBuf::from("/usr/bin")]).unwrap();
        let env = InstallEnv {
            home,
            cwd: project,
            path,
            codex_home: Some(root.join("codex")),
            copilot_home: None,
            claude_config_dir: Some(root.join("claude")),
            qnx_mac_vars: Vec::new(),
        };
        Scratch {
            _dir: dir,
            root,
            env,
        }
    }

    fn options(client: Client) -> UninstallOptions {
        UninstallOptions {
            client,
            scope: Scope::User,
            output: Output::Write,
            json: false,
        }
    }

    fn run(s: &Scratch, options: &UninstallOptions) -> Outcome {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(uninstall_with(options, &s.env))
    }

    fn write(path: &Path, text: &str) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, text).unwrap();
    }

    /// A stand-in for a client's command: records its arguments, one call per line, and prints
    /// what `list` gives for `mcp list`.
    fn fake_cli(s: &Scratch, name: &str, list: &str) -> PathBuf {
        let calls = s.root.join(format!("{name}.calls"));
        let script = format!(
            "#!/bin/sh\necho \"$*\" >> '{}'\nif [ \"$2\" = list ]; then printf '%s' '{list}'; fi\nexit 0\n",
            calls.display()
        );
        let program = s.root.join("bin").join(name);
        std::fs::write(&program, script).unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
        calls
    }

    const OWN: &str = r#"{"command": "/opt/homebrew/opt/qnx-mac/bin/qnx-mac", "args": ["mcp", "serve"], "env": {"PATH": "/usr/bin"}}"#;

    fn desktop(s: &Scratch) -> PathBuf {
        s.env
            .home
            .join("Library/Application Support/Claude/claude_desktop_config.json")
    }

    #[test]
    fn claude_desktop_s_entry_goes_and_everything_else_stays_in_order() {
        let s = scratch();
        let file = desktop(&s);
        let text = format!(
            "{{\n  \"globalShortcut\": \"Alt+Space\",\n  \"mcpServers\": {{\n    \"before\": {{\"command\": \"/a\"}},\n    \"qnx-mac\": {OWN},\n    \"after\": {{\"command\": \"/b\"}}\n  }},\n  \"preferences\": {{\"x\": 1}}\n}}\n"
        );
        write(&file, &text);
        let printed = run(
            &s,
            &UninstallOptions {
                output: Output::Print,
                ..options(Client::ClaudeDesktop)
            },
        );
        assert_eq!(printed.state, State::WouldRemove, "{printed:?}");
        assert_eq!(std::fs::read_to_string(&file).unwrap(), text);
        let outcome = run(&s, &options(Client::ClaudeDesktop));
        assert_eq!(outcome.state, State::Removed, "{outcome:?}");
        let after: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
        let keys: Vec<&String> = after.as_object().unwrap().keys().collect();
        assert_eq!(keys, ["globalShortcut", "mcpServers", "preferences"]);
        let servers: Vec<&String> = after["mcpServers"].as_object().unwrap().keys().collect();
        assert_eq!(servers, ["before", "after"]);
        assert_eq!(after["preferences"]["x"], 1);
        // Again: nothing left to remove.
        assert_eq!(
            run(&s, &options(Client::ClaudeDesktop)).state,
            State::Absent
        );
    }

    /// A key twice anywhere in the file: the parser would keep one, so the file is left as it is.
    #[test]
    fn a_file_with_a_key_twice_is_left_and_said() {
        let s = scratch();
        let file = desktop(&s);
        for (text, key) in [
            (
                format!(
                    "{{\"mcpServers\": {{\"a\": {{\"command\": \"/1\"}}, \"a\": {{\"command\": \"/2\"}}, \"qnx-mac\": {OWN}}}}}"
                ),
                "mcpServers.a",
            ),
            (
                format!(
                    "{{\"mcpServers\": {{\"qnx-mac\": {OWN}}}, \"x\": [1, {{\"k\": 1, \"k\": 2}}]}}"
                ),
                "x[1].k",
            ),
            (
                format!("{{\"theme\": 1, \"mcpServers\": {{\"qnx-mac\": {OWN}}}, \"theme\": 2}}"),
                "theme",
            ),
        ] {
            write(&file, &text);
            for output in [Output::Print, Output::Write] {
                let outcome = run(
                    &s,
                    &UninstallOptions {
                        output,
                        ..options(Client::ClaudeDesktop)
                    },
                );
                assert_eq!(outcome.state, State::Manual, "{outcome:?}");
                assert!(
                    outcome
                        .detail
                        .contains(&format!("the key {key} more than once")),
                    "{outcome:?}"
                );
                assert_eq!(std::fs::read_to_string(&file).unwrap(), text);
            }
        }
        assert_eq!(duplicate_key(r#"{"a": {"b": 1}, "c": {"b": 2}}"#), None);
        assert_eq!(duplicate_key(r#"[{"a": 1}, {"a": 2}]"#), None);
    }

    /// The file as it was just before uninstall changed it is kept, beside install's first backup,
    /// which stays as it was.
    #[test]
    fn the_file_before_uninstall_is_kept() {
        let s = scratch();
        let file = desktop(&s);
        let installed = format!("{{\"mcpServers\": {{\"qnx-mac\": {OWN}}}}}");
        write(&file, "{}");
        write(
            &PathBuf::from(format!("{}.qnx-mac-backup", file.display())),
            "{}\n",
        );
        let before =
            format!("{{\"mcpServers\": {{\"qnx-mac\": {OWN}, \"new\": {{\"command\": \"/n\"}}}}}}");
        write(&file, &before);
        let outcome = run(&s, &options(Client::ClaudeDesktop));
        assert_eq!(outcome.state, State::Removed, "{outcome:?}");
        let backup = PathBuf::from(format!("{}.qnx-mac-uninstall-backup", file.display()));
        assert_eq!(std::fs::read_to_string(&backup).unwrap(), before);
        assert!(
            outcome.detail.contains(&backup.display().to_string()),
            "{outcome:?}"
        );
        assert_eq!(
            std::fs::read_to_string(format!("{}.qnx-mac-backup", file.display())).unwrap(),
            "{}\n"
        );
        // A second uninstall keeps the file as it was just before that one.
        write(&file, &installed);
        assert_eq!(
            run(&s, &options(Client::ClaudeDesktop)).state,
            State::Removed
        );
        assert_eq!(std::fs::read_to_string(&backup).unwrap(), installed);
    }

    #[test]
    fn another_program_s_entry_is_left() {
        let s = scratch();
        let file = desktop(&s);
        let text = r#"{"mcpServers": {"qnx-mac": {"command": "/usr/local/bin/other", "args": ["mcp", "serve"]}}}"#;
        write(&file, text);
        let outcome = run(&s, &options(Client::ClaudeDesktop));
        assert_eq!(outcome.state, State::Foreign, "{outcome:?}");
        assert!(outcome.ok());
        assert_eq!(std::fs::read_to_string(&file).unwrap(), text);
    }

    #[test]
    fn a_missing_file_or_one_with_comments() {
        let s = scratch();
        let outcome = run(&s, &options(Client::ClaudeDesktop));
        assert_eq!(outcome.state, State::Absent);
        assert!(!desktop(&s).exists());
        let file = desktop(&s);
        let text = format!("// mine\n{{\"mcpServers\": {{\"qnx-mac\": {OWN}}}}}\n");
        write(&file, &text);
        let outcome = run(&s, &options(Client::ClaudeDesktop));
        assert_eq!(outcome.state, State::Manual, "{outcome:?}");
        assert!(!outcome.ok());
        assert_eq!(std::fs::read_to_string(&file).unwrap(), text);
    }

    #[test]
    fn vs_code_s_user_and_project_files() {
        let s = scratch();
        let user = s.env.home.join(".copilot/mcp-config.json");
        write(
            &user,
            &format!("{{\"mcpServers\": {{\"qnx-mac\": {OWN}, \"x\": {{}}}}}}"),
        );
        assert_eq!(run(&s, &options(Client::VsCode)).state, State::Removed);
        let after: Value = serde_json::from_str(&std::fs::read_to_string(&user).unwrap()).unwrap();
        assert!(after["mcpServers"].get("qnx-mac").is_none());
        assert!(after["mcpServers"].get("x").is_some());
        let project = s.env.cwd.join(".mcp.json");
        write(
            &project,
            &format!("{{\"mcpServers\": {{\"qnx-mac\": {OWN}}}}}"),
        );
        let outcome = run(
            &s,
            &UninstallOptions {
                scope: Scope::Project,
                ..options(Client::VsCode)
            },
        );
        assert_eq!(outcome.state, State::Removed, "{outcome:?}");
        assert_eq!(outcome.file.as_deref(), Some(project.as_path()));
    }

    #[test]
    fn claude_code_s_entry_goes_through_claude_mcp_remove() {
        let s = scratch();
        let config = s.root.join("claude/.claude.json");
        write(
            &config,
            &format!("{{\"mcpServers\": {{\"qnx-mac\": {OWN}}}, \"other\": 1}}"),
        );
        // Without the command: said, nothing changed; --print says the same, not would_remove.
        let printed = run(
            &s,
            &UninstallOptions {
                output: Output::Print,
                ..options(Client::ClaudeCode)
            },
        );
        assert_eq!(printed.state, State::Manual, "{printed:?}");
        let outcome = run(&s, &options(Client::ClaudeCode));
        assert_eq!(outcome.state, State::Manual, "{outcome:?}");
        assert_eq!(
            outcome.command.as_deref(),
            Some("claude mcp remove --scope user qnx-mac")
        );
        let calls = fake_cli(&s, "claude", "");
        let outcome = run(&s, &options(Client::ClaudeCode));
        assert_eq!(outcome.state, State::Removed, "{outcome:?}");
        assert_eq!(
            std::fs::read_to_string(&calls).unwrap(),
            "mcp remove --scope user qnx-mac\n"
        );
        // Another program's server isn't removed.
        write(
            &config,
            r#"{"mcpServers": {"qnx-mac": {"command": "/x/other", "args": []}}}"#,
        );
        assert_eq!(run(&s, &options(Client::ClaudeCode)).state, State::Foreign);
        assert_eq!(std::fs::read_to_string(&calls).unwrap().lines().count(), 1);
    }

    #[test]
    fn codex_s_entry_goes_through_codex_mcp_remove() {
        let s = scratch();
        let own = format!(r#"[{{"name":"qnx-mac","transport":{OWN}}}]"#).replace('\n', "");
        let calls = fake_cli(&s, "codex", &own);
        let printed = run(
            &s,
            &UninstallOptions {
                output: Output::Print,
                ..options(Client::Codex)
            },
        );
        assert_eq!(printed.state, State::WouldRemove, "{printed:?}");
        assert_eq!(
            std::fs::read_to_string(&calls).unwrap(),
            "mcp list --json\n"
        );
        let outcome = run(&s, &options(Client::Codex));
        assert_eq!(outcome.state, State::Removed, "{outcome:?}");
        assert!(
            std::fs::read_to_string(&calls)
                .unwrap()
                .ends_with("mcp remove qnx-mac\n")
        );
        let foreign = r#"[{"name":"qnx-mac","transport":{"type":"stdio","command":"/opt/other"}}]"#;
        let calls = fake_cli(&s, "codex", foreign);
        std::fs::remove_file(&calls).unwrap();
        assert_eq!(run(&s, &options(Client::Codex)).state, State::Foreign);
        assert_eq!(
            std::fs::read_to_string(&calls).unwrap(),
            "mcp list --json\n"
        );
    }

    #[test]
    fn codex_without_its_command_and_zed_are_said() {
        let s = scratch();
        let toml = s.root.join("codex/config.toml");
        write(
            &toml,
            "[mcp_servers.qnx-mac]\ncommand = \"/x/bin/qnx-mac\"\n",
        );
        let outcome = run(&s, &options(Client::Codex));
        assert_eq!(outcome.state, State::Manual, "{outcome:?}");
        assert!(std::fs::read_to_string(&toml).unwrap().contains("qnx-mac"));
        assert_eq!(run(&s, &options(Client::Zed)).state, State::Absent);
        let zed = s.env.home.join(".config/zed/settings.json");
        write(
            &zed,
            "// settings\n{\"context_servers\": {\"qnx-mac\": {}}}\n",
        );
        assert_eq!(run(&s, &options(Client::Zed)).state, State::Manual);
    }

    #[test]
    fn the_json_outcome_has_every_field() {
        let s = scratch();
        let json = run(&s, &options(Client::ClaudeDesktop)).json();
        for key in [
            "ok", "client", "scope", "state", "file", "command", "detail",
        ] {
            assert!(json.get(key).is_some(), "{key} in {json}");
        }
        assert_eq!(json["state"], "absent");
        assert_eq!(json["client"], "claude-desktop");
    }
}
