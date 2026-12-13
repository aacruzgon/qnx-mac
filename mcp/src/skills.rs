//! The Agent Skill the server serves over MCP (SEP-2640, the `io.modelcontextprotocol/skills`
//! extension): `skills/qnx-mac` of the qnx-mac checkout the server belongs to, as
//! `skill://qnx-mac/SKILL.md` and its references, through rmcp's [`SkillCatalog`].
//!
//! The server finds the folder from `--qnx-mac`, which is always `<checkout>/bin/qnx-mac`
//! (`qnx-mac mcp serve` passes its own path, and every client entry that `install` writes runs it),
//! so a server started from any client, or from the binary in `mcp/target`, serves the skill of the
//! checkout whose CLI it runs. An installation (Homebrew's) keeps it in `share/qnx-mac/skills`.
//!
//! Only the skill's own files are served, the ones `qnx-mac skill install --zip` copies:
//! `SKILL.md` and `references/*.md` (names that don't start with a dot). Whatever else lies in
//! `skills/` (another skill's folder, an editor's backup such as `SKILL.md~` or `#SKILL.md#`, a
//! swap file, a subfolder of `references/`) is neither listed nor read, nor shown in a directory.
//!
//! At start-up, without the folder, or with a skill the catalog won't serve (a symbolic link or a
//! file it can't read anywhere in the folder, a `SKILL.md` without valid frontmatter), the server
//! says why in its log and declares neither resources nor the extension: the tools work as before.
//!
//! While the server runs, each `skills/list` and `skills/get` loads the folder again. A load that
//! serves the skill replaces what was served; one that doesn't (a half-written `SKILL.md`, a link
//! planted, a file made unreadable, the folder or `skills/` itself gone during a `git checkout`)
//! is dropped, and the server keeps serving the last load that did, its listing and its bytes
//! together, so that every read still matches the digests the client was given. The log says
//! once why a load was dropped, and again only when the reason changes; the next load that serves
//! the skill replaces the old one, and the log says so.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError, RwLock};

use rmcp::ErrorData;
use rmcp::handler::server::skill_catalog::SkillCatalog;
use rmcp::model::{
    GetSkillRequestParams, GetSkillResult, ListResourcesResult, ListSkillsResult,
    PaginatedRequestParams, ReadResourceDirectoryRequestParams, ReadResourceDirectoryResult,
    ReadResourceRequestParams, ReadResourceResult, Skill, SkillResources,
};
use serde_json::Value;

/// The skill's name, its folder's name under `skills/`.
pub const SKILL_NAME: &str = "qnx-mac";

/// The URI of the skill's `SKILL.md`.
pub const SKILL_URI: &str = "skill://qnx-mac/SKILL.md";

/// The URI of the skill's folder.
const SKILL_DIR_URI: &str = "skill://qnx-mac";

/// The URI of the skill's `references` folder.
const REFERENCES_URI: &str = "skill://qnx-mac/references";

/// The skills the server serves: the qnx-mac skill of the checkout's `skills/` folder, if it could
/// be served at start-up.
#[derive(Debug, Clone, Default)]
pub struct Skills {
    served: Option<Arc<Served>>,
}

/// The skill being served, and what a new load needs.
#[derive(Debug)]
struct Served {
    /// The checkout's `skills/` folder.
    dir: PathBuf,
    /// The last load that served the skill: a catalog holds the bytes of the files it listed.
    current: RwLock<Arc<SkillCatalog>>,
    /// Held for a whole load and its swap, so that an older load never replaces a newer one. Holds
    /// why the last load was dropped, until one serves the skill again, so that it is logged once.
    loading: Mutex<Option<String>>,
}

