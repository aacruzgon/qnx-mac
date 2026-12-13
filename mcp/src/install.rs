//! `qnx-mac-mcp install`: the qnx-mac entry in a client's MCP configuration (docs/mcp.md, "What
//! install writes").
//!
//! The entry always runs the absolute path of `bin/qnx-mac` with `mcp serve`, an explicit `PATH`
//! (apps started from the Dock have launchd's, without Homebrew or the container runtime), and any
//! `QNX_MAC_*` setting of the installing shell. JSON files are merged with a real parser, keeping
//! their keys in order; a file that isn't strict JSON (Zed's settings have comments) is never
//! rewritten. A `qnx-mac` entry that another program wrote is replaced only with `--force`.

use std::ffi::OsString;
use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use anyhow::{Context as _, bail};
use serde_json::{Map, Value};

use crate::options::{Client, InstallOptions, OptIn, Output, Replace, Scope};
use crate::process::{Environment, Spawn};

/// The directories every entry's `PATH` ends with: launchd's.
const SYSTEM_PATH: [&str; 4] = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"];

/// The programs whose directories go first in the entry's `PATH`.
const PATH_PROGRAMS: [&str; 3] = ["docker", "qemu-system-aarch64", "ssh"];

/// What install reads from its surroundings, so that tests can give their own.
#[derive(Debug, Clone)]
pub struct InstallEnv {
    /// The home directory.
    pub home: PathBuf,
    /// The current directory.
    pub cwd: PathBuf,
    /// The installing shell's `PATH`.
    pub path: OsString,
    /// `$CODEX_HOME`.
    pub codex_home: Option<PathBuf>,
    /// `$COPILOT_HOME`.
    pub copilot_home: Option<PathBuf>,
    /// `$CLAUDE_CONFIG_DIR`.
    pub claude_config_dir: Option<PathBuf>,
    /// Every `QNX_MAC_*` variable, sorted.
    pub qnx_mac_vars: Vec<(String, String)>,
}

impl InstallEnv {
    /// This process's surroundings.
    pub fn from_process() -> anyhow::Result<Self> {
        let var = |name: &str| {
            std::env::var_os(name)
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
        };
        let mut qnx_mac_vars: Vec<(String, String)> = std::env::vars()
            .filter(|(name, _)| name.starts_with("QNX_MAC_"))
            .collect();
        qnx_mac_vars.sort();
        Ok(Self {
            home: var("HOME").context("HOME isn't set")?,
            cwd: std::env::current_dir().context("couldn't read the current directory")?,
            path: std::env::var_os("PATH").unwrap_or_default(),
            codex_home: var("CODEX_HOME"),
            copilot_home: var("COPILOT_HOME"),
            claude_config_dir: var("CLAUDE_CONFIG_DIR"),
            qnx_mac_vars,
        })
    }

    pub(crate) fn find(&self, program: &str) -> Option<PathBuf> {
        std::env::split_paths(&self.path)
            .map(|dir| dir.join(program))
            .find(|path| path.is_file())
    }
}

/// The server entry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServerEntry {
    /// The absolute path of `bin/qnx-mac`.
    pub command: String,
    /// `mcp serve` and the server's options.
    pub args: Vec<String>,
    /// `PATH` and the `QNX_MAC_*` settings.
    pub env: Vec<(String, String)>,
}

impl ServerEntry {
    /// The entry as JSON, with `"type": "stdio"` for the clients whose files have it.
    pub fn json(&self, typed: bool) -> Value {
        let mut entry = Map::new();
        if typed {
            entry.insert("type".into(), "stdio".into());
        }
        entry.insert("command".into(), self.command.clone().into());
        entry.insert(
            "args".into(),
            self.args.iter().cloned().map(Value::from).collect(),
        );
        let env: Map<String, Value> = self
            .env
            .iter()
            .map(|(k, v)| (k.clone(), Value::from(v.clone())))
            .collect();
        entry.insert("env".into(), Value::Object(env));
        Value::Object(entry)
    }

    /// The entry as Codex's TOML table.
    pub fn toml(&self) -> String {
        let args: Vec<String> = self.args.iter().map(|arg| toml_string(arg)).collect();
        let mut text = format!(
            "[mcp_servers.qnx-mac]\ncommand = {}\nargs = [{}]\n\n[mcp_servers.qnx-mac.env]\n",
            toml_string(&self.command),
            args.join(", ")
        );
        for (name, value) in &self.env {
            let _infallible = writeln!(text, "{name} = {}", toml_string(value));
        }
        text
    }

    /// The entry for Zed's `context_servers`, with Zed's 60-second timeout made explicit.
    pub fn zed(&self) -> Value {
        let mut entry = self.json(false);
        if let Value::Object(map) = &mut entry {
            map.insert("timeout".into(), Value::from(60));
        }
        let mut servers = Map::new();
        servers.insert("qnx-mac".into(), entry);
        let mut outer = Map::new();
        outer.insert("context_servers".into(), Value::Object(servers));
        Value::Object(outer)
    }
}

