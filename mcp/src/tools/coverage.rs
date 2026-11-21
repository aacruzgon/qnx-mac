//! `qnx_coverage_report`: what a coverage directory's profiles say, from `qnx-mac coverage report
//! --format json` (docs/design/coverage.md): the summary, then the source files with the most lines
//! never run, each with those lines' ranges and the functions that never ran, cut to what a result
//! can hold.

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::{ErrorData, tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use super::advice;
use crate::coverage::{CoverageReport, CoverageSummary, ListedFile, listed};
use crate::limits;
use crate::paths::Use;
use crate::schema;
use crate::server::{Outcome, Server, refusal, structured};

/// The `ignore` patterns one call may give.
const IGNORE_MAX: usize = 8;
/// The longest `ignore` pattern.
const IGNORE_MAX_BYTES: usize = 256;

/// `qnx_coverage_report`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct CoverageReportParams {
    /// The coverage directory, inside a root: `qnx_run`'s `coverage_dir` (default `qnx-coverage`
    /// next to the program), or `qnx-coverage` in a cargo project after `qnx_cargo_test` with
    /// `coverage`.
    pub dir: String,
    /// Leave out source files whose paths match these POSIX extended regular expressions (at most
    /// 8), such as `/tests/`.
    #[serde(default)]
    pub ignore: Vec<String>,
    /// Keep the SDP's headers and Rust's standard library in the report, which are left out by
    /// default.
    #[serde(default)]
    pub include_system: bool,
}

/// `qnx_coverage_report`'s result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct CoverageReportResult {
    /// Whether there was a report: false when the directory has no profile or no binary.
    pub ok: bool,
    /// The coverage directory.
    pub dir: Option<String>,
    /// How many profiles it holds: one per module per run, of every build (the report counts
    /// those of each program's latest build).
    pub profiles: Option<u64>,
    /// The summary over every file reported on: lines, functions, regions and branches, each with
    /// its count, how many ran, and the percentage.
    pub summary: Option<CoverageSummary>,
    /// The source files with the most lines never run, those first (at most 16): each with its
    /// summary, the ranges of lines never run (at most 32) and the functions never run (at most
    /// 32), with counts of what was left out.
    pub files: Vec<ListedFile>,
    /// Files left out of `files`, which had fewer lines never run.
    pub files_omitted: u64,
    /// What llvm-cov warned about: profiles that don't fit a binary (from another build of it;
    /// `qnx-mac coverage clean` starts over).
    pub warning: Option<String>,
    /// Why there is no report.
    pub error: Option<String>,
}

impl CoverageReportResult {
    /// The result for qnx-mac's report, with its files listed in part.
    pub fn new(report: &CoverageReport) -> Self {
        let (files, files_omitted) = report
            .files
            .as_deref()
            .map_or_else(|| (Vec::new(), 0), listed);
        Self {
            ok: report.ok,
            dir: report.dir.clone(),
            profiles: report.profiles,
            summary: report.summary,
            files,
            files_omitted,
            warning: report.warning.clone(),
            error: report.error.clone(),
        }
    }
}

/// qnx-mac coverage report's options for the patterns, or why they were refused.
pub(crate) fn report_args(params: &CoverageReportParams) -> Result<Vec<String>, String> {
    if params.ignore.len() > IGNORE_MAX {
        return Err(format!("ignore takes at most {IGNORE_MAX} patterns."));
    }
    let mut args = Vec::new();
    for pattern in &params.ignore {
        if pattern.is_empty()
            || pattern.len() > IGNORE_MAX_BYTES
            || pattern.chars().any(char::is_control)
        {
            return Err(format!(
                "ignore {pattern:?}: a pattern is 1 to {IGNORE_MAX_BYTES} bytes, without control characters."
            ));
        }
        args.push(format!("--ignore={pattern}"));
    }
    if params.include_system {
        args.push("--all-files".to_owned());
    }
    Ok(args)
}

#[tool_router(router = coverage_tools, vis = "pub(crate)")]
impl Server {
    /// Reports on a coverage directory that `qnx_run` or `qnx_cargo_test` filled with `coverage`:
    /// the summary (lines, functions, regions, branches), then the source files with the most
    /// lines never run, with those lines' ranges and the functions that never ran: where tests are
    /// missing. Merges the profiles of each program's latest build (its runs add up; an earlier
    /// build's, and a program's whose file changed since it ran, are left out and said in
    /// `warning`) and reads them with Homebrew's llvm-cov on the Mac; needs no VM. A second or two.
    #[tool(
        name = "qnx_coverage_report",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<CoverageReportParams>(),
        output_schema = schema::output::<CoverageReportResult>(),
        meta = super::large_result_meta()
    )]
    pub(crate) async fn qnx_coverage_report(
        &self,
        Parameters(params): Parameters<CoverageReportParams>,
    ) -> Result<CallToolResult, ErrorData> {
        let roots = &self.context().roots;
        let dir = match roots.check(
            "the coverage directory",
            &params.dir,
            None,
            Use::ExistingDirectory,
        ) {
            Ok(dir) => dir,
            Err(error) => return refusal(advice::path(&error, roots)),
        };
        let mut args = match report_args(&params) {
            Ok(args) => args,
            Err(problem) => return refusal(problem),
        };
        args.push(dir.display().to_string());
        match self
            .context()
            .qnx_mac
            .coverage_report(args, limits::COVERAGE_REPORT_TIMEOUT)
            .await
        {
            Ok(report) => {
                let outcome = if report.ok {
                    Outcome::Done
                } else {
                    Outcome::Failed
                };
                structured(&CoverageReportResult::new(&report), outcome)
            }
            Err(error) => refusal(advice::cli(&error)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn params(ignore: &[&str], include_system: bool) -> CoverageReportParams {
        CoverageReportParams {
            dir: "/p/qnx-coverage".to_owned(),
            ignore: ignore.iter().map(|&s| s.to_owned()).collect(),
            include_system,
        }
    }

    #[test]
    fn the_parameters_become_qnx_mac_s_options() {
        assert_eq!(
            report_args(&params(&[], false)).unwrap(),
            Vec::<String>::new()
        );
        assert_eq!(
            report_args(&params(&["/tests/", "_test\\.c$"], true)).unwrap(),
            ["--ignore=/tests/", "--ignore=_test\\.c$", "--all-files"]
        );
    }

    #[test]
    fn odd_patterns_are_refused() {
        assert!(
            report_args(&params(&[""], false))
                .unwrap_err()
                .contains("1 to 256")
        );
        assert!(
            report_args(&params(&["a\nb"], false))
                .unwrap_err()
                .contains("control")
        );
        assert!(
            report_args(&params(&["x"; 9], false))
                .unwrap_err()
                .contains("at most 8")
        );
    }
}
