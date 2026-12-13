//! The server's command line: `serve`, `install` and `uninstall`.
//!
//! Parsed by hand, so that the crate needs no argument-parsing dependency; every option is checked
//! here against its range in [`crate::limits`].

use std::ffi::OsString;
use std::path::PathBuf;
use std::time::Duration;

use crate::limits;

/// The usage text, printed by `--help` and after a usage error.
pub const USAGE: &str = "\
qnx-mac-mcp: qnx-mac's MCP server

Usage:
  qnx-mac-mcp serve --qnx-mac <path> [options]
                                   Speak MCP on standard input and output (what clients run,
                                   through qnx-mac mcp serve)
      --root <dir>                 A directory the tools may read programs and sources from and
                                   build into (repeatable; default: the working directory, unless
                                   it is / or the home directory)
      --allow-vm-shell             List qnx_vm_shell, which runs commands as root on QNX
      --allow-gdb-console          List qnx_debug_console, which runs any GDB command
      --allow-serial               List the qnx_serial_ tools, which open the Mac's serial devices
                                   (boards on USB), bridge them into the VM, record and replay them
      --max-sessions <n>           Debug sessions at once (default 2, at most 4)
      --max-runs <n>               Runs in the persistent VM at once (default 4, at most 8)
      --session-idle-timeout <t>   Stop a debug session nobody has used for this long, such as
                                   90s, 30m or 2h (default 30m)
  qnx-mac-mcp install --client <client> --qnx-mac <path> [options]
                                   Add qnx-mac to a client's MCP configuration (what qnx-mac mcp
                                   install runs). Clients: claude-code, codex, claude-desktop,
                                   vscode, zed
      --scope user|project         The user's configuration (default) or the current project's
      --root <dir>                 As for serve; written into a user-scope entry (repeatable)
      --allow-vm-shell             As for serve
      --allow-gdb-console          As for serve
      --allow-serial               As for serve
      --max-sessions <n>           As for serve, written into the entry
      --max-runs <n>               As for serve, written into the entry
      --session-idle-timeout <t>   As for serve, written into the entry
      --print                      Print what would be written, and write nothing
      --force                      Replace a qnx-mac entry that another program wrote
  qnx-mac-mcp uninstall --client <client> [options]
                                   Remove the qnx-mac entry that install wrote from a client's MCP
                                   configuration (what qnx-mac uninstall runs): only one that runs a
                                   qnx-mac's bin/qnx-mac as mcp serve, through claude mcp remove,
                                   codex mcp remove, or an edit of the JSON file that keeps every
                                   other key (the file as it was kept as
                                   <file>.qnx-mac-uninstall-backup; one with a key twice is left).
                                   install's <file>.qnx-mac-backup stays. Zed's settings are said,
                                   not edited. Exits 0 when the entry is gone or was never there (or
                                   is another program's, which is left), 1 when it couldn't be
                                   removed
      --scope user|project         The user's configuration (default) or the current project's
      --print                      Say what would be removed, and remove nothing
      --json                       Print one JSON object: client, scope, state (absent, removed,
                                   would_remove, foreign, manual, error), file, command and detail
  qnx-mac-mcp --version            Print the version

Logging: QNX_MAC_MCP_LOG=error|warn|info|debug|trace (default info), to standard error.
";

/// What the command line asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    /// Serve MCP on standard input and output.
    Serve(ServeOptions),
    /// Write a client's configuration.
    Install(InstallOptions),
    /// Remove qnx-mac's entry from a client's configuration.
    Uninstall(UninstallOptions),
    /// Print the usage text.
    Help,
    /// Print the version.
    Version,
}

/// Whether an opt-in tool is listed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum OptIn {
    /// Not listed (the default).
    #[default]
    Disabled,
    /// Listed.
    Enabled,
}

impl OptIn {
    /// `"enabled"` or `"disabled"`, as `qnx_status` reports it.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Disabled => "disabled",
            Self::Enabled => "enabled",
        }
    }
}

