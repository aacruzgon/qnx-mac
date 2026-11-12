//! The core files that crashes left: `qnx_core_list`, `qnx_core_show` and `qnx_core_delete`, on
//! `qnx-mac core`'s store. `qnx_run` keeps a crash's core there with the binary that crashed; the
//! store is outside the roots and is reached only through ids (docs/mcp.md, "Core files").

use std::time::Duration;

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::{ErrorData, tool, tool_router};
use schemars::JsonSchema;
use serde::Deserialize;

use super::{NoParams, advice, in_range};
use crate::core::{CoreEntry, CoreList, CoreRemoved, CoreReply, CoreShow};
use crate::schema;
use crate::server::{Outcome, Server, refusal, structured};

/// The most cores `qnx_core_list` returns, newest first.
pub const LIST_MAX: usize = 100;
/// The most ids `qnx_core_delete` takes at once.
const DELETE_MAX: usize = 100;
/// How long `core list` and `core rm` may take.
pub const QUICK_TIMEOUT: Duration = Duration::from_secs(30);
/// How long `core show` may take: one GDB in a container, and coreinfo in another.
const SHOW_TIMEOUT: Duration = Duration::from_secs(120);

const fn default_max_frames() -> u64 {
    50
}

/// `qnx_core_show`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct ShowParams {
    /// The kept core: an id from `qnx_run`'s `core` or `qnx_core_list`, a unique start of one, or
    /// `latest`.
    pub id: String,
    /// The most frames returned for each thread, innermost first (1 to 200).
    #[serde(default = "default_max_frames")]
    #[schemars(range(min = 1, max = 200))]
    pub max_frames: u64,
}

/// `qnx_core_delete`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct DeleteParams {
    /// The kept cores to remove, by id (at most 100). Nothing is removed if one doesn't name a
    /// kept core.
    pub ids: Vec<String>,
}

/// The entry an id names, as `qnx-mac core` resolves one: `latest` for the newest, an exact id,
/// or the only id that starts with it.
pub fn find<'a>(cores: &'a [CoreEntry], id: &str) -> Result<&'a CoreEntry, String> {
    if id == "latest" {
        return cores.first().ok_or_else(|| {
            "No core files are kept; qnx_run keeps one when a program crashes.".to_owned()
        });
    }
    if let Some(exact) = cores.iter().find(|entry| entry.id == id) {
        return Ok(exact);
    }
    let matching: Vec<&CoreEntry> = cores
        .iter()
        .filter(|entry| entry.id.starts_with(id))
        .collect();
    match matching.as_slice() {
        [one] => Ok(one),
        [] => Err(format!(
            "No kept core has the id {id}; qnx_core_list lists them."
        )),
        several => Err(format!(
            "The core id {id} is ambiguous: it starts {}.",
            several
                .iter()
                .take(5)
                .map(|entry| entry.id.as_str())
                .collect::<Vec<_>>()
                .join(", ")
        )),
    }
}

/// An id as a word for `qnx-mac core`: never an option, never a control character, and never a path
/// (`qnx-mac core show` takes an argument with a slash as a core file's path).
fn checked_id(id: &str) -> Result<String, String> {
    if id.is_empty()
        || id.starts_with('-')
        || id.contains('/')
        || id.chars().any(char::is_control)
        || id.len() > 512
    {
        return Err(format!(
            "{id:?} isn't a core id: use one from qnx_run's core or qnx_core_list."
        ));
    }
    Ok(id.to_owned())
}

impl Server {
    /// Runs a core command and returns its result, failed if qnx-mac said it couldn't.
    async fn core_call<T>(
        &self,
        command: &'static str,
        args: Vec<String>,
        timeout: Duration,
        shape: impl FnOnce(CoreReply<T>) -> CoreReply<T>,
    ) -> Result<CallToolResult, ErrorData>
    where
        T: serde::de::DeserializeOwned + serde::Serialize,
    {
        match self
            .context()
            .qnx_mac
            .core::<T>(command, args, timeout)
            .await
        {
            Ok(reply) => {
                let reply = shape(reply);
                let outcome = if reply.ok {
                    Outcome::Done
                } else {
                    Outcome::Failed
                };
                structured(&reply, outcome)
            }
            Err(error) => refusal(advice::cli(&error)),
        }
    }
}

