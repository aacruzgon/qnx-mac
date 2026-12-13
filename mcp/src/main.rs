//! `qnx-mac-mcp`: parses the command line, sets up logging and runs the server, the installer or
//! the uninstaller.
//! Everything else is in the library (docs/rust-style.md, rule 2).

use std::process::ExitCode;

use anyhow::Context as _;
use qnx_mac_mcp::options::{self, Command, USAGE};

fn main() -> ExitCode {
    let command = match options::parse(std::env::args_os().skip(1)) {
        Ok(command) => command,
        Err(error) => {
            report(&format!("qnx-mac-mcp: {error}\n\n{USAGE}"));
            return ExitCode::from(2);
        }
    };
    match command {
        Command::Help => {
            report(USAGE);
            ExitCode::SUCCESS
        }
        Command::Version => {
            report(&format!("qnx-mac-mcp {}", qnx_mac_mcp::server::VERSION));
            ExitCode::SUCCESS
        }
        Command::Serve(options) => {
            logging();
            match run_server(options) {
                Ok(served) if served.children_left == 0 => ExitCode::SUCCESS,
                Ok(_) => ExitCode::FAILURE,
                Err(error) => {
                    tracing::error!("{error:#}");
                    ExitCode::FAILURE
                }
            }
        }
        Command::Install(options) => match qnx_mac_mcp::install::install(&options) {
            Ok(()) => ExitCode::SUCCESS,
            Err(error) => {
                report(&format!("qnx-mac-mcp: {error:#}"));
                ExitCode::FAILURE
            }
        },
        Command::Uninstall(options) => match qnx_mac_mcp::uninstall::uninstall(&options) {
            Ok(true) => ExitCode::SUCCESS,
            Ok(false) => ExitCode::FAILURE,
            Err(error) => {
                report(&format!("qnx-mac-mcp: {error:#}"));
                ExitCode::FAILURE
            }
        },
    }
}

/// Usage, versions and install's errors go to standard error: standard output is MCP's when the
/// server runs, and install prints its own report there itself.
fn report(text: &str) {
    use std::io::Write as _;
    let mut stderr = std::io::stderr().lock();
    let _written = writeln!(stderr, "{}", text.trim_end()).is_ok();
}

/// Logs to standard error, which clients keep in their MCP logs, at `QNX_MAC_MCP_LOG`'s level.
/// rmcp's own messages (each request it receives, by method; its parameters at `trace`) are shown
/// only from `debug` on.
fn logging() {
    use tracing_subscriber::layer::SubscriberExt as _;
    use tracing_subscriber::util::SubscriberInitExt as _;
    use tracing_subscriber::{Layer as _, filter::LevelFilter};
    let level = match std::env::var("QNX_MAC_MCP_LOG").as_deref() {
        Ok("error") => LevelFilter::ERROR,
        Ok("warn") => LevelFilter::WARN,
        Ok("debug") => LevelFilter::DEBUG,
        Ok("trace") => LevelFilter::TRACE,
        _ => LevelFilter::INFO,
    };
    let rmcp = if level >= LevelFilter::DEBUG {
        level
    } else {
        level.min(LevelFilter::WARN)
    };
    let filter = tracing_subscriber::filter::Targets::new()
        .with_default(level)
        .with_target("rmcp", rmcp);
    let layer = tracing_subscriber::fmt::layer()
        .with_writer(std::io::stderr)
        .with_ansi(false)
        .with_target(false);
    tracing_subscriber::registry()
        .with(layer.with_filter(filter))
        .init();
}

fn run_server(options: options::ServeOptions) -> anyhow::Result<qnx_mac_mcp::server::Served> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .context("couldn't start the async runtime")?;
    let served = runtime
        .block_on(qnx_mac_mcp::server::serve(options))
        .context("the server couldn't start")?;
    // Children are owned by tasks that have ended by now; nothing is left to wait for. The one
    // blocking thread left is rmcp's read of standard input, which the client may never end (a
    // SIGTERM with the input still open): waiting for it, as shutdown_timeout does, only delayed
    // the exit by its whole timeout, past the 2 seconds after which Codex sends SIGKILL.
    runtime.shutdown_background();
    Ok(served)
}