/// The options of `serve`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServeOptions {
    /// The `bin/qnx-mac` the server runs.
    pub qnx_mac: PathBuf,
    /// The `--root` directories, as given.
    pub roots: Vec<PathBuf>,
    /// Whether `qnx_vm_shell` is listed.
    pub vm_shell: OptIn,
    /// Whether `qnx_debug_console` is listed.
    pub gdb_console: OptIn,
    /// Whether the `qnx_serial_` tools are listed.
    pub serial: OptIn,
    /// Debug sessions at once.
    pub max_sessions: usize,
    /// Runs in the persistent VM at once.
    pub max_runs: usize,
    /// How long a debug session may go unused.
    pub session_idle_timeout: Duration,
}

/// The clients `install` knows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Client {
    /// Claude Code, through the `claude` command.
    ClaudeCode,
    /// The Codex CLI, through the `codex` command.
    Codex,
    /// Claude Desktop on macOS.
    ClaudeDesktop,
    /// VS Code with GitHub Copilot's agent.
    VsCode,
    /// Zed, whose settings are printed rather than written.
    Zed,
}

impl Client {
    /// Every client, in the order the usage text lists them.
    pub const ALL: [Self; 5] = [
        Self::ClaudeCode,
        Self::Codex,
        Self::ClaudeDesktop,
        Self::VsCode,
        Self::Zed,
    ];

    /// The name `--client` takes.
    pub const fn name(self) -> &'static str {
        match self {
            Self::ClaudeCode => "claude-code",
            Self::Codex => "codex",
            Self::ClaudeDesktop => "claude-desktop",
            Self::VsCode => "vscode",
            Self::Zed => "zed",
        }
    }
}

/// Which configuration `install` writes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Scope {
    /// The user's configuration.
    #[default]
    User,
    /// The current project's.
    Project,
}

/// Whether `install` writes or only prints.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Output {
    /// Write the configuration.
    #[default]
    Write,
    /// Print what would be written.
    Print,
}

/// Which existing `qnx-mac` entries `install` replaces.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Replace {
    /// Only an entry install wrote: one that runs a `bin/qnx-mac` as `mcp serve`.
    #[default]
    OwnOnly,
    /// Any entry named `qnx-mac`.
    Any,
}

/// The options of `install`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InstallOptions {
    /// The client to configure.
    pub client: Client,
    /// User or project configuration.
    pub scope: Scope,
    /// The `bin/qnx-mac` the entry runs.
    pub qnx_mac: PathBuf,
    /// `--root` directories for the entry.
    pub roots: Vec<PathBuf>,
    /// Whether the entry lists `qnx_vm_shell`.
    pub vm_shell: OptIn,
    /// Whether the entry lists `qnx_debug_console`.
    pub gdb_console: OptIn,
    /// Whether the entry lists the `qnx_serial_` tools.
    pub serial: OptIn,
    /// Write or print.
    pub output: Output,
    /// Which entries to replace.
    pub replace: Replace,
    /// `serve`'s limits to write into the entry, each checked as `serve` checks it.
    pub limits: Vec<(&'static str, String)>,
}

/// The options of `uninstall`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UninstallOptions {
    /// The client whose configuration to change.
    pub client: Client,
    /// User or project configuration.
    pub scope: Scope,
    /// Remove, or only say what would be removed.
    pub output: Output,
    /// Print one JSON object rather than text.
    pub json: bool,
}