fn toml_string(text: &str) -> String {
    let mut out = String::from("\"");
    for c in text.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            c if c.is_control() => {
                let _infallible = write!(out, "\\u{:04X}", u32::from(c));
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// The entry's `PATH`: the directories of docker, QEMU and ssh in the installing shell, then
/// launchd's, without duplicates.
pub fn entry_path(env: &InstallEnv) -> String {
    let mut dirs: Vec<String> = Vec::new();
    let mut add = |dir: String| {
        if !dirs.contains(&dir) {
            dirs.push(dir);
        }
    };
    for program in PATH_PROGRAMS {
        if let Some(dir) = env
            .find(program)
            .and_then(|path| path.parent().map(|dir| dir.display().to_string()))
        {
            add(dir);
        }
    }
    for dir in SYSTEM_PATH {
        add(dir.to_owned());
    }
    dirs.join(":")
}

fn is_project(dir: &Path, home: &Path) -> bool {
    let canonical = |path: &Path| std::fs::canonicalize(path).unwrap_or_else(|_| path.to_owned());
    let dir = canonical(dir);
    dir != Path::new("/") && dir != canonical(home)
}

/// The entry install writes, and a note to show with it.
pub fn entry(
    options: &InstallOptions,
    env: &InstallEnv,
) -> anyhow::Result<(ServerEntry, Option<String>)> {
    let canonical = std::fs::canonicalize(&options.qnx_mac)
        .with_context(|| format!("couldn't find {}", options.qnx_mac.display()))?;
    // An absolute path is kept as given, links and all: an installation passes its stable path
    // (Homebrew's opt prefix, a link to this version's folder), which leads to the new version after
    // an upgrade, where the real path would name a folder that `brew cleanup` removes.
    let qnx_mac = if options.qnx_mac.is_absolute() {
        options.qnx_mac.clone()
    } else {
        canonical
    };
    let mut args = vec!["mcp".to_owned(), "serve".to_owned()];
    let mut note = None;
    if options.scope == Scope::User {
        let roots = if options.roots.is_empty() && is_project(&env.cwd, &env.home) {
            vec![env.cwd.clone()]
        } else {
            options.roots.clone()
        };
        if roots.is_empty() {
            if options.client == Client::ClaudeDesktop {
                bail!(
                    "Claude Desktop has no project directory, so the server needs a root: add --root <your project directory>, \
                     for example: qnx-mac mcp install --client claude-desktop --root {}",
                    env.home.join("my-qnx-project").display()
                );
            }
            note = Some(
                "No --root was given and the current directory isn't a project, so the server uses the directory the client \
                 starts it in. Add --root <dir> to name one."
                    .to_owned(),
            );
        }
        for root in roots {
            let root = if root.is_absolute() {
                root
            } else {
                env.cwd.join(root)
            };
            let canonical = std::fs::canonicalize(&root)
                .with_context(|| format!("the root {} doesn't exist", root.display()))?;
            if !canonical.is_dir() {
                bail!("the root {} isn't a directory", canonical.display());
            }
            args.push("--root".into());
            args.push(canonical.display().to_string());
        }
    }
    if options.vm_shell == OptIn::Enabled {
        args.push("--allow-vm-shell".into());
    }
    if options.gdb_console == OptIn::Enabled {
        args.push("--allow-gdb-console".into());
    }
    if options.serial == OptIn::Enabled {
        args.push("--allow-serial".into());
    }
    for (option, value) in &options.limits {
        args.push((*option).to_owned());
        args.push(value.clone());
    }
    let mut vars = vec![("PATH".to_owned(), entry_path(env))];
    vars.extend(env.qnx_mac_vars.iter().cloned());
    Ok((
        ServerEntry {
            command: qnx_mac.display().to_string(),
            args,
            env: vars,
        },
        note,
    ))
}

/// Why a configuration file couldn't be merged.
#[derive(Debug, thiserror::Error)]
pub enum MergeError {
    /// It isn't strict JSON.
    #[error("it isn't plain JSON (it may have comments)")]
    NotJson(#[source] serde_json::Error),
    /// Its top level, or the servers object, isn't an object.
    #[error("{0} isn't a JSON object")]
    NotAnObject(&'static str),
    /// A `qnx-mac` entry another program wrote.
    #[error("it already has a qnx-mac entry that runs {command}")]
    Foreign {
        /// What that entry runs.
        command: String,
    },
    /// A number `serde_json` would write back as a different number (beyond 64 bits, or with more
    /// digits than a double holds).
    #[error("it holds the number {0}, which install can't write back exactly")]
    LossyNumber(String),
    /// The merged file couldn't be written out as JSON.
    #[error("the merged file couldn't be written as JSON")]
    Serialize(#[source] serde_json::Error),
    /// An object with a key twice, which a parser keeps once: writing the file back would lose one.
    #[error("it has the key {0} more than once, which a rewrite would keep only once")]
    DuplicateKey(String),
}

/// The first key that an object of a JSON text holds more than once, as a path (`mcpServers.a`,
/// `list[2].b`), or `None`. Every object counts: the whole file is written back.
pub(crate) fn duplicate_key(text: &str) -> Option<String> {
    use serde::de::{Deserialize, Deserializer, MapAccess, SeqAccess, Visitor};
    use std::collections::HashSet;

    /// The path of the first duplicate key in a value, relative to it.
    struct First(Option<String>);

    impl<'de> Deserialize<'de> for First {
        fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
            deserializer.deserialize_any(FirstVisitor)
        }
    }

    struct FirstVisitor;

    impl<'de> Visitor<'de> for FirstVisitor {
        type Value = First;

        fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            formatter.write_str("JSON")
        }

        fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<First, A::Error> {
            let mut seen = HashSet::new();
            let mut found = None;
            while let Some(key) = map.next_key::<String>()? {
                let First(inner) = map.next_value::<First>()?;
                if found.is_none() {
                    if let Some(inner) = inner {
                        found = Some(if inner.starts_with('[') {
                            format!("{key}{inner}")
                        } else {
                            format!("{key}.{inner}")
                        });
                    } else if !seen.insert(key.clone()) {
                        found = Some(key);
                    }
                }
            }
            Ok(First(found))
        }

        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<First, A::Error> {
            let mut found = None;
            let mut index = 0_usize;
            while let Some(First(inner)) = seq.next_element::<First>()? {
                if found.is_none()
                    && let Some(inner) = inner
                {
                    found = Some(if inner.starts_with('[') {
                        format!("[{index}]{inner}")
                    } else {
                        format!("[{index}].{inner}")
                    });
                }
                index += 1;
            }
            Ok(First(found))
        }

        fn visit_bool<E>(self, _: bool) -> Result<First, E> {
            Ok(First(None))
        }
        fn visit_i64<E>(self, _: i64) -> Result<First, E> {
            Ok(First(None))
        }
        fn visit_u64<E>(self, _: u64) -> Result<First, E> {
            Ok(First(None))
        }
        fn visit_f64<E>(self, _: f64) -> Result<First, E> {
            Ok(First(None))
        }
        fn visit_str<E>(self, _: &str) -> Result<First, E> {
            Ok(First(None))
        }
        fn visit_unit<E>(self) -> Result<First, E> {
            Ok(First(None))
        }
    }

    serde_json::from_str::<First>(text)
        .ok()
        .and_then(|First(found)| found)
}

/// Whether an existing entry is one install wrote: it runs a `bin/qnx-mac` as `mcp serve`. Only
/// the entry named `qnx-mac` is ever looked at; entries under other names are never changed,
/// whatever they run.
pub(crate) fn is_own(entry: &Value) -> bool {
    let runs_qnx_mac = entry
        .get("command")
        .and_then(Value::as_str)
        .is_some_and(|command| command.ends_with("/bin/qnx-mac"));
    let serves = entry
        .get("args")
        .and_then(Value::as_array)
        .is_some_and(|args| {
            args.get(..2)
                .is_some_and(|first| first == [Value::from("mcp"), Value::from("serve")])
        });
    runs_qnx_mac && serves
}

/// The first number in a JSON text that `serde_json` (without `arbitrary_precision`, which would
/// change how rmcp reads numbers too) would write back as a different number.
pub(crate) fn lossy_number(text: &str) -> Option<String> {
    let mut chars = text.char_indices().peekable();
    while let Some((start, c)) = chars.next() {
        if c == '"' {
            // Skip the string, escapes included.
            while let Some((_, c)) = chars.next() {
                match c {
                    '\\' => {
                        chars.next();
                    }
                    '"' => break,
                    _ => {}
                }
            }
            continue;
        }
        if c != '-' && !c.is_ascii_digit() {
            continue;
        }
        let mut end = start + c.len_utf8();
        while let Some(&(at, next)) = chars.peek() {
            if next.is_ascii_digit() || "+-.eE".contains(next) {
                end = at + next.len_utf8();
                chars.next();
            } else {
                break;
            }
        }
        let token = text.get(start..end).unwrap_or_default();
        let kept = serde_json::from_str::<serde_json::Number>(token)
            .ok()
            .and_then(|number| Some(decimal(&number.to_string())? == decimal(token)?));
        if kept != Some(true) {
            return Some(token.to_owned());
        }
    }
    None
}

/// A decimal number's value as (negative, significant digits, power of ten), the same for `1e3`,
/// `1000` and `1000.0`; zero is (false, "0", 0) whatever its sign.
fn decimal(text: &str) -> Option<(bool, String, i64)> {
    let (negative, text) = match text.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, text),
    };
    let (mantissa, exponent) = match text.split_once(['e', 'E']) {
        Some((mantissa, exponent)) => (mantissa, exponent.parse::<i64>().ok()?),
        None => (text, 0),
    };
    let (whole, fraction) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    let digits = format!("{whole}{fraction}");
    let mut exponent = exponent.checked_sub(i64::try_from(fraction.len()).ok()?)?;
    let digits = digits.trim_start_matches('0');
    let trimmed = digits.trim_end_matches('0');
    exponent = exponent.checked_add(i64::try_from(digits.len() - trimmed.len()).ok()?)?;
    if trimmed.is_empty() {
        return Some((false, "0".to_owned(), 0));
    }
    Some((negative, trimmed.to_owned(), exponent))
}

/// Merges `entry` as `<servers_key>.qnx-mac` into a configuration file's text (or a new file),
/// keeping everything else and its order.
pub fn merge(
    existing: Option<&str>,
    servers_key: &'static str,
    entry: Value,
    replace: Replace,
) -> Result<String, MergeError> {
    let mut root = match existing.map(str::trim) {
        None | Some("") => Map::new(),
        Some(text) => match serde_json::from_str::<Value>(text).map_err(MergeError::NotJson)? {
            Value::Object(map) => {
                if let Some(number) = lossy_number(text) {
                    return Err(MergeError::LossyNumber(number));
                }
                if let Some(key) = duplicate_key(text) {
                    return Err(MergeError::DuplicateKey(key));
                }
                map
            }
            _ => return Err(MergeError::NotAnObject("the file")),
        },
    };
    let servers = root
        .entry(servers_key)
        .or_insert_with(|| Value::Object(Map::new()));
    let Value::Object(servers) = servers else {
        return Err(MergeError::NotAnObject(servers_key));
    };
    if let Some(old) = servers.get("qnx-mac")
        && !is_own(old)
        && replace == Replace::OwnOnly
    {
        let command = old
            .get("command")
            .and_then(Value::as_str)
            .unwrap_or("something else")
            .to_owned();
        return Err(MergeError::Foreign { command });
    }
    servers.insert("qnx-mac".into(), entry);
    let mut text =
        serde_json::to_string_pretty(&Value::Object(root)).map_err(MergeError::Serialize)?;
    text.push('\n');
    Ok(text)
}

/// The file a configuration path names: itself, or the regular file its symbolic links lead to,
/// so that a configuration kept elsewhere (a dotfiles checkout) is edited where it lives and the
/// link stays a link.
fn resolve_target(path: &Path) -> anyhow::Result<PathBuf> {
    let link = match std::fs::symlink_metadata(path) {
        Ok(meta) => meta.file_type().is_symlink(),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(path.to_owned()),
        Err(error) => {
            return Err(error).with_context(|| format!("couldn't read {}", path.display()));
        }
    };
    let target = if link {
        std::fs::canonicalize(path).with_context(|| {
            format!(
                "{} is a symbolic link to a file that doesn't exist; create the file it points to, or remove the link",
                path.display()
            )
        })?
    } else {
        path.to_owned()
    };
    let meta = std::fs::metadata(&target)
        .with_context(|| format!("couldn't read {}", target.display()))?;
    if !meta.is_file() {
        bail!(
            "{} isn't a regular file, so install leaves it alone",
            target.display()
        );
    }
    Ok(target)
}

/// Which copy of the file as it was [`write_file_backing_up`] keeps.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Backup {
    /// `<file>.qnx-mac-backup`, made the first time only: the file before qnx-mac ever changed it.
    First,
    /// `<file>.qnx-mac-uninstall-backup`, made anew each time: the file just before uninstall
    /// changed it. The first backup stays as it is.
    Uninstall,
}