/// The `skills/` folder of the checkout `qnx_mac` belongs to: `<checkout>/skills` for
/// `<checkout>/bin/qnx-mac`, by the real path of `qnx_mac` when it has one. In an installation
/// (Homebrew's), which has no `skills/` beside `bin/`, the skill is in `share/qnx-mac/skills`,
/// named by the path given when that leads to the same folder: `opt/qnx-mac/share/...` outlives
/// `brew upgrade` and `brew cleanup`, which remove the version's `Cellar` folder under a running
/// server, and the skill is read again from it at each request.
pub fn skills_dir(qnx_mac: &Path) -> Option<PathBuf> {
    let real = std::fs::canonicalize(qnx_mac).unwrap_or_else(|_| qnx_mac.to_path_buf());
    let top = real.parent()?.parent()?;
    let installed = top.join("share/qnx-mac/skills");
    if !top.join("skills").exists() && installed.is_dir() {
        let stable = qnx_mac
            .parent()
            .and_then(Path::parent)
            .map(|given| given.join("share/qnx-mac/skills"))
            .filter(|stable| {
                stable.is_absolute()
                    && std::fs::canonicalize(stable).ok() == std::fs::canonicalize(&installed).ok()
            });
        return Some(stable.unwrap_or(installed));
    }
    Some(top.join("skills"))
}

impl Skills {
    /// No skills: the server declares neither resources nor the skills extension.
    pub fn none() -> Self {
        Self::default()
    }

    /// Loads the skill of the checkout `qnx_mac` belongs to, saying in the log what is served or
    /// why nothing is. Reads the skill's files (about 60 KB) with blocking I/O, once, at start-up.
    pub fn load(qnx_mac: &Path) -> Self {
        let Some(dir) = skills_dir(qnx_mac) else {
            tracing::warn!(
                qnx_mac = %qnx_mac.display(),
                "the qnx-mac skill isn't served: --qnx-mac isn't <checkout>/bin/qnx-mac; the tools work without it"
            );
            return Self::none();
        };
        Self::load_dir(&dir)
    }

    /// Loads the qnx-mac skill below `dir`, a checkout's `skills/` folder.
    pub fn load_dir(dir: &Path) -> Self {
        let catalog = match load(dir) {
            Ok(catalog) => catalog,
            Err(why) => {
                tracing::warn!("the qnx-mac skill isn't served: {why}; the tools work without it");
                return Self::none();
            }
        };
        tracing::info!(
            skill = SKILL_URI,
            folder = %dir.join(SKILL_NAME).display(),
            files = own_skill(&catalog).map_or(0, |skill| file_count(&skill)),
            "serving the qnx-mac skill (MCP skills extension)"
        );
        Self {
            served: Some(Arc::new(Served {
                dir: dir.to_path_buf(),
                current: RwLock::new(Arc::new(catalog)),
                loading: Mutex::new(None),
            })),
        }
    }

    /// Whether the qnx-mac skill is served, and so resources and the skills extension declared.
    pub fn served(&self) -> bool {
        self.served.is_some()
    }

    /// `skills/list`: the qnx-mac skill, as it is on disk now if it can be served as it is, or else
    /// as the last load that could served it.
    pub async fn list(&self, cursor: Option<&str>) -> Result<ListSkillsResult, ErrorData> {
        let served = self.serving()?;
        no_cursor(cursor)?;
        let catalog = Served::refresh(served).await;
        Ok(ListSkillsResult::with_all_items(vec![own_skill(&catalog)?]))
    }

    /// `skills/get`: the qnx-mac skill by its `SKILL.md` URI, as [`list`](Self::list) gives it;
    /// `-32602` for any other URI.
    pub async fn get(&self, uri: &str) -> Result<GetSkillResult, ErrorData> {
        let served = self.serving()?;
        if uri != SKILL_URI {
            return Err(ErrorData::invalid_params(
                format!("unknown skill {uri}"),
                None,
            ));
        }
        let catalog = Served::refresh(served).await;
        Ok(GetSkillResult::new(own_skill(&catalog)?))
    }

    /// `resources/list`: the skill's `SKILL.md`.
    pub fn resources(&self, cursor: Option<&str>) -> Result<ListResourcesResult, ErrorData> {
        let catalog = self.serving()?.current();
        no_cursor(cursor)?;
        Ok(ListResourcesResult::with_all_items(
            catalog
                .resources()
                .into_iter()
                .filter(|resource| resource.uri == SKILL_URI)
                .collect(),
        ))
    }

