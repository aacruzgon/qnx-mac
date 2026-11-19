//! Code coverage, as `qnx-mac run --json`'s `coverage` gives it (docs/design/coverage.md), read into
//! typed values: the golden files `run-*-coverage*.json` in `mcp/tests/golden/` are parsed with these
//! types, so a renamed or retyped field fails a test.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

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
    /// The coverage directory on the Mac, where the runs accumulate.
    pub dir: String,
    /// This run's profiles, written into `dir`: one per module (the program, each shared library).
    #[serde(default)]
    pub profiles: Vec<String>,
    /// Every profile in `dir`, merged; null when there is none.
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
    /// What else to know: a profile left out, a binary rebuilt since the directory's earlier runs.
    #[serde(default)]
    pub warning: Option<String>,
    /// The summary of every profile in `dir`; null when there is none.
    #[serde(default)]
    pub summary: Option<CoverageSummary>,
}

/// `qnx-mac cargo --coverage`'s profiles, added up over the programs it ran on QNX, and the summary
/// of every profile in the directory, which the runs accumulate in.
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
    /// Every profile in `dir`, merged; null when there is none.
    #[serde(default)]
    pub profdata: Option<String>,
    /// The summary of every profile in `dir`; null when there is none.
    #[serde(default)]
    pub summary: Option<CoverageSummary>,
    /// Why there is no summary.
    #[serde(default)]
    pub error: Option<String>,
    /// What else to know, as a run's `warning`.
    #[serde(default)]
    pub warning: Option<String>,
}
