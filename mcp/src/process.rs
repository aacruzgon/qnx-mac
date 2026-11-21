//! Starting and stopping children (docs/rust-style.md, rule 19).
//!
//! Every child starts here: in a process group of its own, with an explicit standard input, its
//! standard output and error piped (never the server's standard output, which is the MCP stream),
//! and the server's environment with the `PATH` fix-up of [`Environment`]. A child in its own group
//! survives a client that kills the server's group, so qnx-mac's own cleanup can finish.
//!
//! Stopping a child means closing its input, `SIGTERM` to its group, waiting, and `SIGKILL` only
//! after a deadline: qnx-mac cleans up QEMU, containers and processes on QNX in its traps, which
//! `SIGKILL` skips. A [`Child`] dropped without being reaped gets `SIGTERM` to its group, so that
//! even an aborted owner leaves qnx-mac to clean up after itself; the drop never blocks.

use std::ffi::{OsStr, OsString};
use std::io;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use tokio::io::{AsyncRead, AsyncReadExt as _};
use tokio::process::{ChildStderr, ChildStdin, ChildStdout};

use crate::debug::machine::ChildStatus;

/// The directories where the tools qnx-mac needs are often installed, added to `PATH` when one is
/// missing from it: Homebrew on Apple Silicon and Intel, OrbStack's own directory, Docker Desktop.
const FALLBACK_DIRS: [&str; 4] = [
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "~/.orbstack/bin",
    "/Applications/Docker.app/Contents/Resources/bin",
];

/// The programs whose absence makes the server add the usual directories to `PATH`.
pub const NEEDED_PROGRAMS: [&str; 2] = ["docker", "qemu-system-aarch64"];

/// The `PATH` children get.
///
/// Claude Desktop and other apps started from the Dock run servers with launchd's
/// `PATH=/usr/bin:/bin:/usr/sbin:/sbin`, without Homebrew or the container runtime, so if `docker`
/// or `qemu-system-aarch64` isn't on the server's `PATH`, the usual directories are appended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Environment {
    path: OsString,
    added: Vec<PathBuf>,
}

impl Environment {
    /// The fix-up applied to this process's `PATH` and home directory.
    pub fn from_process() -> Self {
        let home = std::env::var_os("HOME").map(PathBuf::from);
        Self::compute(
            std::env::var_os("PATH").as_deref(),
            home.as_deref(),
            Path::is_dir,
            is_executable,
        )
    }

    /// The fix-up for a given `PATH`, home directory and file system (for tests).
    pub fn compute(
        path: Option<&OsStr>,
        home: Option<&Path>,
        is_dir: impl Fn(&Path) -> bool,
        is_executable: impl Fn(&Path) -> bool,
    ) -> Self {
        let mut dirs: Vec<PathBuf> = path
            .map(|path| std::env::split_paths(path).collect())
            .unwrap_or_default();
        let missing = NEEDED_PROGRAMS
            .iter()
            .any(|program| !dirs.iter().any(|dir| is_executable(&dir.join(program))));
        let mut added = Vec::new();
        if missing {
            for dir in FALLBACK_DIRS {
                let dir = match (dir.strip_prefix("~/"), home) {
                    (Some(rest), Some(home)) => home.join(rest),
                    (Some(_), None) => continue,
                    (None, _) => PathBuf::from(dir),
                };
                if !dirs.contains(&dir) && is_dir(&dir) {
                    dirs.push(dir.clone());
                    added.push(dir);
                }
            }
        }
        let path = std::env::join_paths(&dirs)
            .unwrap_or_else(|_| path.map(OsStr::to_owned).unwrap_or_default());
        Self { path, added }
    }

    /// The `PATH` children get.
    pub fn path(&self) -> &OsStr {
        &self.path
    }

    /// The directories added to it.
    pub fn added(&self) -> &[PathBuf] {
        &self.added
    }

    /// Where `program` is on this `PATH`.
    pub fn find(&self, program: &str) -> Option<PathBuf> {
        std::env::split_paths(&self.path)
            .map(|dir| dir.join(program))
            .find(|path| is_executable(path))
    }
}

fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt as _;
    std::fs::metadata(path)
        .is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
}