    /// `resources/read`: one of the skill's own files, with the bytes of the last listing; `-32602`,
    /// as SEP-2640 and the current protocol give an unknown resource, for any other URI.
    pub fn read(&self, uri: &str) -> Result<ReadResourceResult, ErrorData> {
        let catalog = self.serving()?.current();
        own_file(uri)
            .then(|| catalog.read_resource(uri))
            .flatten()
            .ok_or_else(|| ErrorData::invalid_params(format!("unknown resource {uri}"), None))
    }

    /// `resources/directory/read`: the skill's folder (`SKILL.md` and `references`) or its
    /// `references` folder (the references); `-32602` for anything else.
    pub fn directory(
        &self,
        uri: &str,
        cursor: Option<&str>,
    ) -> Result<ReadResourceDirectoryResult, ErrorData> {
        let catalog = self.serving()?.current();
        no_cursor(cursor)?;
        if uri != SKILL_DIR_URI && uri != REFERENCES_URI {
            return Err(ErrorData::invalid_params(
                format!("not a directory: {uri}"),
                None,
            ));
        }
        let listed = catalog.read_resource_directory(uri)?;
        Ok(ReadResourceDirectoryResult::with_all_items(
            listed
                .resources
                .into_iter()
                .filter(|child| {
                    own_file(&child.uri) || (uri == SKILL_DIR_URI && child.uri == REFERENCES_URI)
                })
                .collect(),
        ))
    }

    /// The `-32602` for a request of the skill's methods whose parameters rmcp couldn't read (so
    /// that it passed the request on as one it doesn't know): none at all for `skills/get`, a `uri`
    /// that isn't a string. `None` for any other method, and for every method when the skill isn't
    /// served, whose methods are then ones the server doesn't have (`-32601`).
    pub fn unreadable_params(&self, method: &str, params: Option<&Value>) -> Option<ErrorData> {
        self.served.as_ref()?;
        let why = match (method, params) {
            ("skills/get" | "resources/read" | "resources/directory/read", None) => {
                "the params object is missing".to_owned()
            }
            ("skills/get", Some(params)) => why_unreadable::<GetSkillRequestParams>(params),
            ("resources/read", Some(params)) => why_unreadable::<ReadResourceRequestParams>(params),
            ("resources/directory/read", Some(params)) => {
                why_unreadable::<ReadResourceDirectoryRequestParams>(params)
            }
            _ => return None,
        };
        Some(ErrorData::invalid_params(
            format!("invalid parameters for {method}: {why}"),
            None,
        ))
    }

    /// What is served, or `-32601` (method not found): without the skill the server declares
    /// neither resources nor the skills extension, so their methods are ones it doesn't have.
    fn serving(&self) -> Result<&Arc<Served>, ErrorData> {
        self.served.as_ref().ok_or_else(|| {
            ErrorData::new(
                rmcp::model::ErrorCode::METHOD_NOT_FOUND,
                "this server serves no resources: the qnx-mac skill's folder wasn't found",
                None,
            )
        })
    }
}

impl Served {
    /// The catalog of the last load that served the skill.
    fn current(&self) -> Arc<SkillCatalog> {
        Arc::clone(&self.current.read().unwrap_or_else(PoisonError::into_inner))
    }

    /// Loads the folder again, off the async workers, and returns what to serve: the new load if it
    /// serves the skill, or else the last one that did.
    async fn refresh(served: &Arc<Self>) -> Arc<SkillCatalog> {
        let loader = Arc::clone(served);
        if let Err(error) = tokio::task::spawn_blocking(move || loader.reload()).await {
            tracing::warn!(%error, "the qnx-mac skill couldn't be read again; serving the last copy");
        }
        served.current()
    }