/// A command line that can't be used.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum OptionsError {
    /// No subcommand.
    #[error("a command is needed: serve, install or uninstall")]
    NoCommand,
    /// An unknown subcommand.
    #[error("unknown command: {0}")]
    UnknownCommand(String),
    /// An unknown option for the subcommand.
    #[error("unknown option for {command}: {option}")]
    UnknownOption {
        /// The subcommand.
        command: &'static str,
        /// The option as given.
        option: String,
    },
    /// An option without its value.
    #[error("{0} needs a value")]
    MissingValue(&'static str),
    /// An argument that isn't valid UTF-8.
    #[error("an argument isn't valid UTF-8: {0}")]
    NotUtf8(String),
    /// A required option is absent.
    #[error("{0} is required")]
    Required(&'static str),
    /// A number out of its range.
    #[error("{option} must be a whole number from {min} to {max}, not {value}")]
    OutOfRange {
        /// The option.
        option: &'static str,
        /// The value as given.
        value: String,
        /// The least allowed.
        min: usize,
        /// The most allowed.
        max: usize,
    },
    /// A duration that can't be read.
    #[error("{option} takes a duration such as 90s, 30m or 2h, from 1s to 24h, not {value}")]
    BadDuration {
        /// The option.
        option: &'static str,
        /// The value as given.
        value: String,
    },
    /// An unknown client.
    #[error("unknown client {0}: use claude-code, codex, claude-desktop, vscode or zed")]
    UnknownClient(String),
    /// An unknown scope.
    #[error("unknown scope {0}: use user or project")]
    UnknownScope(String),
    /// `-h` or `--help` after a subcommand: [`parse`] gives [`Command::Help`] for it, never this.
    #[error("help was asked for")]
    Help,
}

/// Parses the arguments after the program name.
pub fn parse<I>(args: I) -> Result<Command, OptionsError>
where
    I: IntoIterator<Item = OsString>,
{
    let mut args = args
        .into_iter()
        .map(|arg| {
            arg.into_string()
                .map_err(|bad| OptionsError::NotUtf8(bad.to_string_lossy().into_owned()))
        })
        .collect::<Result<Vec<_>, _>>()?
        .into_iter();
    let parsed = match args.next().as_deref() {
        None => Err(OptionsError::NoCommand),
        Some("serve") => parse_serve(args).map(Command::Serve),
        Some("install") => parse_install(args).map(Command::Install),
        Some("uninstall") => parse_uninstall(args).map(Command::Uninstall),
        Some("help" | "-h" | "--help") => Ok(Command::Help),
        Some("--version" | "-V") => Ok(Command::Version),
        Some(other) => Err(OptionsError::UnknownCommand(other.to_owned())),
    };
    // A subcommand's -h or --help, where an option goes (an option's value is its value).
    match parsed {
        Err(OptionsError::Help) => Ok(Command::Help),
        parsed => parsed,
    }
}

fn value(
    args: &mut impl Iterator<Item = String>,
    option: &'static str,
) -> Result<String, OptionsError> {
    args.next().ok_or(OptionsError::MissingValue(option))
}

fn count(text: &str, option: &'static str, max: usize) -> Result<usize, OptionsError> {
    let range = OptionsError::OutOfRange {
        option,
        value: text.to_owned(),
        min: 1,
        max,
    };
    if text.is_empty() || !text.bytes().all(|b| b.is_ascii_digit()) {
        return Err(range);
    }
    match text.parse::<usize>() {
        Ok(n) if (1..=max).contains(&n) => Ok(n),
        _ => Err(range),
    }
}

/// Reads a duration such as `90s`, `30m` or `2h`, from one second to a day.
pub fn parse_duration(text: &str, option: &'static str) -> Result<Duration, OptionsError> {
    let bad = || OptionsError::BadDuration {
        option,
        value: text.to_owned(),
    };
    let unit_at = text.find(|c: char| !c.is_ascii_digit()).ok_or_else(bad)?;
    let (number, unit) = text.split_at(unit_at);
    let number: u64 = number.parse().map_err(|_| bad())?;
    let scale = match unit {
        "s" => 1,
        "m" => 60,
        "h" => 3600,
        _ => return Err(bad()),
    };
    let seconds = number.checked_mul(scale).ok_or_else(bad)?;
    if !(1..=24 * 3600).contains(&seconds) {
        return Err(bad());
    }
    Ok(Duration::from_secs(seconds))
}

fn parse_serve(mut args: impl Iterator<Item = String>) -> Result<ServeOptions, OptionsError> {
    let mut qnx_mac = None;
    let mut options = ServeOptions {
        qnx_mac: PathBuf::new(),
        roots: Vec::new(),
        vm_shell: OptIn::Disabled,
        gdb_console: OptIn::Disabled,
        serial: OptIn::Disabled,
        max_sessions: limits::SESSIONS_DEFAULT,
        max_runs: limits::RUNS_DEFAULT,
        session_idle_timeout: limits::SESSION_IDLE_DEFAULT,
    };
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--qnx-mac" => qnx_mac = Some(PathBuf::from(value(&mut args, "--qnx-mac")?)),
            "--root" => options
                .roots
                .push(PathBuf::from(value(&mut args, "--root")?)),
            "--allow-vm-shell" => options.vm_shell = OptIn::Enabled,
            "--allow-gdb-console" => options.gdb_console = OptIn::Enabled,
            "--allow-serial" => options.serial = OptIn::Enabled,
            "--max-sessions" => {
                options.max_sessions = count(
                    &value(&mut args, "--max-sessions")?,
                    "--max-sessions",
                    limits::SESSIONS_LIMIT,
                )?;
            }
            "--max-runs" => {
                options.max_runs = count(
                    &value(&mut args, "--max-runs")?,
                    "--max-runs",
                    limits::RUNS_LIMIT,
                )?;
            }
            "--session-idle-timeout" => {
                let text = value(&mut args, "--session-idle-timeout")?;
                options.session_idle_timeout = parse_duration(&text, "--session-idle-timeout")?;
            }
            "-h" | "--help" => return Err(OptionsError::Help),
            _ => {
                return Err(OptionsError::UnknownOption {
                    command: "serve",
                    option: arg,
                });
            }
        }
    }
    options.qnx_mac = qnx_mac.ok_or(OptionsError::Required("--qnx-mac"))?;
    Ok(options)
}