/// What a child's standard input is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Input {
    /// `/dev/null`.
    Null,
    /// A pipe the owner writes to.
    Piped,
}

/// A child to start.
#[derive(Debug, Clone)]
pub struct Spawn {
    program: PathBuf,
    args: Vec<OsString>,
    cwd: Option<PathBuf>,
    input: Input,
}

impl Spawn {
    /// A child running `program`.
    pub fn new(program: impl Into<PathBuf>) -> Self {
        Self {
            program: program.into(),
            args: Vec::new(),
            cwd: None,
            input: Input::Null,
        }
    }

    /// Adds an argument.
    #[must_use]
    pub fn arg(mut self, arg: impl Into<OsString>) -> Self {
        self.args.push(arg.into());
        self
    }

    /// Adds arguments.
    #[must_use]
    pub fn args<I, S>(mut self, args: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<OsString>,
    {
        self.args.extend(args.into_iter().map(Into::into));
        self
    }

    /// Runs it in a directory.
    #[must_use]
    pub fn cwd(mut self, cwd: impl Into<PathBuf>) -> Self {
        self.cwd = Some(cwd.into());
        self
    }

    /// Chooses its standard input.
    #[must_use]
    pub const fn input(mut self, input: Input) -> Self {
        self.input = input;
        self
    }

    /// The program and arguments, for logs.
    pub fn describe(&self) -> String {
        let mut text = self.program.display().to_string();
        for arg in &self.args {
            text.push(' ');
            text.push_str(&arg.to_string_lossy());
        }
        text
    }

    /// Starts it.
    pub fn start(&self, environment: &Environment) -> io::Result<Child> {
        #[expect(
            clippy::disallowed_methods,
            reason = "this is the one place children start"
        )]
        let mut command = tokio::process::Command::new(&self.program);
        // QNX_MAC_COVERAGE, left exported in the shell that started the server, would turn coverage
        // on for every run: a tool call that asks for coverage names its directory itself.
        command
            .args(&self.args)
            .env("PATH", environment.path())
            .env_remove("QNX_MAC_COVERAGE")
            .stdin(match self.input {
                Input::Null => Stdio::null(),
                Input::Piped => Stdio::piped(),
            })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0)
            .kill_on_drop(false);
        if let Some(cwd) = &self.cwd {
            command.current_dir(cwd);
        }
        let mut child = command.spawn()?;
        let group = child
            .id()
            .and_then(|id| i32::try_from(id).ok())
            .and_then(rustix::process::Pid::from_raw)
            .ok_or_else(|| io::Error::other("the child has no process id"))?;
        tracing::debug!(pid = group.as_raw_nonzero().get(), command = %self.describe(), "started");
        Ok(Child {
            stdin: child.stdin.take(),
            stdout: child.stdout.take(),
            stderr: child.stderr.take(),
            inner: child,
            group,
            reaped: false,
        })
    }
}

/// A signal for a child's process group.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Signal {
    /// `SIGTERM`: qnx-mac's traps clean up.
    Terminate,
    /// `SIGKILL`: the last resort.
    Kill,
}

/// A running child, in its own process group.
#[derive(Debug)]
pub struct Child {
    inner: tokio::process::Child,
    group: rustix::process::Pid,
    reaped: bool,
    /// Its standard input, if piped and not yet closed.
    pub stdin: Option<ChildStdin>,
    /// Its standard output, until the owner takes it.
    pub stdout: Option<ChildStdout>,
    /// Its standard error, until the owner takes it.
    pub stderr: Option<ChildStderr>,
}

impl Child {
    /// Its process id, which is also its process group's.
    pub fn pid(&self) -> i32 {
        self.group.as_raw_nonzero().get()
    }

    /// Sends a signal to its process group. A group that is already gone is not an error.
    pub fn signal(&self, signal: Signal) {
        if self.reaped {
            return;
        }
        let raw = match signal {
            Signal::Terminate => rustix::process::Signal::TERM,
            Signal::Kill => rustix::process::Signal::KILL,
        };
        if let Err(error) = rustix::process::kill_process_group(self.group, raw)
            && error != rustix::io::Errno::SRCH
        {
            tracing::warn!(pid = self.pid(), ?signal, %error, "couldn't signal the child's process group");
        }
    }