    /// Loads the folder and swaps the new catalog in if it serves the skill; logs a change, and why
    /// a load was dropped once per reason.
    fn reload(&self) {
        let mut dropped = self.loading.lock().unwrap_or_else(PoisonError::into_inner);
        match load(&self.dir) {
            Ok(catalog) => {
                let mut current = self.current.write().unwrap_or_else(PoisonError::into_inner);
                let changed = own_skill(&current).ok() != own_skill(&catalog).ok();
                *current = Arc::new(catalog);
                if dropped.take().is_some() {
                    tracing::info!(
                        "the qnx-mac skill can be served again; serving it as it is now on disk"
                    );
                } else if changed {
                    tracing::info!("the qnx-mac skill changed on disk; serving it as it is now");
                }
            }
            Err(why) => {
                if dropped.as_deref() != Some(why.as_str()) {
                    tracing::warn!(
                        "the qnx-mac skill on disk can't be served now: {why}; serving the last \
                         copy that could be, until it can"
                    );
                    *dropped = Some(why);
                }
            }
        }
    }
}

/// Loads the skills below `dir` and checks that the catalog serves the qnx-mac skill; else why
/// not, from the warnings rmcp gave while loading (which go only into that reason, so that the
/// server logs each reason once) or from what is missing on disk.
fn load(dir: &Path) -> Result<SkillCatalog, String> {
    let warnings = Warnings::default();
    let dispatch = warnings.dispatch();
    let catalog = tracing::dispatcher::with_default(&dispatch, || SkillCatalog::from_dir(dir))
        .map_err(|error| error.to_string())?;
    if catalog.get_skill(SKILL_URI).is_ok() {
        return Ok(catalog);
    }
    let about_the_skill = warnings.about_the_skill();
    if !about_the_skill.is_empty() {
        return Err(about_the_skill.join("; "));
    }
    let skill = dir.join(SKILL_NAME);
    Err(if !skill.is_dir() {
        format!("{} is missing", skill.display())
    } else if !skill.join("SKILL.md").is_file() {
        format!("{} has no SKILL.md", skill.display())
    } else {
        format!("the skills extension can't serve {}", skill.display())
    })
}

/// Why `params` can't be read as a `T`.
fn why_unreadable<T: serde::de::DeserializeOwned>(params: &Value) -> String {
    T::deserialize(params).err().map_or_else(
        || "they couldn't be read".to_owned(),
        |error| error.to_string(),
    )
}

/// `-32602` for a cursor, with the words `tools/list` refuses one with: no list of this server is
/// paginated, so it never issues a cursor.
fn no_cursor(cursor: Option<&str>) -> Result<(), ErrorData> {
    rmcp::handler::server::common::reject_cursor(Some(
        &PaginatedRequestParams::default().with_cursor(cursor.map(str::to_owned)),
    ))
}

/// The qnx-mac skill's entry in `catalog`, its manifest cut to the skill's own files.
fn own_skill(catalog: &SkillCatalog) -> Result<Skill, ErrorData> {
    let mut skill = catalog.get_skill(SKILL_URI)?.skill;
    if let SkillResources::Files(files) = &mut skill.resources {
        files.retain(|file| own_file(&file.uri));
    }
    Ok(skill)
}

/// How many files the skill's manifest lists.
fn file_count(skill: &Skill) -> usize {
    match &skill.resources {
        SkillResources::Files(files) => files.len(),
        _ => 0,
    }
}

/// Whether `uri` is one of the skill's own files, the ones its zip holds: `SKILL.md`, and
/// `references/<name>.md` for a name that doesn't start with a dot.
#[expect(
    clippy::case_sensitive_file_extension_comparisons,
    reason = "the zip takes `.md` exactly (skill-install.pl), and the server serves what it holds"
)]
fn own_file(uri: &str) -> bool {
    let Some(path) = uri.strip_prefix("skill://qnx-mac/") else {
        return false;
    };
    path == "SKILL.md"
        || path.strip_prefix("references/").is_some_and(|name| {
            !name.contains('/')
                && !name.starts_with('.')
                && name.len() > ".md".len()
                && name.ends_with(".md")
        })
}

