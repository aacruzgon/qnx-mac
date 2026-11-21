//! `qnx_cargo_build` and `qnx_cargo_test`: a Rust project built for QNX with `qnx-mac cargo`, and
//! its tests run on QNX.
//!
//! The parameters are fields, never a free argument list: cargo options such as `--config` or
//! `-Z unstable-options` can run any program, for the same reason that `qnx_build` has an
//! allowlist (docs/mcp.md, "Build arguments").

use std::collections::BTreeMap;
use std::path::Path;
use std::time::Duration;

use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::CallToolResult;
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, tool, tool_router};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use super::jobs::start_and_wait;
use super::run::{MemcheckChoice, MemcheckParams, RunResult, memcheck_args};
use super::{JobReply, advice, default_wait, in_range};
use crate::cli::{CargoArtifact, CargoMemcheck, CargoReport, CargoTests};
use crate::jobs::{JobKind, JobSpec, Slot};
use crate::limits;
use crate::paths::Use;
use crate::schema;
use crate::server::{Server, refusal};
use crate::truncate::head_and_tail;

const fn default_timeout() -> u64 {
    limits::RUN_TIMEOUT_DEFAULT_SECONDS
}

const fn default_output() -> u64 {
    // limits::RUN_OUTPUT_DEFAULT_BYTES, as a u64; run.rs's test checks they agree.
    16 * 1024
}

/// What to build, for both tools.
#[derive(Debug, Clone, Default, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct CargoTarget {
    /// The cargo project: a directory with a Cargo.toml, a root or a directory inside one (default:
    /// the first root).
    pub cwd: Option<String>,
    /// Build with the release profile (`--release`).
    #[serde(default)]
    pub release: bool,
    /// A profile of the project's own instead, such as one with `panic = "abort"` (`--profile`).
    pub profile: Option<String>,
    /// In a workspace, the package (`-p`).
    pub package: Option<String>,
    /// Only this binary (`--bin`).
    pub bin: Option<String>,
    /// Only this example (`--example`).
    pub example: Option<String>,
    /// Features to turn on (`--features`), at most 64.
    #[serde(default)]
    pub features: Vec<String>,
    /// Turn on every feature (`--all-features`).
    #[serde(default)]
    pub all_features: bool,
    /// Leave the default features off (`--no-default-features`).
    #[serde(default)]
    pub no_default_features: bool,
}

/// `qnx_cargo_build`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct CargoBuildParams {
    /// What to build.
    #[serde(flatten)]
    pub target: CargoTarget,
    /// How long this call waits for the build before returning a running job for `qnx_job_wait`
    /// (0 to 45). The first build of a project builds std too: a minute or so.
    #[serde(default = "default_wait")]
    #[schemars(range(min = 0, max = 45))]
    pub wait_seconds: u64,
}

/// `qnx_cargo_test`'s parameters.
#[derive(Debug, Clone, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct CargoTestParams {
    /// What to build and test.
    #[serde(flatten)]
    pub target: CargoTarget,
    /// Only this integration test target, `tests/<name>.rs` (`--test`).
    pub test: Option<String>,
    /// Run only the tests whose names contain this text (passed to the test harness after `--`).
    pub filter: Option<String>,
    /// Environment variables for the test binaries on QNX, such as `{"RUST_BACKTRACE": "1"}`:
    /// names of letters, digits and _, at most 64.
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    /// Give up on a test binary after this many seconds on QNX, a boot included without the
    /// persistent VM (1 to 3600); it then counts as failed with `exit_code` 124.
    #[serde(default = "default_timeout")]
    #[schemars(range(min = 1, max = 3600))]
    pub timeout_seconds: u64,
    /// The output returned per stream of each run on QNX, cut as for `qnx_run` (1,024 to 262,144).
    #[serde(default = "default_output")]
    #[schemars(range(min = 1024, max = 262_144))]
    pub max_output_bytes: u64,
    /// How long this call waits before returning a running job for `qnx_job_wait` (0 to 45).
    #[serde(default = "default_wait")]
    #[schemars(range(min = 0, max = 45))]
    pub wait_seconds: u64,
    /// Check each test binary's heap with QNX's librcheck, as `qnx_run`'s `memcheck` does: each
    /// run's `memcheck`, and the sum in the result's. `off` by default.
    #[serde(default)]
    pub memcheck: MemcheckChoice,
    /// With `memcheck`, also record where each leaked block was allocated.
    #[serde(default)]
    pub memcheck_stacks: bool,
    /// With `memcheck`, the status (1 to 123) a test binary exits with when it passes but librcheck
    /// found errors or leaks, which makes the tests fail; without it, findings don't fail them.
    #[serde(default)]
    #[schemars(range(min = 1, max = 123))]
    pub memcheck_status: Option<u64>,
    /// Build the workspace's own crates with Rust's source-based coverage (`-C
    /// instrument-coverage`) and bring each test binary's profile back into `qnx-coverage` in the
    /// project, summed up in the result's `coverage`; `qnx_coverage_report` then lists what never
    /// ran. Needs a toolchain whose LLVM has Homebrew's major version (refused otherwise, naming
    /// one that would do), and builds std again the first time.
    #[serde(default)]
    pub coverage: bool,
}