/// Records a limit for the entry; given twice, the last one counts, as it would for `serve`.
fn set_limit(limits: &mut Vec<(&'static str, String)>, option: &'static str, text: String) {
    limits.retain(|(given, _)| *given != option);
    limits.push((option, text));
}

fn parse_install(mut args: impl Iterator<Item = String>) -> Result<InstallOptions, OptionsError> {
    let mut client = None;
    let mut qnx_mac = None;
    let mut options = InstallOptions {
        client: Client::ClaudeCode,
        scope: Scope::User,
        qnx_mac: PathBuf::new(),
        roots: Vec::new(),
        vm_shell: OptIn::Disabled,
        gdb_console: OptIn::Disabled,
        serial: OptIn::Disabled,
        output: Output::Write,
        replace: Replace::OwnOnly,
        limits: Vec::new(),
    };
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--client" => {
                let name = value(&mut args, "--client")?;
                client = Some(
                    Client::ALL
                        .into_iter()
                        .find(|known| known.name() == name)
                        .ok_or(OptionsError::UnknownClient(name))?,
                );
            }
            "--scope" => {
                options.scope = match value(&mut args, "--scope")?.as_str() {
                    "user" => Scope::User,
                    "project" => Scope::Project,
                    other => return Err(OptionsError::UnknownScope(other.to_owned())),
                };
            }
            "--qnx-mac" => qnx_mac = Some(PathBuf::from(value(&mut args, "--qnx-mac")?)),
            "--root" => options
                .roots
                .push(PathBuf::from(value(&mut args, "--root")?)),
            "--allow-vm-shell" => options.vm_shell = OptIn::Enabled,
            "--allow-gdb-console" => options.gdb_console = OptIn::Enabled,
            "--allow-serial" => options.serial = OptIn::Enabled,
            "--print" => options.output = Output::Print,
            "--force" => options.replace = Replace::Any,
            "--max-sessions" => {
                let text = value(&mut args, "--max-sessions")?;
                count(&text, "--max-sessions", limits::SESSIONS_LIMIT)?;
                set_limit(&mut options.limits, "--max-sessions", text);
            }
            "--max-runs" => {
                let text = value(&mut args, "--max-runs")?;
                count(&text, "--max-runs", limits::RUNS_LIMIT)?;
                set_limit(&mut options.limits, "--max-runs", text);
            }
            "--session-idle-timeout" => {
                let text = value(&mut args, "--session-idle-timeout")?;
                parse_duration(&text, "--session-idle-timeout")?;
                set_limit(&mut options.limits, "--session-idle-timeout", text);
            }
            "-h" | "--help" => return Err(OptionsError::Help),
            _ => {
                return Err(OptionsError::UnknownOption {
                    command: "install",
                    option: arg,
                });
            }
        }
    }
    options.client = client.ok_or(OptionsError::Required("--client"))?;
    options.qnx_mac = qnx_mac.ok_or(OptionsError::Required("--qnx-mac"))?;
    Ok(options)
}

fn parse_client(name: String) -> Result<Client, OptionsError> {
    Client::ALL
        .into_iter()
        .find(|known| known.name() == name)
        .ok_or(OptionsError::UnknownClient(name))
}

fn parse_scope(text: &str) -> Result<Scope, OptionsError> {
    match text {
        "user" => Ok(Scope::User),
        "project" => Ok(Scope::Project),
        other => Err(OptionsError::UnknownScope(other.to_owned())),
    }
}