/// The warnings rmcp gives while it loads a catalog, kept rather than logged.
#[derive(Debug, Clone, Default)]
struct Warnings(Arc<Mutex<Vec<Warning>>>);

/// One warning, by its fields.
#[derive(Debug, Default)]
struct Warning {
    message: String,
    skill: Option<String>,
    path: Option<String>,
    error: Option<String>,
}

impl Warnings {
    /// A dispatcher that keeps the warnings and errors logged under it.
    fn dispatch(&self) -> tracing::Dispatch {
        use tracing_subscriber::layer::SubscriberExt as _;
        use tracing_subscriber::{Layer as _, filter::LevelFilter};
        tracing::Dispatch::new(
            tracing_subscriber::registry().with(self.clone().with_filter(LevelFilter::WARN)),
        )
    }

    /// The warnings about the qnx-mac skill, a file in it, or the folder that holds it, as text.
    fn about_the_skill(&self) -> Vec<String> {
        let prefix = format!("{SKILL_NAME}/");
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .iter()
            .filter(|warning| {
                warning.skill.as_deref() == Some(SKILL_NAME)
                    || warning
                        .path
                        .as_deref()
                        .is_some_and(|path| path == SKILL_NAME || path.starts_with(&prefix))
            })
            .map(|warning| {
                // The reason, without the words that say what rmcp did about it.
                let mut text = warning
                    .message
                    .strip_prefix("skipping skill: ")
                    .unwrap_or(&warning.message)
                    .to_owned();
                if let Some(path) = &warning.path {
                    text.push_str(": ");
                    text.push_str(path);
                }
                if let Some(error) = &warning.error {
                    text.push_str(": ");
                    text.push_str(error);
                }
                text
            })
            .collect()
    }
}

impl<S: tracing::Subscriber> tracing_subscriber::Layer<S> for Warnings {
    fn on_event(
        &self,
        event: &tracing::Event<'_>,
        _context: tracing_subscriber::layer::Context<'_, S>,
    ) {
        let mut warning = Warning::default();
        event.record(&mut warning);
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(warning);
    }
}

impl tracing::field::Visit for Warning {
    fn record_debug(&mut self, field: &tracing::field::Field, value: &dyn std::fmt::Debug) {
        let value = format!("{value:?}");
        match field.name() {
            "message" => self.message = value,
            "skill" => self.skill = Some(value),
            "path" => self.path = Some(value),
            "error" => self.error = Some(value),
            _ => {}
        }
    }

    fn record_str(&mut self, field: &tracing::field::Field, value: &str) {
        // A `&str` field's Debug would quote it.
        self.record_debug(field, &format_args!("{value}"));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The repository's own skill, as the server serves it.
    fn repository_skills() -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../skills")
    }

    #[test]
    fn the_skills_folder_is_two_folders_above_the_cli() {
        let scratch = tempfile::tempdir().unwrap();
        let checkout = std::fs::canonicalize(scratch.path()).unwrap();
        std::fs::create_dir_all(checkout.join("bin")).unwrap();
        std::fs::write(checkout.join("bin/qnx-mac"), "").unwrap();
        assert_eq!(
            skills_dir(&checkout.join("bin/qnx-mac")),
            Some(checkout.join("skills"))
        );
        // A link to the CLI (a PATH directory) leads to the checkout it links to.
        std::fs::create_dir(checkout.join("path")).unwrap();
        std::os::unix::fs::symlink(checkout.join("bin/qnx-mac"), checkout.join("path/qnx-mac"))
            .unwrap();
        assert_eq!(
            skills_dir(&checkout.join("path/qnx-mac")),
            Some(checkout.join("skills"))
        );
        assert_eq!(skills_dir(Path::new("qnx-mac")), None);
    }