/// A program cargo ran on QNX.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct CargoRunResult {
    /// The program on the Mac: a test binary, or a doctest's.
    pub program: String,
    /// Its arguments.
    pub args: Vec<String>,
    /// How it ran, as `qnx_run` reports a run.
    #[serde(flatten)]
    pub result: RunResult,
}

/// A cargo build's or test's result.
#[derive(Debug, Clone, Serialize, JsonSchema)]
pub struct CargoResult {
    /// Whether cargo succeeded. Compiler errors and failed tests are a normal result: read
    /// diagnostics and tests.
    pub ok: bool,
    /// cargo's status: 101 for a failed build or failed tests; 126 when qnx-mac refused before
    /// cargo ran (no Rust toolchain, no rust-src: see error).
    pub exit_code: i32,
    /// How long it took.
    pub seconds: Option<f64>,
    /// The Rust toolchain used.
    pub toolchain: Option<String>,
    /// Its rustc version.
    pub rustc: Option<String>,
    /// Whether `RUSTC_BOOTSTRAP=1` was set, for a toolchain that isn't a nightly.
    pub bootstrap: Option<bool>,
    /// What cargo built for QNX: programs and test binaries for `qnx_run` and `qnx_debug_start`.
    pub artifacts: Vec<CargoArtifact>,
    /// For tests: each test binary's and each crate's doctests' counts.
    pub tests: Option<Vec<CargoTests>>,
    /// For tests: each program run on QNX, with its output.
    pub runs: Option<Vec<CargoRunResult>>,
    /// With `memcheck`: the errors and leaks of all the runs, and the programs that had them.
    pub memcheck: Option<CargoMemcheck>,
    /// With `coverage`: the profiles of all the runs, the programs that brought none back, and the
    /// summary of the coverage directory's profiles of each program's latest build (a test rebuilt,
    /// or older than its sources, since it last ran counts for nothing until it runs again).
    pub coverage: Option<Box<crate::coverage::CargoCoverage>>,
    /// rustdoc's doctest report, when there is one.
    pub output: Option<String>,
    /// cargo's messages: warnings, errors, progress.
    pub diagnostics: String,
    /// Bytes left out of diagnostics, when they were longer than 64 KiB.
    pub diagnostics_omitted_bytes: Option<u64>,
    /// Why qnx-mac refused, with `exit_code` 126.
    pub error: Option<String>,
}

impl CargoResult {
    /// The result for a report, with each run's output cut to `max` bytes per stream.
    pub fn new(report: &CargoReport, max: usize) -> Self {
        let diagnostics = head_and_tail(&report.diagnostics, limits::BUILD_DIAGNOSTICS_MAX_BYTES);
        Self {
            ok: report.ok,
            exit_code: report.exit_code,
            seconds: report.seconds,
            toolchain: report.toolchain.clone(),
            rustc: report.rustc.clone(),
            bootstrap: report.bootstrap,
            artifacts: report.artifacts.clone(),
            tests: report.tests.clone(),
            runs: report.runs.as_ref().map(|runs| {
                runs.iter()
                    .map(|run| CargoRunResult {
                        program: run.program.clone(),
                        args: run.args.clone(),
                        result: RunResult::new(&run.run, max),
                    })
                    .collect()
            }),
            memcheck: report.memcheck.clone(),
            coverage: report.coverage.clone(),
            output: report
                .output
                .as_deref()
                .map(|output| head_and_tail(output, max).text),
            diagnostics: diagnostics.text,
            diagnostics_omitted_bytes: (diagnostics.omitted_bytes > 0)
                .then(|| crate::convert::u64_of(diagnostics.omitted_bytes)),
            error: report.error.clone(),
        }
    }
}