/// Writes a file through a temporary file in the same directory, keeping the original's mode, and
/// keeps a copy of the original as `<file>.qnx-mac-backup` the first time. A symbolic link is
/// followed: the file it leads to is written, with the backup and the temporary file beside it.
pub(crate) fn write_file(path: &Path, text: &str) -> anyhow::Result<Written> {
    write_file_backing_up(path, text, Backup::First)
}

/// [`write_file`], keeping the copy `backup` says.
pub(crate) fn write_file_backing_up(
    path: &Path,
    text: &str,
    backup_kind: Backup,
) -> anyhow::Result<Written> {
    use std::os::unix::fs::PermissionsExt as _;
    let path = &resolve_target(path)?;
    let dir = path.parent().context("the file has no directory")?;
    std::fs::create_dir_all(dir).with_context(|| format!("couldn't create {}", dir.display()))?;
    let mut backup = None;
    let mode = match std::fs::metadata(path) {
        Ok(meta) => {
            let (suffix, again) = match backup_kind {
                Backup::First => ("qnx-mac-backup", false),
                Backup::Uninstall => ("qnx-mac-uninstall-backup", true),
            };
            let copy = PathBuf::from(format!("{}.{suffix}", path.display()));
            if again || !copy.exists() {
                std::fs::copy(path, &copy)
                    .with_context(|| format!("couldn't back up {}", path.display()))?;
                backup = Some(copy);
            }
            meta.permissions().mode()
        }
        Err(_) => 0o644,
    };
    let temporary = dir.join(format!(
        ".{}.qnx-mac-{}",
        path.file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("config"),
        std::process::id()
    ));
    std::fs::write(&temporary, text)
        .with_context(|| format!("couldn't write {}", temporary.display()))?;
    std::fs::set_permissions(&temporary, std::fs::Permissions::from_mode(mode))?;
    std::fs::rename(&temporary, path)
        .with_context(|| format!("couldn't replace {}", path.display()))?;
    Ok(Written {
        file: path.clone(),
        backup,
    })
}

/// What [`write_file`] wrote.
#[derive(Debug)]
pub(crate) struct Written {
    /// The file written: the path given, or the file its links lead to.
    pub(crate) file: PathBuf,
    /// The copy of the file as it was, when one was made.
    pub(crate) backup: Option<PathBuf>,
}

/// What install did, to print.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Report {
    /// The lines, in order.
    pub lines: Vec<String>,
}

impl Report {
    fn say(&mut self, line: impl Into<String>) {
        self.lines.push(line.into());
    }
}