    /// Closes its standard input.
    pub fn close_input(&mut self) {
        self.stdin = None;
    }

    /// Waits for it to exit.
    pub async fn wait(&mut self) -> io::Result<ChildStatus> {
        let status = self.inner.wait().await?;
        self.reaped = true;
        Ok(exit_status(status))
    }

    /// Stops it: closes its input, `SIGTERM` to its group, then `SIGKILL` after `term_wait`.
    /// Returns its status and whether `SIGKILL` was needed.
    pub async fn stop(&mut self, term_wait: Duration) -> io::Result<(ChildStatus, Stopped)> {
        self.close_input();
        self.signal(Signal::Terminate);
        if let Ok(status) = tokio::time::timeout(term_wait, self.wait()).await {
            return status.map(|status| (status, Stopped::Terminated));
        }
        self.signal(Signal::Kill);
        self.wait().await.map(|status| (status, Stopped::Killed))
    }
}

impl Drop for Child {
    fn drop(&mut self) {
        if !self.reaped && matches!(self.inner.try_wait(), Ok(None)) {
            tracing::warn!(
                pid = self.pid(),
                "a child was left running by its owner; sending it SIGTERM"
            );
            self.signal(Signal::Terminate);
        }
    }
}

/// How [`Child::stop`] ended the child.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stopped {
    /// It exited after `SIGTERM`.
    Terminated,
    /// It needed `SIGKILL`.
    Killed,
}

/// Reads an exit status into its code or signal.
pub fn exit_status(status: std::process::ExitStatus) -> ChildStatus {
    use std::os::unix::process::ExitStatusExt as _;
    ChildStatus {
        code: status.code(),
        signal: status.signal(),
    }
}

/// The last bytes of a stream, for standard error kept for messages.
#[derive(Debug, Clone, Default)]
pub struct Tail {
    bytes: std::collections::VecDeque<u8>,
    max: usize,
}

impl Tail {
    /// A tail that keeps at most `max` bytes.
    pub fn new(max: usize) -> Self {
        Self {
            bytes: std::collections::VecDeque::new(),
            max,
        }
    }

    /// Adds bytes, dropping the oldest beyond the limit.
    pub fn push(&mut self, bytes: &[u8]) {
        self.bytes.extend(bytes);
        let excess = self.bytes.len().saturating_sub(self.max);
        self.bytes.drain(..excess);
    }

    /// The text kept, with at most `lines` lines.
    pub fn last_lines(&self, lines: usize) -> String {
        let (front, back) = self.bytes.as_slices();
        let text = String::from_utf8_lossy(&[front, back].concat()).into_owned();
        let kept: Vec<&str> = text.lines().rev().take(lines).collect();
        kept.into_iter().rev().collect::<Vec<_>>().join("\n")
    }
}

/// Reads a stream to its end, keeping at most `max` bytes. Returns the bytes and whether more came;
/// what comes after the limit is read and dropped, so the writer never blocks on a full pipe.
pub async fn read_capped(
    mut reader: impl AsyncRead + Unpin,
    max: usize,
) -> io::Result<(Vec<u8>, Overflow)> {
    let mut kept = Vec::new();
    let mut overflow = Overflow::No;
    let mut chunk = vec![0_u8; 64 * 1024];
    loop {
        let n = reader.read(&mut chunk).await?;
        if n == 0 {
            return Ok((kept, overflow));
        }
        let data = chunk.get(..n).unwrap_or_default();
        let room = max.saturating_sub(kept.len());
        if data.len() > room {
            overflow = Overflow::Yes;
        }
        kept.extend_from_slice(data.get(..room.min(data.len())).unwrap_or_default());
    }
}

/// Whether a stream had more than was kept.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Overflow {
    /// Everything was kept.
    No,
    /// Some was dropped.
    Yes,
}