/// A parameter that can't be passed to cargo.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum CargoParamError {
    /// A name with characters cargo names don't have, or one that would read as an option.
    #[error(
        "{field} {value:?} isn't a cargo name: use letters, digits and _ - . + (and / in a feature), not starting with -"
    )]
    BadName {
        /// The parameter.
        field: &'static str,
        /// What was given.
        value: String,
    },
    /// Too many features.
    #[error("{given} features were given; at most {max} are taken")]
    TooManyFeatures {
        /// How many.
        given: usize,
        /// The limit.
        max: usize,
    },
    /// `release` and `profile` together.
    #[error("release and profile can't be given together: release is the profile named release")]
    ReleaseAndProfile,
    /// A filter that would read as an option of the test harness, or holds a control character.
    #[error("the filter {0:?} can't start with - or hold a control character")]
    BadFilter(String),
}

/// Whether a package, target, profile or feature name can be passed: what cargo names use, and
/// never a leading `-`, which cargo would read as an option.
fn cargo_name(value: &str, slash: bool) -> bool {
    !value.is_empty()
        && value.len() <= limits::CARGO_NAME_MAX_BYTES
        && !value.starts_with('-')
        && value.chars().all(|c| {
            c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.' | '+') || (slash && c == '/')
        })
}

/// cargo's arguments for what to build, after the command.
fn target_args(target: &CargoTarget, manifest: &Path) -> Result<Vec<String>, CargoParamError> {
    let mut args = vec!["--manifest-path".to_owned(), manifest.display().to_string()];
    if target.release && target.profile.is_some() {
        return Err(CargoParamError::ReleaseAndProfile);
    }
    if target.release {
        args.push("--release".to_owned());
    }
    for (field, option, value) in [
        ("profile", "--profile", &target.profile),
        ("package", "--package", &target.package),
        ("bin", "--bin", &target.bin),
        ("example", "--example", &target.example),
    ] {
        if let Some(value) = value {
            if !cargo_name(value, false) {
                return Err(CargoParamError::BadName {
                    field,
                    value: value.clone(),
                });
            }
            args.push(option.to_owned());
            args.push(value.clone());
        }
    }
    if target.features.len() > limits::CARGO_FEATURES_MAX {
        return Err(CargoParamError::TooManyFeatures {
            given: target.features.len(),
            max: limits::CARGO_FEATURES_MAX,
        });
    }
    if let Some(bad) = target
        .features
        .iter()
        .find(|feature| !cargo_name(feature, true))
    {
        return Err(CargoParamError::BadName {
            field: "feature",
            value: bad.clone(),
        });
    }
    if !target.features.is_empty() {
        args.push("--features".to_owned());
        args.push(target.features.join(","));
    }
    if target.all_features {
        args.push("--all-features".to_owned());
    }
    if target.no_default_features {
        args.push("--no-default-features".to_owned());
    }
    Ok(args)
}

/// cargo's arguments for `qnx_cargo_test`, after the command: what to build, the test target,
/// and the filter after `--`. Every test binary runs, past a failing one (`--no-fail-fast`), so that
/// one call reports every failure.
fn test_args(params: &CargoTestParams, manifest: &Path) -> Result<Vec<String>, CargoParamError> {
    let mut args = target_args(&params.target, manifest)?;
    args.push("--no-fail-fast".to_owned());
    if let Some(test) = &params.test {
        if !cargo_name(test, false) {
            return Err(CargoParamError::BadName {
                field: "test",
                value: test.clone(),
            });
        }
        args.push("--test".to_owned());
        args.push(test.clone());
    }
    if let Some(filter) = &params.filter {
        if filter.starts_with('-')
            || filter.chars().any(char::is_control)
            || filter.len() > limits::ARG_MAX_BYTES
        {
            return Err(CargoParamError::BadFilter(filter.clone()));
        }
        args.push("--".to_owned());
        args.push(filter.clone());
    }
    Ok(args)
}

impl Server {
    /// The project directory and its Cargo.toml, checked against the roots.
    fn cargo_project(
        &self,
        cwd: Option<&str>,
    ) -> Result<(std::path::PathBuf, std::path::PathBuf), String> {
        let roots = &self.context().roots;
        let directory = match cwd {
            Some(cwd) => roots.check("the cargo project", cwd, None, Use::ExistingDirectory),
            None => roots
                .first()
                .map(Path::to_path_buf)
                .ok_or(crate::paths::PathError::NoRoots),
        }
        .map_err(|error| advice::path(&error, roots))?;
        let manifest = directory.join("Cargo.toml");
        let manifest = roots
            .check(
                "the project's Cargo.toml",
                &manifest.display().to_string(),
                None,
                Use::ExistingFile,
            )
            .map_err(|error| match error {
                crate::paths::PathError::NotFound { .. } => format!(
                    "{} has no Cargo.toml: give cwd, the directory of the cargo project.",
                    directory.display()
                ),
                other => advice::path(&other, roots),
            })?;
        Ok((directory, manifest))
    }
}