/// Merges the entry into a JSON file, or prints it when the file can't be merged or `--print` is
/// given.
fn merge_into(
    report: &mut Report,
    file: &Path,
    servers_key: &'static str,
    entry: Value,
    options: &InstallOptions,
    next: &str,
) -> anyhow::Result<()> {
    let existing = match std::fs::read_to_string(file) {
        Ok(text) => Some(text),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => {
            return Err(error).with_context(|| format!("couldn't read {}", file.display()));
        }
    };
    let mut snippet = Map::new();
    let mut servers = Map::new();
    servers.insert("qnx-mac".into(), entry.clone());
    snippet.insert(servers_key.into(), Value::Object(servers));
    let snippet = serde_json::to_string_pretty(&Value::Object(snippet))
        .context("the entry couldn't be written as JSON")?;
    match merge(existing.as_deref(), servers_key, entry, options.replace) {
        Ok(text) if options.output == Output::Print => {
            report.say(format!("Would write {}:", file.display()));
            report.say(text.trim_end());
        }
        Ok(text) => {
            let written = write_file(file, &text)?;
            if written.file == file {
                report.say(format!(
                    "Wrote {servers_key}.qnx-mac in {}.",
                    file.display()
                ));
            } else {
                report.say(format!(
                    "Wrote {servers_key}.qnx-mac in {}, which {} links to.",
                    written.file.display(),
                    file.display()
                ));
            }
            if let Some(backup) = written.backup {
                report.say(format!(
                    "The file as it was is kept as {}.",
                    backup.display()
                ));
            }
            report.say(next);
        }
        Err(MergeError::Foreign { command }) => bail!(
            "{} already has a qnx-mac entry that runs {command}, which qnx-mac didn't write; add --force to replace it",
            file.display()
        ),
        Err(error) => {
            report.say(format!(
                "{} wasn't changed: {error}. Add this to it yourself:",
                file.display()
            ));
            report.say(snippet);
        }
    }
    Ok(())
}

/// Runs a client's CLI, returning whether it succeeded and what it said.
pub(crate) async fn run_cli(
    env: &InstallEnv,
    program: &Path,
    args: &[String],
) -> anyhow::Result<(bool, String)> {
    let environment = Environment::compute(
        Some(env.path.as_os_str()),
        Some(&env.home),
        Path::is_dir,
        |_| true,
    );
    let mut child = Spawn::new(program)
        .args(args)
        .start(&environment)
        .with_context(|| format!("couldn't run {}", program.display()))?;
    let (stdout, stderr) = (child.stdout.take(), child.stderr.take());
    let read = |stream: Option<tokio::process::ChildStdout>| async move {
        match stream {
            Some(stream) => crate::process::read_capped(stream, 64 * 1024)
                .await
                .map(|(bytes, _)| bytes)
                .unwrap_or_default(),
            None => Vec::new(),
        }
    };
    let err = async move {
        match stderr {
            Some(stream) => crate::process::read_capped(stream, 64 * 1024)
                .await
                .map(|(bytes, _)| bytes)
                .unwrap_or_default(),
            None => Vec::new(),
        }
    };
    let (out, err) = tokio::join!(read(stdout), err);
    let status = child.wait().await?;
    let text = format!(
        "{}{}",
        String::from_utf8_lossy(&out),
        String::from_utf8_lossy(&err)
    );
    Ok((status.code == Some(0), text.trim().to_owned()))
}