fn parse_uninstall(
    mut args: impl Iterator<Item = String>,
) -> Result<UninstallOptions, OptionsError> {
    let mut client = None;
    let mut options = UninstallOptions {
        client: Client::ClaudeCode,
        scope: Scope::User,
        output: Output::Write,
        json: false,
    };
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--client" => client = Some(parse_client(value(&mut args, "--client")?)?),
            "--scope" => options.scope = parse_scope(&value(&mut args, "--scope")?)?,
            "--print" => options.output = Output::Print,
            "--json" => options.json = true,
            "-h" | "--help" => return Err(OptionsError::Help),
            _ => {
                return Err(OptionsError::UnknownOption {
                    command: "uninstall",
                    option: arg,
                });
            }
        }
    }
    options.client = client.ok_or(OptionsError::Required("--client"))?;
    Ok(options)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uninstall_takes_a_client_a_scope_print_and_json() {
        let parsed = parse(args(&[
            "uninstall",
            "--client",
            "codex",
            "--scope",
            "project",
            "--print",
            "--json",
        ]));
        assert_eq!(
            parsed,
            Ok(Command::Uninstall(UninstallOptions {
                client: Client::Codex,
                scope: Scope::Project,
                output: Output::Print,
                json: true,
            }))
        );
        assert_eq!(
            parse(args(&["uninstall"])),
            Err(OptionsError::Required("--client"))
        );
        assert_eq!(
            parse(args(&["uninstall", "--client", "-h"])),
            Err(OptionsError::UnknownClient("-h".into()))
        );
        // Each subcommand's -h and --help print the usage, as the command's own does.
        for line in [
            &["uninstall", "--help"][..],
            &["uninstall", "--client", "zed", "-h"],
            &["install", "--help"],
            &["serve", "-h"],
        ] {
            assert_eq!(parse(args(line)), Ok(Command::Help), "{line:?}");
        }
        assert!(matches!(
            parse(args(&["uninstall", "--client", "zed", "--force"])),
            Err(OptionsError::UnknownOption { .. })
        ));
    }

    fn args(text: &[&str]) -> Vec<OsString> {
        text.iter().map(OsString::from).collect()
    }

    #[test]
    fn serve_defaults_and_options() {
        let Command::Serve(options) =
            parse(args(&["serve", "--qnx-mac", "/q/bin/qnx-mac"])).unwrap()
        else {
            panic!("not serve");
        };
        assert_eq!(options.max_sessions, 2);
        assert_eq!(options.max_runs, 4);
        assert_eq!(options.session_idle_timeout, Duration::from_mins(30));
        assert_eq!(options.vm_shell, OptIn::Disabled);
        assert_eq!(options.serial, OptIn::Disabled);

        let Command::Serve(options) = parse(args(&[
            "serve",
            "--qnx-mac",
            "/q",
            "--root",
            "/a",
            "--root",
            "/b",
            "--allow-vm-shell",
            "--allow-gdb-console",
            "--allow-serial",
            "--max-sessions",
            "4",
            "--max-runs",
            "8",
            "--session-idle-timeout",
            "90s",
        ]))
        .unwrap() else {
            panic!("not serve");
        };
        assert_eq!(options.roots, [PathBuf::from("/a"), PathBuf::from("/b")]);
        assert_eq!(
            (options.vm_shell, options.gdb_console, options.serial),
            (OptIn::Enabled, OptIn::Enabled, OptIn::Enabled)
        );
        assert_eq!((options.max_sessions, options.max_runs), (4, 8));
        assert_eq!(options.session_idle_timeout, Duration::from_secs(90));
    }

    #[test]
    fn serve_refuses_out_of_range_and_unknown() {
        assert_eq!(
            parse(args(&["serve", "--qnx-mac", "/q", "--max-sessions", "5"])),
            Err(OptionsError::OutOfRange {
                option: "--max-sessions",
                value: "5".into(),
                min: 1,
                max: 4
            })
        );
        assert!(parse(args(&["serve", "--qnx-mac", "/q", "--max-runs", "0"])).is_err());
        assert!(parse(args(&["serve", "--qnx-mac", "/q", "--max-runs", "+3"])).is_err());
        assert_eq!(
            parse(args(&["serve"])),
            Err(OptionsError::Required("--qnx-mac"))
        );
        assert_eq!(
            parse(args(&["serve", "--qnx-mac"])),
            Err(OptionsError::MissingValue("--qnx-mac"))
        );
        assert_eq!(
            parse(args(&["serve", "--qnx-mac", "/q", "--bogus"])),
            Err(OptionsError::UnknownOption {
                command: "serve",
                option: "--bogus".into()
            })
        );
        assert_eq!(parse(args(&[])), Err(OptionsError::NoCommand));
    }

    #[test]
    fn durations() {
        assert_eq!(parse_duration("30m", "-t"), Ok(Duration::from_mins(30)));
        assert_eq!(parse_duration("2h", "-t"), Ok(Duration::from_secs(7200)));
        assert_eq!(parse_duration("1s", "-t"), Ok(Duration::from_secs(1)));
        for bad in [
            "",
            "m",
            "0s",
            "25h",
            "10",
            "1.5m",
            "10 m",
            "-1s",
            "99999999999999999999s",
            "1d",
        ] {
            assert!(parse_duration(bad, "-t").is_err(), "{bad} was accepted");
        }
    }

    #[test]
    fn install_options() {
        let Command::Install(options) = parse(args(&[
            "install",
            "--client",
            "claude-desktop",
            "--qnx-mac",
            "/q",
            "--root",
            "/r",
            "--print",
            "--force",
            "--scope",
            "project",
        ]))
        .unwrap() else {
            panic!("not install");
        };
        assert_eq!(options.client, Client::ClaudeDesktop);
        assert_eq!(options.scope, Scope::Project);
        assert_eq!(
            (options.output, options.replace),
            (Output::Print, Replace::Any)
        );
        assert_eq!(
            parse(args(&["install", "--client", "cursor", "--qnx-mac", "/q"])),
            Err(OptionsError::UnknownClient("cursor".into()))
        );
        assert_eq!(
            parse(args(&["install", "--qnx-mac", "/q"])),
            Err(OptionsError::Required("--client"))
        );
        for client in Client::ALL {
            assert!(USAGE.contains(client.name()));
        }
    }

    /// The usage's descriptions are filled to 99 columns: no line of one ends where the next line's
    /// first word would still fit (`--help` once broke a paragraph after "Exits 0 when the").
    #[test]
    fn usage_descriptions_are_filled() {
        fn description(line: &str) -> Option<&str> {
            line.strip_prefix("                                   ")
                .filter(|text| !text.starts_with(' ') && !text.is_empty())
        }
        let lines: Vec<&str> = USAGE.lines().collect();
        for pair in lines.windows(2) {
            let (Some(_), Some(next)) = (description(pair[0]), description(pair[1])) else {
                continue;
            };
            let word = next.split(' ').next().unwrap_or_default();
            assert!(
                pair[0].len() + 1 + word.len() > 99,
                "{:?} could take {word:?} from the next line",
                pair[0]
            );
            assert!(pair[0].len() <= 100, "{:?} is too long", pair[0]);
        }
    }

    #[test]
    fn install_takes_serve_s_limits_checked_as_serve_checks_them() {
        let install = |extra: &[&str]| {
            let mut all = vec!["install", "--client", "codex", "--qnx-mac", "/q"];
            all.extend_from_slice(extra);
            parse(args(&all))
        };
        let Ok(Command::Install(options)) = install(&[
            "--max-runs",
            "6",
            "--max-sessions",
            "1",
            "--session-idle-timeout",
            "90s",
            "--max-runs",
            "2",
        ]) else {
            panic!("not install");
        };
        assert_eq!(
            options.limits,
            [
                ("--max-sessions", "1".to_owned()),
                ("--session-idle-timeout", "90s".to_owned()),
                ("--max-runs", "2".to_owned()),
            ]
        );
        for bad in [
            ["--max-sessions", "5"],
            ["--max-runs", "0"],
            ["--session-idle-timeout", "2d"],
        ] {
            assert!(
                matches!(
                    install(&bad),
                    Err(OptionsError::OutOfRange { .. } | OptionsError::BadDuration { .. })
                ),
                "{bad:?}: {:?}",
                install(&bad)
            );
        }
    }
}