#[tool_router(router = cargo_tools, vis = "pub(crate)")]
impl Server {
    /// Builds a Rust cargo project for QNX 8.0 aarch64le (Rust's aarch64-unknown-qnx) with
    /// `qnx-mac cargo build`: std is built from the toolchain's source, which takes a minute or so
    /// the first time; C code in crates is compiled with qnx-clang. The project's build scripts and
    /// proc macros run on this Mac, as with any cargo build. The programs in `artifacts` go to
    /// `qnx_run` and `qnx_debug_start`. If it takes longer than `wait_seconds`, this returns a
    /// running job for `qnx_job_wait`.
    #[tool(
        name = "qnx_cargo_build",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = true, open_world_hint = false),
        input_schema = schema::input::<CargoBuildParams>(),
        output_schema = schema::output::<JobReply<CargoResult>>()
    )]
    pub(crate) async fn qnx_cargo_build(
        &self,
        Parameters(params): Parameters<CargoBuildParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let wait = match in_range(
            "wait_seconds",
            params.wait_seconds,
            0,
            limits::WAIT_MAX_SECONDS,
        ) {
            Ok(wait) => wait,
            Err(error) => return refusal(format!("{error}.")),
        };
        let (directory, manifest) = match self.cargo_project(params.target.cwd.as_deref()) {
            Ok(project) => project,
            Err(message) => return refusal(message),
        };
        let args = match target_args(&params.target, &manifest) {
            Ok(args) => args,
            Err(error) => return refusal(advice::cargo_param(&error)),
        };
        let spec = JobSpec {
            kind: JobKind::CargoBuild,
            spawn: self
                .context()
                .qnx_mac
                .command(["cargo", "--json", "build"])
                .args(&args)
                .cwd(&directory),
            program: Some(manifest.display().to_string()),
            slot: Slot::Build,
            activity: "building with cargo (the first build of a project builds std too)",
            output_limit: limits::RUN_OUTPUT_DEFAULT_BYTES,
        };
        start_and_wait(self, spec, Duration::from_secs(wait), &context).await
    }

    /// Builds a Rust cargo project's tests for QNX and runs them on QNX with `qnx-mac cargo test`:
    /// unit tests, integration tests and doctests, each test binary with qnx-mac run, all of them
    /// even after one fails. Start the
    /// persistent VM first (`qnx_vm_start`): without it each test binary boots QNX. The result has
    /// each binary's counts in `tests` and its output in `runs`. Build scripts and proc macros run
    /// on this Mac. If it takes longer than `wait_seconds`, this returns a running job for
    /// `qnx_job_wait`.
    #[tool(
        name = "qnx_cargo_test",
        annotations(read_only_hint = false, destructive_hint = false, idempotent_hint = false, open_world_hint = false),
        input_schema = schema::input::<CargoTestParams>(),
        output_schema = schema::output::<JobReply<CargoResult>>(),
        meta = super::large_result_meta()
    )]
    pub(crate) async fn qnx_cargo_test(
        &self,
        Parameters(params): Parameters<CargoTestParams>,
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResult, ErrorData> {
        let checked = (|| {
            let timeout = in_range(
                "timeout_seconds",
                params.timeout_seconds,
                1,
                limits::RUN_TIMEOUT_MAX_SECONDS,
            )?;
            let wait = in_range(
                "wait_seconds",
                params.wait_seconds,
                0,
                limits::WAIT_MAX_SECONDS,
            )?;
            let max_output = in_range(
                "max_output_bytes",
                params.max_output_bytes,
                crate::convert::u64_of(limits::RUN_OUTPUT_MIN_BYTES),
                crate::convert::u64_of(limits::RUN_OUTPUT_MAX_BYTES),
            )?;
            Ok::<_, super::RangeError>((timeout, wait, max_output))
        })();
        let (timeout, wait, max_output) = match checked {
            Ok(values) => values,
            Err(error) => return refusal(format!("{error}.")),
        };
        let Ok(output_limit) = usize::try_from(max_output) else {
            return refusal("max_output_bytes is too large for this Mac.");
        };
        let env = match crate::program_env::args(&params.env) {
            Ok(env) => env,
            Err(error) => return refusal(advice::env(&error)),
        };
        let (directory, manifest) = match self.cargo_project(params.target.cwd.as_deref()) {
            Ok(project) => project,
            Err(message) => return refusal(message),
        };
        let args = match test_args(&params, &manifest) {
            Ok(args) => args,
            Err(error) => return refusal(advice::cargo_param(&error)),
        };
        let memcheck = match memcheck_args(MemcheckParams {
            memcheck: params.memcheck,
            stacks: params.memcheck_stacks,
            status: params.memcheck_status,
        }) {
            Ok(memcheck) => memcheck,
            Err(message) => return refusal(message),
        };
        let spawn = self
            .context()
            .qnx_mac
            .command(["cargo", "--json", "--timeout"])
            .arg(timeout.to_string())
            .arg("--max-output")
            .arg(max_output.to_string())
            .args(&memcheck)
            .args(
                params
                    .coverage
                    .then(|| format!("--coverage={}", directory.join("qnx-coverage").display())),
            )
            .args(&env)
            .arg("test")
            .args(&args)
            .cwd(&directory);
        let spec = JobSpec {
            kind: JobKind::CargoTest,
            spawn,
            program: Some(manifest.display().to_string()),
            slot: Slot::Build,
            activity: "building the tests and running them on QNX",
            output_limit,
        };
        start_and_wait(self, spec, Duration::from_secs(wait), &context).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn manifest() -> &'static Path {
        Path::new("/p/Cargo.toml")
    }

    #[test]
    fn the_fields_become_cargo_options() {
        let target = CargoTarget {
            release: true,
            package: Some("app".into()),
            bin: Some("server".into()),
            features: vec!["serde/derive".into(), "tls".into()],
            no_default_features: true,
            ..CargoTarget::default()
        };
        assert_eq!(
            target_args(&target, manifest()).unwrap(),
            [
                "--manifest-path",
                "/p/Cargo.toml",
                "--release",
                "--package",
                "app",
                "--bin",
                "server",
                "--features",
                "serde/derive,tls",
                "--no-default-features"
            ]
        );
        assert_eq!(
            target_args(&CargoTarget::default(), manifest()).unwrap(),
            ["--manifest-path", "/p/Cargo.toml"]
        );
    }

    #[test]
    fn a_name_that_reads_as_an_option_or_has_odd_characters_is_refused() {
        for bad in ["--config=x", "-Zunstable-options", "a b", "a;b", "", "a\nb"] {
            let target = CargoTarget {
                package: Some(bad.into()),
                ..CargoTarget::default()
            };
            assert!(
                matches!(
                    target_args(&target, manifest()),
                    Err(CargoParamError::BadName {
                        field: "package",
                        ..
                    })
                ),
                "{bad:?}"
            );
            let target = CargoTarget {
                features: vec![bad.into()],
                ..CargoTarget::default()
            };
            assert!(target_args(&target, manifest()).is_err(), "{bad:?}");
        }
        // A slash only in a feature.
        let target = CargoTarget {
            bin: Some("a/b".into()),
            ..CargoTarget::default()
        };
        assert!(target_args(&target, manifest()).is_err());
        let target = CargoTarget {
            release: true,
            profile: Some("abort".into()),
            ..CargoTarget::default()
        };
        assert_eq!(
            target_args(&target, manifest()),
            Err(CargoParamError::ReleaseAndProfile)
        );
        let target = CargoTarget {
            features: (0..=limits::CARGO_FEATURES_MAX)
                .map(|i| format!("f{i}"))
                .collect(),
            ..CargoTarget::default()
        };
        assert!(matches!(
            target_args(&target, manifest()),
            Err(CargoParamError::TooManyFeatures { .. })
        ));
    }

    fn test_params(test: Option<&str>, filter: Option<&str>) -> CargoTestParams {
        CargoTestParams {
            target: CargoTarget {
                profile: Some("abort".into()),
                ..CargoTarget::default()
            },
            test: test.map(str::to_owned),
            filter: filter.map(str::to_owned),
            env: BTreeMap::new(),
            timeout_seconds: 300,
            max_output_bytes: 16_384,
            wait_seconds: 40,
            memcheck: MemcheckChoice::Off,
            coverage: false,
            memcheck_stacks: false,
            memcheck_status: None,
        }
    }

    #[test]
    fn the_filter_goes_to_the_harness_after_a_double_dash() {
        assert_eq!(
            test_args(
                &test_params(Some("integration"), Some("tests::adds")),
                manifest()
            )
            .unwrap(),
            [
                "--manifest-path",
                "/p/Cargo.toml",
                "--profile",
                "abort",
                "--no-fail-fast",
                "--test",
                "integration",
                "--",
                "tests::adds"
            ]
        );
        for bad in ["--include-ignored", "-q", "a\nb"] {
            assert_eq!(
                test_args(&test_params(None, Some(bad)), manifest()),
                Err(CargoParamError::BadFilter(bad.into())),
                "{bad:?}"
            );
        }
        assert!(test_args(&test_params(Some("--x"), None), manifest()).is_err());
    }
}