pub(crate) fn shell_words(words: &[String]) -> String {
    words
        .iter()
        .map(|word| {
            if !word.is_empty()
                && word
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-_./:=@,+".contains(&b))
            {
                word.clone()
            } else {
                format!("'{}'", word.replace('\'', "'\\''"))
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

async fn claude_code(
    report: &mut Report,
    entry: &ServerEntry,
    options: &InstallOptions,
    env: &InstallEnv,
) -> anyhow::Result<()> {
    if options.scope == Scope::Project {
        let next = "Claude Code asks to approve the project's server the next time it starts in this directory.";
        return merge_into(
            report,
            &env.cwd.join(".mcp.json"),
            "mcpServers",
            entry.json(true),
            options,
            next,
        );
    }
    let json = entry.json(true).to_string();
    let add = vec![
        "mcp".to_owned(),
        "add-json".into(),
        "--scope".into(),
        "user".into(),
        "qnx-mac".into(),
        json,
    ];
    let Some(claude) = env.find("claude") else {
        report.say("The claude command isn't on PATH. Run this to add qnx-mac to Claude Code:");
        report.say(format!("claude {}", shell_words(&add)));
        return Ok(());
    };
    if options.output == Output::Print {
        report.say("Would run:");
        report.say(format!("claude {}", shell_words(&add)));
        return Ok(());
    }
    // The user configuration is where `claude mcp add-json --scope user` writes.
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
    if let Some(old) = existing {
        if !is_own(&old) && options.replace == Replace::OwnOnly {
            let command = old
                .get("command")
                .and_then(Value::as_str)
                .unwrap_or("something else");
            bail!(
                "Claude Code already has a qnx-mac server that runs {command}, which qnx-mac didn't add; add --force to replace it"
            );
        }
        let remove = ["mcp", "remove", "--scope", "user", "qnx-mac"].map(str::to_owned);
        let (ok, said) = run_cli(env, &claude, &remove).await?;
        if !ok {
            bail!("claude mcp remove failed: {said}");
        }
    }
    let (ok, said) = run_cli(env, &claude, &add).await?;
    if !ok {
        bail!("claude mcp add-json failed: {said}");
    }
    report.say(format!(
        "Added qnx-mac to Claude Code's user configuration ({said})."
    ));
    report.say("Start a new Claude Code session; claude mcp list shows the server.");
    Ok(())
}

async fn codex(
    report: &mut Report,
    entry: &ServerEntry,
    options: &InstallOptions,
    env: &InstallEnv,
) -> anyhow::Result<()> {
    if options.scope == Scope::Project {
        report.say(
            "codex mcp add writes only the user configuration, so nothing was written. Add this to .codex/config.toml in the project:",
        );
        report.say(entry.toml().trim_end());
        return Ok(());
    }
    let mut add = vec!["mcp".to_owned(), "add".into(), "qnx-mac".into()];
    for (name, value) in &entry.env {
        add.push("--env".into());
        add.push(format!("{name}={value}"));
    }
    add.push("--".into());
    add.push(entry.command.clone());
    add.extend(entry.args.iter().cloned());
    let Some(codex) = env.find("codex") else {
        let file = env
            .codex_home
            .clone()
            .unwrap_or_else(|| env.home.join(".codex"))
            .join("config.toml");
        report.say(format!(
            "The codex command isn't on PATH. Add this to {}:",
            file.display()
        ));
        report.say(entry.toml().trim_end());
        return Ok(());
    };
    if options.output == Output::Print {
        report.say("Would run:");
        report.say(format!("codex {}", shell_words(&add)));
        return Ok(());
    }
    // codex mcp add replaces an entry of the same name, so check whose it is first.
    let list = ["mcp", "list", "--json"].map(str::to_owned);
    let (ok, said) = run_cli(env, &codex, &list).await?;
    if ok
        && let Ok(Value::Array(servers)) = serde_json::from_str::<Value>(&said)
        && let Some(old) = servers
            .iter()
            .find(|server| server.get("name").and_then(Value::as_str) == Some("qnx-mac"))
    {
        let transport = old.get("transport").cloned().unwrap_or(Value::Null);
        if !is_own(&transport) && options.replace == Replace::OwnOnly {
            let command = transport
                .get("command")
                .and_then(Value::as_str)
                .unwrap_or("something else");
            bail!(
                "Codex already has a qnx-mac server that runs {command}, which qnx-mac didn't add; add --force to replace it"
            );
        }
    }
    let (ok, said) = run_cli(env, &codex, &add).await?;
    if !ok {
        bail!("codex mcp add failed: {said}");
    }
    report.say(format!("{said} codex mcp list shows it."));
    Ok(())
}

/// Installs the entry for the chosen client.
pub async fn install_with(options: &InstallOptions, env: &InstallEnv) -> anyhow::Result<Report> {
    let mut report = Report::default();
    let (entry, note) = entry(options, env)?;
    match options.client {
        Client::ClaudeCode => claude_code(&mut report, &entry, options, env).await?,
        Client::Codex => codex(&mut report, &entry, options, env).await?,
        Client::ClaudeDesktop => {
            if options.scope == Scope::Project {
                bail!(
                    "Claude Desktop has no project configuration: install it with the user scope (the default) and --root"
                );
            }
            let file = env
                .home
                .join("Library/Application Support/Claude/claude_desktop_config.json");
            let next = "Quit Claude (Claude > Quit Claude) and open it again from the Dock; Settings > Developer shows qnx-mac.";
            merge_into(
                &mut report,
                &file,
                "mcpServers",
                entry.json(false),
                options,
                next,
            )?;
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
            let next = "Reload VS Code's window (Developer: Reload Window); Copilot's agent mode lists qnx-mac's tools.";
            // VS Code's portable format: "tools" names the tools to make available, ["*"] all of
            // them, as in the docs' example (code.visualstudio.com/docs/copilot/reference/
            // mcp-configuration#_portable-configuration). The editor's .vscode/mcp.json is the
            // deprecated Local harness's format.
            let mut json = entry.json(true);
            if let Value::Object(map) = &mut json {
                map.insert("tools".into(), serde_json::json!(["*"]));
            }
            merge_into(&mut report, &file, "mcpServers", json, options, next)?;
        }
        Client::Zed => {
            let file = match options.scope {
                Scope::User => {
                    "~/.config/zed/settings.json (Zed > Settings > Open Settings)".to_owned()
                }
                Scope::Project => format!("{}", env.cwd.join(".zed/settings.json").display()),
            };
            report.say(format!(
                "Zed's settings are JSON with comments, so install doesn't rewrite them. Add this to {file}, merging context_servers with any it already has:"
            ));
            report.say(
                serde_json::to_string_pretty(&entry.zed())
                    .context("the entry couldn't be written as JSON")?,
            );
        }
    }
    if let Some(note) = note {
        report.say(note);
    }
    Ok(report)
}

/// Installs, printing the report on standard output: install isn't serving, so standard output is
/// the user's terminal.
pub fn install(options: &InstallOptions) -> anyhow::Result<()> {
    use std::io::Write as _;
    let env = InstallEnv::from_process()?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .context("couldn't start the async runtime")?;
    let report = runtime.block_on(install_with(options, &env))?;
    #[expect(
        clippy::disallowed_methods,
        reason = "install isn't serving MCP: standard output is the user's terminal"
    )]
    let mut stdout = std::io::stdout().lock();
    for line in &report.lines {
        writeln!(stdout, "{line}").context("couldn't print the report")?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt as _;

    struct Scratch {
        _dir: tempfile::TempDir,
        root: PathBuf,
        env: InstallEnv,
        qnx_mac: PathBuf,
        project: PathBuf,
        bin: PathBuf,
    }

    fn scratch() -> Scratch {
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap();
        let home = root.join("home");
        let project = home.join("project");
        let checkout = home.join("qnx-mac");
        let bin = root.join("bin");
        for path in [
            &project,
            &checkout.join("bin"),
            &bin,
            &root.join("docker/bin"),
        ] {
            std::fs::create_dir_all(path).unwrap();
        }
        let qnx_mac = checkout.join("bin/qnx-mac");
        std::fs::write(&qnx_mac, "#!/bin/sh\n").unwrap();
        std::fs::write(root.join("docker/bin/docker"), "").unwrap();
        let path = std::env::join_paths([
            root.join("docker/bin"),
            bin.clone(),
            PathBuf::from("/usr/bin"),
        ])
        .unwrap();
        let env = InstallEnv {
            home: home.clone(),
            cwd: project.clone(),
            path,
            codex_home: Some(root.join("codex")),
            copilot_home: None,
            claude_config_dir: Some(root.join("claude")),
            qnx_mac_vars: vec![(
                "QNX_MAC_HOME".into(),
                root.join("qnx-mac-home").display().to_string(),
            )],
        };
        Scratch {
            _dir: dir,
            root,
            env,
            qnx_mac,
            project,
            bin,
        }
    }

    fn options(scratch: &Scratch, client: Client) -> InstallOptions {
        InstallOptions {
            client,
            scope: Scope::User,
            qnx_mac: scratch.qnx_mac.clone(),
            roots: Vec::new(),
            vm_shell: OptIn::Disabled,
            gdb_console: OptIn::Disabled,
            serial: OptIn::Disabled,
            output: Output::Write,
            replace: Replace::OwnOnly,
            limits: Vec::new(),
        }
    }

    fn install(scratch: &Scratch, options: &InstallOptions) -> anyhow::Result<Report> {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(install_with(options, &scratch.env))
    }

    fn desktop_file(scratch: &Scratch) -> PathBuf {
        scratch
            .env
            .home
            .join("Library/Application Support/Claude/claude_desktop_config.json")
    }

    fn read_json(path: &Path) -> Value {
        serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
    }

    #[test]
    fn a_fresh_claude_desktop_gets_its_file_and_directory() {
        let s = scratch();
        let mut options = options(&s, Client::ClaudeDesktop);
        options.vm_shell = OptIn::Enabled;
        options.gdb_console = OptIn::Enabled;
        options.serial = OptIn::Enabled;
        let report = install(&s, &options).unwrap();
        let config = read_json(&desktop_file(&s));
        let entry = &config["mcpServers"]["qnx-mac"];
        assert_eq!(entry["command"], s.qnx_mac.display().to_string());
        assert_eq!(
            entry["args"],
            serde_json::json!([
                "mcp",
                "serve",
                "--root",
                s.project.display().to_string(),
                "--allow-vm-shell",
                "--allow-gdb-console",
                "--allow-serial"
            ])
        );
        let path = entry["env"]["PATH"].as_str().unwrap();
        assert_eq!(
            path,
            format!(
                "{}:/usr/bin:/bin:/usr/sbin:/sbin",
                s.root.join("docker/bin").display()
            )
        );
        assert_eq!(
            entry["env"]["QNX_MAC_HOME"],
            s.root.join("qnx-mac-home").display().to_string()
        );
        assert!(entry.get("type").is_none());
        assert!(
            report.lines.iter().any(|line| line.contains("Quit Claude")),
            "{report:?}"
        );
        assert!(
            !PathBuf::from(format!("{}.qnx-mac-backup", desktop_file(&s).display())).exists(),
            "nothing to back up"
        );
    }

    #[test]
    fn the_entry_runs_qnx_mac_by_the_path_given_links_and_all() {
        let s = scratch();
        // Homebrew's opt/qnx-mac is a link to the version's folder: the entry keeps the link.
        let opt = s.root.join("opt");
        std::os::unix::fs::symlink(s.qnx_mac.parent().unwrap().parent().unwrap(), &opt).unwrap();
        let mut options = options(&s, Client::ClaudeDesktop);
        options.qnx_mac = opt.join("bin/qnx-mac");
        options.roots = vec![s.project.clone()];
        install(&s, &options).unwrap();
        let entry = &read_json(&desktop_file(&s))["mcpServers"]["qnx-mac"];
        assert_eq!(
            entry["command"],
            opt.join("bin/qnx-mac").display().to_string()
        );
        // One that doesn't lead to a file is refused, as before.
        options.qnx_mac = s.root.join("nowhere/bin/qnx-mac");
        assert!(install(&s, &options).is_err());
    }

    #[test]
    fn other_servers_keep_their_place_and_the_original_is_kept_once() {
        let s = scratch();
        let file = desktop_file(&s);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        let original = "{\"zeta\": 1, \"mcpServers\": {\"b\": {\"command\": \"/b\"}, \"a\": {\"command\": \"/a\"}}, \"alpha\": 2}\n";
        std::fs::write(&file, original).unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
        install(&s, &options(&s, Client::ClaudeDesktop)).unwrap();
        let text = std::fs::read_to_string(&file).unwrap();
        let order: Vec<usize> = [
            "\"zeta\"",
            "\"mcpServers\"",
            "\"b\"",
            "\"a\"",
            "\"qnx-mac\"",
            "\"alpha\"",
        ]
        .iter()
        .map(|key| text.find(key).unwrap())
        .collect();
        assert!(order.windows(2).all(|pair| pair[0] < pair[1]), "{text}");
        assert_eq!(
            std::fs::metadata(&file).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let backup = PathBuf::from(format!("{}.qnx-mac-backup", file.display()));
        assert_eq!(std::fs::read_to_string(&backup).unwrap(), original);
        // A second install replaces its own entry and keeps the first backup.
        install(&s, &options(&s, Client::ClaudeDesktop)).unwrap();
        assert_eq!(std::fs::read_to_string(&backup).unwrap(), original);
        assert_eq!(read_json(&file)["mcpServers"].as_object().unwrap().len(), 3);
    }

    #[test]
    fn a_desktop_file_with_the_apps_own_keys_keeps_them_all_in_order() {
        // Shaped like the file Claude Desktop 5.1231.2 writes before any server is added: its own
        // preferences, nested, with keys holding `.`, `/` and `-`, booleans, null, empty arrays,
        // integers and a float, two-space indents and no final newline.
        let s = scratch();
        let file = desktop_file(&s);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        let original = r#"{
  "preferences": {
    "sidebarMode": "chat",
    "bypassPermissionsGateByAccount": {
      "00000000-0000-4000-8000-000000000001": false
    },
    "epitaxyPrefs": {
      "desktop-frame.paneStore.v1": {
        "state": {
          "rowSplit": 0.6180339887498949,
          "draftNonce": 7,
          "lastPrimaryCodeSession": null,
          "colWeightsByMode": {}
        },
        "version": 1
      },
      "dframe-code-sections": {
        "00000000-0000-4000-8000-000000000001/00000000-0000-4000-8000-000000000002": {
          "migratedFrom": 2,
          "prefsSeeded": true,
          "sections": ["b", "a", "c"]
        }
      },
      "starred-local-code-sessions": []
    },
    "coworkWebSearchEnabled": true,
    "remoteToolsDeviceName": "A Mac"
  },
  "coworkUserFilesPath": "/Users/someone/Claude"
}"#;
        std::fs::write(&file, original).unwrap();
        install(&s, &options(&s, Client::ClaudeDesktop)).unwrap();
        let written = read_json(&file);
        let keys: Vec<&String> = written.as_object().unwrap().keys().collect();
        assert_eq!(keys, ["preferences", "coworkUserFilesPath", "mcpServers"]);
        let mut without_ours = written.clone();
        without_ours.as_object_mut().unwrap().remove("mcpServers");
        let before: Value = serde_json::from_str(original).unwrap();
        // The texts compare keys in order, which Value's equality doesn't.
        assert_eq!(
            serde_json::to_string(&without_ours).unwrap(),
            serde_json::to_string(&before).unwrap()
        );
        assert_eq!(
            written["preferences"]["epitaxyPrefs"]["desktop-frame.paneStore.v1"]["state"]
                ["rowSplit"]
                .as_f64(),
            Some(0.618_033_988_749_894_9)
        );
        assert_eq!(
            written["mcpServers"]
                .as_object()
                .unwrap()
                .keys()
                .collect::<Vec<_>>(),
            ["qnx-mac"]
        );
        let backup = PathBuf::from(format!("{}.qnx-mac-backup", file.display()));
        assert_eq!(std::fs::read_to_string(&backup).unwrap(), original);
    }

    /// A configuration kept in a dotfiles checkout and linked into place: the file the link leads
    /// to gets the entry, with its backup beside it, and the link stays a link.
    #[test]
    fn serve_s_limits_reach_the_entry() {
        let s = scratch();
        let mut options = options(&s, Client::ClaudeDesktop);
        options.limits = vec![
            ("--max-sessions", "3".to_owned()),
            ("--session-idle-timeout", "2h".to_owned()),
        ];
        install(&s, &options).unwrap();
        let args = &read_json(&desktop_file(&s))["mcpServers"]["qnx-mac"]["args"];
        assert_eq!(
            args.as_array().unwrap().get(4..),
            Some(
                serde_json::json!(["--max-sessions", "3", "--session-idle-timeout", "2h"])
                    .as_array()
                    .unwrap()
                    .as_slice()
            ),
            "{args}"
        );
    }

    #[test]
    fn a_linked_file_is_written_where_it_lives_and_the_link_kept() {
        let s = scratch();
        let file = desktop_file(&s);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        let dotfiles = s.root.join("dotfiles");
        std::fs::create_dir_all(&dotfiles).unwrap();
        let real = dotfiles.join("claude.json");
        let original = "{\"preferences\": {\"a\": 1}}\n";
        std::fs::write(&real, original).unwrap();
        // A link to a link, as some dotfile managers make.
        let middle = dotfiles.join("current.json");
        std::os::unix::fs::symlink(&real, &middle).unwrap();
        std::os::unix::fs::symlink(&middle, &file).unwrap();
        let report = install(&s, &options(&s, Client::ClaudeDesktop)).unwrap();
        assert!(
            std::fs::symlink_metadata(&file)
                .unwrap()
                .file_type()
                .is_symlink(),
            "the link is still a link"
        );
        assert_eq!(std::fs::read_link(&file).unwrap(), middle);
        let config = read_json(&real);
        assert_eq!(config["preferences"]["a"], 1);
        assert!(config["mcpServers"]["qnx-mac"].is_object(), "{config}");
        let backup = dotfiles.join("claude.json.qnx-mac-backup");
        assert_eq!(std::fs::read_to_string(&backup).unwrap(), original);
        let beside_link: Vec<_> = std::fs::read_dir(file.parent().unwrap())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert_eq!(
            beside_link,
            ["claude_desktop_config.json"],
            "nothing left beside the link"
        );
        assert!(
            report
                .lines
                .iter()
                .any(|line| line.contains(&real.display().to_string())),
            "{report:?}"
        );
    }

    /// A link to a directory or to nothing, and a path that is a directory, are left alone.
    #[test]
    fn a_path_that_isnt_a_regular_file_is_refused() {
        let s = scratch();
        let file = desktop_file(&s);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        let elsewhere = s.root.join("elsewhere");
        std::fs::create_dir_all(&elsewhere).unwrap();
        for (what, make) in [
            ("a link to a directory", 0),
            ("a link to nothing", 1),
            ("a directory", 2),
        ] {
            let _gone = std::fs::remove_file(&file).or_else(|_| std::fs::remove_dir(&file));
            match make {
                0 => std::os::unix::fs::symlink(&elsewhere, &file).unwrap(),
                1 => std::os::unix::fs::symlink(s.root.join("missing.json"), &file).unwrap(),
                _ => std::fs::create_dir(&file).unwrap(),
            }
            let result = install(&s, &options(&s, Client::ClaudeDesktop));
            assert!(result.is_err(), "{what}: {result:?}");
            assert!(!s.root.join("missing.json").exists(), "{what}");
            assert_eq!(std::fs::read_dir(&elsewhere).unwrap().count(), 0, "{what}");
        }
    }

    #[test]
    fn numbers_that_would_change_are_found() {
        for kept in [
            "18446744073709551615",
            "-9223372036854775808",
            "0",
            "-0",
            "0.1",
            "1e3",
            "2.50",
            "1.7976931348623157e308",
            "5e-324",
            r#"{"a": "18446744073709551616", "b\\": 1}"#,
        ] {
            assert_eq!(lossy_number(kept), None, "{kept}");
        }
        for lossy in [
            "18446744073709551616",
            "-9223372036854775809",
            "0.1000000000000000055511151231257827",
            "1.23456789012345678",
            "123456789012345678901234567890",
        ] {
            assert_eq!(
                lossy_number(&format!(r#"{{"x": [1, {lossy}]}}"#)).as_deref(),
                Some(lossy),
                "{lossy}"
            );
        }
    }

    /// A number beyond 64 bits in the app's own keys: install leaves the file as it is and prints
    /// the entry to add.
    #[test]
    fn a_file_whose_numbers_wouldnt_survive_is_left_alone() {
        let s = scratch();
        let file = desktop_file(&s);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        let original = "{\"preferences\": {\"seed\": 18446744073709551616}}\n";
        std::fs::write(&file, original).unwrap();
        let report = install(&s, &options(&s, Client::ClaudeDesktop)).unwrap();
        assert_eq!(std::fs::read_to_string(&file).unwrap(), original);
        let text = report.lines.join("\n");
        assert!(
            text.contains("18446744073709551616, which install can't write back exactly")
                && text.contains("\"qnx-mac\""),
            "{text}"
        );
    }

    /// A key twice: install leaves the file as it is (a rewrite would keep one) and prints the entry.
    #[test]
    fn a_file_with_a_key_twice_is_left_alone() {
        let s = scratch();
        let file = desktop_file(&s);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        let original =
            "{\"mcpServers\": {\"a\": {\"command\": \"/1\"}, \"a\": {\"command\": \"/2\"}}}\n";
        std::fs::write(&file, original).unwrap();
        let report = install(&s, &options(&s, Client::ClaudeDesktop)).unwrap();
        assert_eq!(std::fs::read_to_string(&file).unwrap(), original);
        let text = report.lines.join("\n");
        assert!(
            text.contains("the key mcpServers.a more than once") && text.contains("\"qnx-mac\""),
            "{text}"
        );
    }

    /// Only the entry named qnx-mac is install's, and only when it runs `bin/qnx-mac mcp serve`:
    /// another qnx-mac under that name needs --force, and entries under other names are kept.
    #[test]
    fn only_install_s_own_entry_is_replaced() {
        let s = scratch();
        let file = desktop_file(&s);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        let other = serde_json::json!({"command": "/elsewhere/bin/qnx-mac", "args": ["mcp", "serve", "--root", "/x"]});
        let original = serde_json::json!({"mcpServers": {
            "qnx": other,
            "qnx-mac": {"command": "/opt/bin/qnx-mac", "args": ["tool"]},
        }});
        std::fs::write(&file, original.to_string()).unwrap();
        let refused = install(&s, &options(&s, Client::ClaudeDesktop));
        assert!(
            refused
                .as_ref()
                .is_err_and(|error| error.to_string().contains("--force")),
            "{refused:?}"
        );
        assert_eq!(read_json(&file), original);
        let mut forced = options(&s, Client::ClaudeDesktop);
        forced.replace = Replace::Any;
        install(&s, &forced).unwrap();
        let config = read_json(&file);
        assert_eq!(config["mcpServers"]["qnx"], other, "another name is kept");
        assert_eq!(
            config["mcpServers"]["qnx-mac"]["command"],
            s.qnx_mac.display().to_string()
        );
    }

    #[test]
    fn a_foreign_entry_is_replaced_only_with_force() {
        let s = scratch();
        let file = desktop_file(&s);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(
            &file,
            r#"{"mcpServers": {"qnx-mac": {"command": "/usr/local/bin/other"}}}"#,
        )
        .unwrap();
        let error = install(&s, &options(&s, Client::ClaudeDesktop)).unwrap_err();
        assert!(error.to_string().contains("--force"), "{error}");
        assert_eq!(
            read_json(&file)["mcpServers"]["qnx-mac"]["command"],
            "/usr/local/bin/other"
        );
        let mut forced = options(&s, Client::ClaudeDesktop);
        forced.replace = Replace::Any;
        install(&s, &forced).unwrap();
        assert_eq!(
            read_json(&file)["mcpServers"]["qnx-mac"]["command"],
            s.qnx_mac.display().to_string()
        );
    }

    #[test]
    fn a_file_with_comments_is_left_alone() {
        let s = scratch();
        let file = s
            .env
            .copilot_home
            .clone()
            .unwrap_or_else(|| s.env.home.join(".copilot"))
            .join("mcp-config.json");
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        let original = "{\n  // mine\n  \"mcpServers\": {}\n}\n";
        std::fs::write(&file, original).unwrap();
        let report = install(&s, &options(&s, Client::VsCode)).unwrap();
        assert_eq!(std::fs::read_to_string(&file).unwrap(), original);
        assert!(
            report
                .lines
                .iter()
                .any(|line| line.contains("wasn't changed")),
            "{report:?}"
        );
        assert!(
            report.lines.iter().any(|line| line.contains("\"qnx-mac\"")),
            "the entry to paste is printed"
        );
    }

    #[test]
    fn print_writes_nothing() {
        let s = scratch();
        let mut options = options(&s, Client::ClaudeDesktop);
        options.output = Output::Print;
        let report = install(&s, &options).unwrap();
        assert!(!desktop_file(&s).exists());
        assert!(
            report
                .lines
                .iter()
                .any(|line| line.contains("\"mcpServers\"")),
            "{report:?}"
        );
    }

    #[test]
    fn claude_desktop_without_a_project_needs_a_root() {
        let mut s = scratch();
        s.env.cwd = s.env.home.clone();
        let error = install(&s, &options(&s, Client::ClaudeDesktop))
            .unwrap_err()
            .to_string();
        assert!(error.contains("--root"), "{error}");
        assert!(!desktop_file(&s).exists());
        let mut options = options(&s, Client::ClaudeDesktop);
        options.roots = vec![PathBuf::from("project")];
        install(&s, &options).unwrap();
        assert_eq!(
            read_json(&desktop_file(&s))["mcpServers"]["qnx-mac"]["args"][3],
            s.project.display().to_string()
        );
        options.roots = vec![PathBuf::from("missing")];
        assert!(install(&s, &options).is_err());
    }

    #[test]
    fn vscode_writes_the_copilot_files() {
        let s = scratch();
        install(&s, &options(&s, Client::VsCode)).unwrap();
        let entry =
            read_json(&s.env.home.join(".copilot/mcp-config.json"))["mcpServers"]["qnx-mac"]
                .clone();
        assert_eq!(entry["type"], "stdio");
        assert_eq!(entry["tools"], serde_json::json!(["*"]));
        assert!(
            entry.get("cwd").is_none(),
            "the workspace-root form has no cwd"
        );
        let mut project = options(&s, Client::VsCode);
        project.scope = Scope::Project;
        install(&s, &project).unwrap();
        let entry = read_json(&s.project.join(".mcp.json"))["mcpServers"]["qnx-mac"].clone();
        assert_eq!(
            entry["args"],
            serde_json::json!(["mcp", "serve"]),
            "a project entry has no root"
        );
        assert_eq!(entry["tools"], serde_json::json!(["*"]));
    }

    #[test]
    fn zed_is_printed_with_its_timeout() {
        let s = scratch();
        let report = install(&s, &options(&s, Client::Zed)).unwrap();
        let text = report.lines.join("\n");
        let start = text.find('{').unwrap();
        let printed: Value = serde_json::from_str(text.get(start..).unwrap()).unwrap();
        let entry = &printed["context_servers"]["qnx-mac"];
        assert_eq!(entry["timeout"], 60);
        assert_eq!(entry["command"], s.qnx_mac.display().to_string());
        assert!(!s.env.home.join(".config/zed/settings.json").exists());
    }

    fn fake_cli(s: &Scratch, name: &str, list_output: &str) -> PathBuf {
        let log = s.root.join(format!("{name}.log"));
        let script = s.bin.join(name);
        std::fs::write(
            &script,
            format!(
                "#!/bin/sh\necho \"$@\" >> '{}'\nif [ \"$2\" = list ]; then printf '%s\\n' '{list_output}'; exit 0; fi\necho done\n",
                log.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
        log
    }

    #[test]
    fn codex_is_installed_through_its_cli() {
        let s = scratch();
        let log = fake_cli(&s, "codex", "[]");
        install(&s, &options(&s, Client::Codex)).unwrap();
        let calls = std::fs::read_to_string(&log).unwrap();
        let lines: Vec<&str> = calls.lines().collect();
        assert_eq!(lines[0], "mcp list --json");
        assert!(
            lines[1].starts_with("mcp add qnx-mac --env PATH="),
            "{calls}"
        );
        assert!(
            lines[1].contains(&format!(
                "--env QNX_MAC_HOME={}",
                s.root.join("qnx-mac-home").display()
            )),
            "{calls}"
        );
        assert!(
            lines[1].ends_with(&format!(
                "-- {} mcp serve --root {}",
                s.qnx_mac.display(),
                s.project.display()
            )),
            "{calls}"
        );
    }

    #[test]
    fn codex_s_foreign_entry_is_refused() {
        let s = scratch();
        let log = fake_cli(
            &s,
            "codex",
            r#"[{"name":"qnx-mac","transport":{"type":"stdio","command":"/opt/other"}}]"#,
        );
        let error = install(&s, &options(&s, Client::Codex))
            .unwrap_err()
            .to_string();
        assert!(
            error.contains("/opt/other") && error.contains("--force"),
            "{error}"
        );
        assert_eq!(
            std::fs::read_to_string(&log).unwrap().lines().count(),
            1,
            "nothing was added"
        );
    }

    #[test]
    fn codex_without_its_cli_or_for_a_project_is_printed() {
        let s = scratch();
        let report = install(&s, &options(&s, Client::Codex)).unwrap();
        let text = report.lines.join("\n");
        assert!(
            text.contains("[mcp_servers.qnx-mac]") && text.contains("[mcp_servers.qnx-mac.env]"),
            "{text}"
        );
        assert!(
            text.contains(&s.root.join("codex/config.toml").display().to_string()),
            "{text}"
        );
        let mut project = options(&s, Client::Codex);
        project.scope = Scope::Project;
        let text = install(&s, &project).unwrap().lines.join("\n");
        assert!(
            text.contains(".codex/config.toml") && text.contains("args = [\"mcp\", \"serve\"]"),
            "{text}"
        );
    }

    #[test]
    fn claude_code_replaces_its_own_entry_through_its_cli() {
        let s = scratch();
        let log = fake_cli(&s, "claude", "");
        std::fs::create_dir_all(s.root.join("claude")).unwrap();
        std::fs::write(
            s.root.join("claude/.claude.json"),
            r#"{"mcpServers":{"qnx-mac":{"command":"/old/bin/qnx-mac","args":["mcp","serve"]}}}"#,
        )
        .unwrap();
        install(&s, &options(&s, Client::ClaudeCode)).unwrap();
        let calls = std::fs::read_to_string(&log).unwrap();
        let lines: Vec<&str> = calls.lines().collect();
        assert_eq!(lines[0], "mcp remove --scope user qnx-mac");
        assert!(
            lines[1].starts_with("mcp add-json --scope user qnx-mac {\"type\":\"stdio\""),
            "{calls}"
        );
        std::fs::write(
            s.root.join("claude/.claude.json"),
            r#"{"mcpServers":{"qnx-mac":{"command":"/elsewhere"}}}"#,
        )
        .unwrap();
        assert!(install(&s, &options(&s, Client::ClaudeCode)).is_err());
        let mut project = options(&s, Client::ClaudeCode);
        project.scope = Scope::Project;
        install(&s, &project).unwrap();
        assert_eq!(
            read_json(&s.project.join(".mcp.json"))["mcpServers"]["qnx-mac"]["type"],
            "stdio"
        );
    }

    #[test]
    fn toml_strings_are_escaped() {
        assert_eq!(toml_string("a\"b\\c\n"), "\"a\\\"b\\\\c\\u000A\"");
    }
}
