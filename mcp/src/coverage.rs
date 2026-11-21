//! Code coverage, as `qnx-mac run --json`'s `coverage` gives it (docs/design/coverage.md), read into
//! typed values: the golden files `run-*-coverage*.json` in `mcp/tests/golden/` are parsed with these
//! types, so a renamed or retyped field fails a test.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::limits;

/// One kind of a coverage summary: how many there are, and how many ran.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct CoverageCount {
    /// How many: lines, functions, regions or branches.
    pub count: u64,
    /// How many of them ran at least once.
    pub covered: u64,
    /// `covered` as a percentage of `count`, to two places (0 when `count` is 0).
    pub percent: f64,
}

/// The summary of a coverage directory's profiles, from Homebrew's `llvm-cov`, without the SDP's
/// headers and Rust's standard library.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct CoverageSummary {
    /// Lines.
    pub lines: CoverageCount,
    /// Functions.
    pub functions: CoverageCount,
    /// Regions: the pieces of code with a count of their own.
    pub regions: CoverageCount,
    /// Branches: each way out of a condition.
    pub branches: CoverageCount,
}

/// What `qnx-mac run --coverage` brought back.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct RunCoverage {
    /// The coverage directory on the Mac, where the runs of each program's latest build accumulate.
    pub dir: String,
    /// This run's profiles, written into `dir`: one per module (the program, each shared library).
    #[serde(default)]
    pub profiles: Vec<String>,
    /// The profiles in `dir` of each program's latest build, merged; null when there is none.
    #[serde(default)]
    pub profdata: Option<String>,
    /// Whether the program ran in continuous mode (`--coverage-continuous`).
    pub continuous: bool,
    /// Whether this run's counts are whole: false after a crash or a timeout without continuous
    /// mode, when a profile couldn't come back, or when there is none.
    pub complete: bool,
    /// Why this run has no profile (a program not built with coverage, a crash in plain mode).
    #[serde(default)]
    pub error: Option<String>,
    /// What else to know: a profile left out (one that can't be read; one of an earlier build of a
    /// program, whose counts are never added to the latest build's), a binary missing from `dir`.
    #[serde(default)]
    pub warning: Option<String>,
    /// The summary of the profiles of each program's latest build in `dir`; null when there is
    /// none.
    #[serde(default)]
    pub summary: Option<CoverageSummary>,
}

/// `qnx-mac cargo --coverage`'s profiles, added up over the programs it ran on QNX, and the summary
/// of the directory's profiles of each program's latest build.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct CargoCoverage {
    /// The coverage directory on the Mac.
    pub dir: String,
    /// The runs made with `--coverage`.
    pub runs: u64,
    /// The profiles they brought back.
    #[serde(default)]
    pub profiles: Vec<String>,
    /// The programs that brought none back (a crash, a timeout).
    #[serde(default)]
    pub programs_without_profile: Vec<String>,
    /// Whether every run's counts are whole.
    pub complete: bool,
    /// The profiles in `dir` of each program's latest build, merged; null when there is none.
    #[serde(default)]
    pub profdata: Option<String>,
    /// The summary of the profiles of each program's latest build in `dir`; null when there is
    /// none.
    #[serde(default)]
    pub summary: Option<CoverageSummary>,
    /// Why there is no summary.
    #[serde(default)]
    pub error: Option<String>,
    /// What else to know: each run's `warning`, after its program's name, then the directory's.
    #[serde(default)]
    pub warning: Option<String>,
}

/// One function of a source file, from `qnx-mac coverage report --format json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct CoverageFunction {
    /// Its name, demangled (a static function's without the file's).
    pub name: String,
    /// The line it starts on.
    pub line: u64,
    /// How many times it ran.
    pub count: u64,
}

/// One source file of a coverage report.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct CoverageFile {
    /// The source file, as it was compiled.
    pub path: String,
    /// Its summary.
    pub summary: CoverageSummary,
    /// The lines never run, as `[first, last]` ranges.
    #[serde(default)]
    pub uncovered: Vec<[u64; 2]>,
    /// Its functions, by line.
    #[serde(default)]
    pub functions: Vec<CoverageFunction>,
}

/// `qnx-mac coverage report --format json`'s result: `ok: false` with `error` when there is
/// nothing to report on.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct CoverageReport {
    /// Whether there was a report.
    pub ok: bool,
    /// The coverage directory.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dir: Option<String>,
    /// Its profiles, merged.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profdata: Option<String>,
    /// The binaries reported on.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binaries: Option<Vec<String>>,
    /// How many profiles the directory holds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profiles: Option<u64>,
    /// The summary over every file.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary: Option<CoverageSummary>,
    /// Each source file, by path.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub files: Option<Vec<CoverageFile>>,
    /// What llvm-cov warned about.
    #[serde(default)]
    pub warning: Option<String>,
    /// Why there is no report.
    #[serde(default)]
    pub error: Option<String>,
}