    #[test]
    fn an_installation_s_skills_folder_is_in_share() {
        let scratch = tempfile::tempdir().unwrap();
        let prefix = std::fs::canonicalize(scratch.path()).unwrap();
        std::fs::create_dir_all(prefix.join("bin")).unwrap();
        std::fs::write(prefix.join("bin/qnx-mac"), "").unwrap();
        std::fs::create_dir_all(prefix.join("share/qnx-mac/skills/qnx-mac")).unwrap();
        assert_eq!(
            skills_dir(&prefix.join("bin/qnx-mac")),
            Some(prefix.join("share/qnx-mac/skills"))
        );
        // Homebrew's opt link to the version's folder: the skill by the opt path, which outlives
        // the version's folder; a path given whose share/ is another folder: the real path's.
        std::fs::create_dir_all(prefix.join("opt")).unwrap();
        std::os::unix::fs::symlink(&prefix, prefix.join("opt/qnx-mac")).unwrap();
        assert_eq!(
            skills_dir(&prefix.join("opt/qnx-mac/bin/qnx-mac")),
            Some(prefix.join("opt/qnx-mac/share/qnx-mac/skills"))
        );
        let other = prefix.join("other");
        std::fs::create_dir_all(other.join("bin")).unwrap();
        std::fs::create_dir_all(other.join("share/qnx-mac/skills/qnx-mac")).unwrap();
        std::os::unix::fs::symlink(prefix.join("bin/qnx-mac"), other.join("bin/qnx-mac")).unwrap();
        assert_eq!(
            skills_dir(&other.join("bin/qnx-mac")),
            Some(prefix.join("share/qnx-mac/skills"))
        );
        // A checkout's own skills/ wins.
        std::fs::create_dir(prefix.join("skills")).unwrap();
        assert_eq!(
            skills_dir(&prefix.join("bin/qnx-mac")),
            Some(prefix.join("skills"))
        );
    }

    #[test]
    fn the_repository_s_skill_is_served_whole() {
        let skills = Skills::load_dir(&repository_skills());
        let catalog = skills.serving().unwrap().current();
        let skill = own_skill(&catalog).unwrap();
        assert_eq!(skill.frontmatter.name, SKILL_NAME);
        let on_disk = std::fs::read_dir(repository_skills().join("qnx-mac/references"))
            .unwrap()
            .count()
            + 1;
        assert_eq!(file_count(&skill), on_disk);
    }

    #[test]
    fn a_missing_folder_serves_nothing() {
        let scratch = tempfile::tempdir().unwrap();
        assert!(!Skills::load_dir(&scratch.path().join("skills")).served());
        // A skills folder without the qnx-mac skill.
        std::fs::create_dir(scratch.path().join("skills")).unwrap();
        let why = load(&scratch.path().join("skills")).unwrap_err();
        assert!(why.ends_with("qnx-mac is missing"), "{why}");
    }

    #[test]
    fn a_skill_without_frontmatter_serves_nothing() {
        let scratch = tempfile::tempdir().unwrap();
        let skill = scratch.path().join("skills/qnx-mac");
        std::fs::create_dir_all(&skill).unwrap();
        std::fs::write(skill.join("SKILL.md"), "# qnx-mac\n").unwrap();
        let why = load(&scratch.path().join("skills")).unwrap_err();
        // rmcp's own reason, kept rather than logged.
        assert!(why.contains("frontmatter"), "{why}");
    }

    #[test]
    fn only_the_skill_s_own_files_are_its_own() {
        for uri in [
            "skill://qnx-mac/SKILL.md",
            "skill://qnx-mac/references/run.md",
            "skill://qnx-mac/references/a.md",
        ] {
            assert!(own_file(uri), "{uri}");
        }
        for uri in [
            "skill://qnx-mac/SKILL.md~",
            "skill://qnx-mac/%23SKILL.md%23",
            "skill://qnx-mac/notes.md",
            "skill://qnx-mac/references/run.md.swp",
            "skill://qnx-mac/references/run.md~",
            "skill://qnx-mac/references/.run.md",
            "skill://qnx-mac/references/.md",
            "skill://qnx-mac/references/sub/x.md",
            "skill://qnx-mac/references",
            "skill://qnx-mac",
            "skill://other/SKILL.md",
            "skill://qnx-mac-2/SKILL.md",
        ] {
            assert!(!own_file(uri), "{uri}");
        }
    }
}