/// Reads a stream to its end into a [`Tail`].
pub async fn read_tail(mut reader: impl AsyncRead + Unpin, max: usize) -> Tail {
    let mut tail = Tail::new(max);
    let mut chunk = vec![0_u8; 16 * 1024];
    while let Ok(n) = reader.read(&mut chunk).await {
        if n == 0 {
            break;
        }
        tail.push(chunk.get(..n).unwrap_or_default());
    }
    tail
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_launchd_path_gets_the_usual_directories() {
        let existing = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/Users/u/.orbstack/bin",
        ];
        let env = Environment::compute(
            Some(OsStr::new("/usr/bin:/bin:/usr/sbin:/sbin")),
            Some(Path::new("/Users/u")),
            |dir| existing.iter().any(|e| Path::new(e) == dir),
            |_| false,
        );
        assert_eq!(
            env.path(),
            "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:/Users/u/.orbstack/bin"
        );
        assert_eq!(env.added().len(), 3);
    }

    #[test]
    fn a_path_that_has_everything_is_kept() {
        let env = Environment::compute(
            Some(OsStr::new("/usr/bin:/opt/homebrew/bin")),
            Some(Path::new("/Users/u")),
            |_| true,
            |path| path.starts_with("/opt/homebrew/bin"),
        );
        assert_eq!(env.path(), "/usr/bin:/opt/homebrew/bin");
        assert_eq!(env.added().len(), 0);
    }

    #[test]
    fn directories_already_on_the_path_are_not_added_twice() {
        let env = Environment::compute(
            Some(OsStr::new("/usr/local/bin:/usr/bin")),
            None,
            |_| true,
            |_| false,
        );
        assert_eq!(
            env.path(),
            "/usr/local/bin:/usr/bin:/opt/homebrew/bin:/Applications/Docker.app/Contents/Resources/bin"
        );
    }

    #[test]
    fn tails_keep_the_last_bytes_and_lines() {
        let mut tail = Tail::new(10);
        tail.push(b"first line\nsecond\nthird\n");
        assert_eq!(tail.last_lines(5), "ond\nthird");
        assert_eq!(tail.last_lines(1), "third");
    }

    #[tokio::test]
    async fn capped_reads_drain_the_rest() {
        let data = vec![b'x'; 200_000];
        let (kept, overflow) = read_capped(&data[..], 1000).await.unwrap();
        assert_eq!((kept.len(), overflow), (1000, Overflow::Yes));
        let (kept, overflow) = read_capped(&data[..10], 1000).await.unwrap();
        assert_eq!((kept.len(), overflow), (10, Overflow::No));
    }

    #[tokio::test]
    async fn a_child_is_in_its_own_group_and_stops_on_sigterm() {
        let env = Environment::from_process();
        let mut child = Spawn::new("/bin/sh")
            .args([
                "-c",
                "trap 'echo got-term; exit 3' TERM; echo ready; while :; do sleep 0.1; done",
            ])
            .start(&env)
            .unwrap();
        let mut stdout = child.stdout.take().unwrap();
        let mut ready = [0_u8; 6];
        stdout.read_exact(&mut ready).await.unwrap();
        let group = rustix::process::getpgid(rustix::process::Pid::from_raw(child.pid())).unwrap();
        assert_eq!(group.as_raw_nonzero().get(), child.pid());
        assert_ne!(group, rustix::process::getpgrp());
        let (status, how) = child.stop(Duration::from_secs(5)).await.unwrap();
        assert_eq!((status.code, how), (Some(3), Stopped::Terminated));
        let (rest, _) = read_capped(stdout, 100).await.unwrap();
        assert_eq!(rest, b"got-term\n");
    }

    #[tokio::test]
    async fn a_child_that_ignores_sigterm_is_killed() {
        let env = Environment::from_process();
        let mut child = Spawn::new("/bin/sh")
            .args([
                "-c",
                "trap '' TERM; echo ready; while :; do sleep 0.1; done",
            ])
            .start(&env)
            .unwrap();
        let mut stdout = child.stdout.take().unwrap();
        let mut ready = [0_u8; 6];
        stdout.read_exact(&mut ready).await.unwrap();
        let (status, how) = child.stop(Duration::from_millis(300)).await.unwrap();
        assert_eq!((status.signal, how), (Some(9), Stopped::Killed));
    }
}