#[tool_router(router = core_tools, vis = "pub(crate)")]
impl Server {
    /// Lists the core files kept from crashes, newest first (at most 100): each one's id, program,
    /// signal, size, and whether the binary that crashed was kept with it. `qnx_run` keeps a core
    /// whenever a program is killed by SIGSEGV, SIGABRT, SIGBUS, SIGFPE, SIGILL and the like; the
    /// 20 newest are kept, 1 GB in all. Needs no VM. A second.
    #[tool(
        name = "qnx_core_list",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<NoParams>(),
        output_schema = schema::output::<CoreReply<CoreList>>()
    )]
    pub(crate) async fn qnx_core_list(
        &self,
        Parameters(_params): Parameters<NoParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let args = vec!["core".into(), "list".into(), "--json".into()];
        self.core_call::<CoreList>("core list", args, QUICK_TIMEOUT, |mut reply| {
            if let Some(list) = reply.result.as_mut() {
                list.cores.truncate(LIST_MAX);
            }
            reply
        })
        .await
    }

    /// Shows where a crash happened, without a debug session: the signal, the thread that got it,
    /// and every thread's stack (function, file and line per frame), from GDB on the core and the
    /// binary that crashed, which was kept with it. Start here after `qnx_run` reports a `core`;
    /// to look at variables, open it with `qnx_debug_start` (`mode` core, `core_id`). Needs no VM.
    /// A few seconds.
    #[tool(
        name = "qnx_core_show",
        annotations(read_only_hint = true, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<ShowParams>(),
        output_schema = schema::output::<CoreReply<CoreShow>>(),
        meta = super::large_result_meta()
    )]
    pub(crate) async fn qnx_core_show(
        &self,
        Parameters(params): Parameters<ShowParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let frames = match in_range("max_frames", params.max_frames, 1, 200) {
            Ok(frames) => frames,
            Err(error) => return refusal(format!("{error}.")),
        };
        let id = match checked_id(&params.id) {
            Ok(id) => id,
            Err(problem) => return refusal(problem),
        };
        let args = vec![
            "core".into(),
            "show".into(),
            "--json".into(),
            "--max-frames".into(),
            frames.to_string(),
            "--".into(),
            id,
        ];
        self.core_call::<CoreShow>("core show", args, SHOW_TIMEOUT, |reply| reply)
            .await
    }

    /// Removes kept core files by id. A core holds the crashed process's memory; removing ones no
    /// longer needed is tidy, but the oldest go by themselves beyond 20 cores or 1 GB.
    #[tool(
        name = "qnx_core_delete",
        annotations(read_only_hint = false, destructive_hint = true, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<DeleteParams>(),
        output_schema = schema::output::<CoreReply<CoreRemoved>>()
    )]
    pub(crate) async fn qnx_core_delete(
        &self,
        Parameters(params): Parameters<DeleteParams>,
    ) -> Result<CallToolResult, ErrorData> {
        if params.ids.is_empty() || params.ids.len() > DELETE_MAX {
            return refusal(format!("Give from 1 to {DELETE_MAX} ids."));
        }
        let mut args = vec!["core".into(), "rm".into(), "--json".into()];
        for id in &params.ids {
            if id == "--all" || id == "latest" {
                return refusal(format!("{id} isn't taken here: name each core by its id."));
            }
            match checked_id(id) {
                Ok(id) => args.push(id),
                Err(problem) => return refusal(problem),
            }
        }
        self.core_call::<CoreRemoved>("core rm", args, QUICK_TIMEOUT, |reply| reply)
            .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(id: &str) -> CoreEntry {
        CoreEntry {
            id: id.to_owned(),
            created: None,
            program: None,
            signal: None,
            bytes: None,
            vm: None,
            pid: None,
            has_binary: false,
            core: format!("/store/{id}/core"),
            binary: None,
            files: Vec::new(),
        }
    }

    #[test]
    fn ids_are_found_as_qnx_mac_finds_them() {
        let cores = [
            entry("app-20261112-1-9"),
            entry("app-20261111-1-8"),
            entry("other-1-1"),
        ];
        assert_eq!(find(&cores, "latest").unwrap().id, "app-20261112-1-9");
        assert_eq!(find(&cores, "other").unwrap().id, "other-1-1");
        assert_eq!(
            find(&cores, "app-20261111-1-8").unwrap().id,
            "app-20261111-1-8"
        );
        assert!(find(&cores, "app").unwrap_err().contains("ambiguous"));
        assert!(find(&cores, "nope").unwrap_err().contains("No kept core"));
        assert!(find(&[], "latest").unwrap_err().contains("No core files"));
    }

    #[test]
    fn ids_never_become_options_or_paths() {
        assert!(checked_id("--all").is_err());
        assert!(checked_id("/etc/hosts").is_err());
        assert!(checked_id("./app-1").is_err());
        assert!(checked_id("a\nb").is_err());
        assert!(checked_id("").is_err());
        assert_eq!(checked_id("app-1").unwrap(), "app-1");
    }
}