/// Reads `qnx-mac coverage report --format json`'s result.
pub fn parse(command: &'static str, line: &[u8]) -> Result<CoverageReport, crate::cli::CliError> {
    serde_json::from_slice(line)
        .map_err(|source| crate::cli::CliError::BadResult { command, source })
}

/// A source file as `qnx_coverage_report` returns it: its uncovered ranges and the functions that
/// never ran, each list cut to what a result can hold, with what was left out counted.
#[derive(Debug, Clone, PartialEq, Serialize, JsonSchema)]
pub struct ListedFile {
    /// The source file.
    pub path: String,
    /// Its summary.
    pub summary: CoverageSummary,
    /// The lines that ran never, as `[first, last]` ranges, first first: at most 32.
    pub uncovered: Vec<[u64; 2]>,
    /// Ranges left out of `uncovered`.
    pub uncovered_omitted: u64,
    /// The functions that never ran, by line: at most 32.
    pub functions_not_run: Vec<CoverageFunction>,
    /// Functions left out of `functions_not_run`.
    pub functions_not_run_omitted: u64,
}

/// The files of a report, those with the most lines never run first (then by path), at most
/// [`limits::COVERAGE_FILES_MAX`] of them with at most [`limits::COVERAGE_RANGES_MAX`] ranges and
/// functions each, and how many files were left out.
pub fn listed(files: &[CoverageFile]) -> (Vec<ListedFile>, u64) {
    let missed = |file: &CoverageFile| {
        file.summary
            .lines
            .count
            .saturating_sub(file.summary.lines.covered)
    };
    let mut sorted: Vec<&CoverageFile> = files.iter().collect();
    sorted.sort_by(|a, b| missed(b).cmp(&missed(a)).then_with(|| a.path.cmp(&b.path)));
    let omitted = crate::convert::u64_of(sorted.len().saturating_sub(limits::COVERAGE_FILES_MAX));
    let listed = sorted
        .into_iter()
        .take(limits::COVERAGE_FILES_MAX)
        .map(|file| {
            let not_run: Vec<&CoverageFunction> =
                file.functions.iter().filter(|f| f.count == 0).collect();
            ListedFile {
                path: file.path.clone(),
                summary: file.summary,
                uncovered: file
                    .uncovered
                    .iter()
                    .take(limits::COVERAGE_RANGES_MAX)
                    .copied()
                    .collect(),
                uncovered_omitted: crate::convert::u64_of(
                    file.uncovered
                        .len()
                        .saturating_sub(limits::COVERAGE_RANGES_MAX),
                ),
                functions_not_run: not_run
                    .iter()
                    .take(limits::COVERAGE_RANGES_MAX)
                    .map(|&f| f.clone())
                    .collect(),
                functions_not_run_omitted: crate::convert::u64_of(
                    not_run.len().saturating_sub(limits::COVERAGE_RANGES_MAX),
                ),
            }
        })
        .collect();
    (listed, omitted)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn count(count: u64, covered: u64) -> CoverageCount {
        CoverageCount {
            count,
            covered,
            percent: 0.0,
        }
    }

    fn file(path: &str, lines: u64, covered: u64, ranges: u64, functions: u64) -> CoverageFile {
        CoverageFile {
            path: path.to_owned(),
            summary: CoverageSummary {
                lines: count(lines, covered),
                functions: count(functions, 0),
                regions: count(0, 0),
                branches: count(0, 0),
            },
            uncovered: (0..ranges).map(|i| [i * 10 + 1, i * 10 + 2]).collect(),
            functions: (0..functions)
                .map(|i| CoverageFunction {
                    name: format!("f{i}"),
                    line: i,
                    count: i % 2,
                })
                .collect(),
        }
    }

    #[test]
    fn files_with_the_most_lines_never_run_come_first_and_the_lists_are_capped() {
        let files: Vec<CoverageFile> = (0..20_u64)
            .map(|i| file(&format!("f{i:02}.c"), 100, i * 5, 40, 70))
            .collect();
        let (listed, omitted) = listed(&files);
        assert_eq!(omitted, 4);
        assert_eq!(listed.len(), limits::COVERAGE_FILES_MAX);
        assert_eq!(listed[0].path, "f00.c");
        assert_eq!(listed[15].path, "f15.c");
        assert_eq!(listed[0].uncovered.len(), limits::COVERAGE_RANGES_MAX);
        assert_eq!(listed[0].uncovered_omitted, 8);
        // 35 of the 70 functions never ran: 32 listed, 3 left out.
        assert_eq!(listed[0].functions_not_run.len(), 32);
        assert_eq!(listed[0].functions_not_run_omitted, 3);
        assert!(listed[0].functions_not_run.iter().all(|f| f.count == 0));
    }

    #[test]
    fn ties_go_by_path() {
        let files = vec![file("b.c", 10, 5, 1, 0), file("a.c", 10, 5, 1, 0)];
        let (listed, omitted) = listed(&files);
        assert_eq!(omitted, 0);
        assert_eq!(listed[0].path, "a.c");
    }
}
