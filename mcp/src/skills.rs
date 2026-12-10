//! The Agent Skill the server serves over MCP (SEP-2640, the `io.modelcontextprotocol/skills`
//! extension): `skills/qnx-mac` of the qnx-mac checkout the server belongs to, as
//! `skill://qnx-mac/SKILL.md` and its references, through rmcp's [`SkillCatalog`].
//!
//! The server finds the folder from `--qnx-mac`, which is always `<checkout>/bin/qnx-mac`
//! (`qnx-mac mcp serve` passes its own path, and every client entry that `install` writes runs it),
//! so a server started from any client, or from the binary in `mcp/target`, serves the skill of the
//! checkout whose CLI it runs. Without the folder, or with a skill the catalog won't serve (a
//! symbolic link inside it, a `SKILL.md` without frontmatter), the server says so in its log and
//! declares neither resources nor the extension: the tools work as before.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use rmcp::ErrorData;
use rmcp::handler::server::skill_catalog::SkillCatalog;
use rmcp::model::{
    GetSkillResult, ListResourcesResult, ListSkillsResult, ReadResourceDirectoryResult,
    ReadResourceResult,
};

/// The skill's name, its folder's name under `skills/`.
pub const SKILL_NAME: &str = "qnx-mac";

/// The URI of the skill's `SKILL.md`.
pub const SKILL_URI: &str = "skill://qnx-mac/SKILL.md";

/// The skills the server serves: the catalog of the checkout's `skills/` folder, when it holds the
/// qnx-mac skill.
#[derive(Debug, Clone, Default)]
pub struct Skills {
    catalog: Option<Arc<SkillCatalog>>,
}

/// The `skills/` folder of the checkout `qnx_mac` belongs to: `<checkout>/skills` for
/// `<checkout>/bin/qnx-mac`, by the real path of `qnx_mac` when it has one.
pub fn skills_dir(qnx_mac: &Path) -> Option<PathBuf> {
    let real = std::fs::canonicalize(qnx_mac).unwrap_or_else(|_| qnx_mac.to_path_buf());
    Some(real.parent()?.parent()?.join("skills"))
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

    /// Loads the skills below `dir`, a checkout's `skills/` folder.
    pub fn load_dir(dir: &Path) -> Self {
        let skill = dir.join(SKILL_NAME);
        let catalog = match SkillCatalog::from_dir(dir) {
            Ok(catalog) => catalog,
            Err(error) => {
                tracing::warn!(
                    "the qnx-mac skill isn't served: {error}; the tools work without it"
                );
                return Self::none();
            }
        };
        let Ok(found) = catalog.get_skill(SKILL_URI) else {
            tracing::warn!(
                folder = %skill.display(),
                "the qnx-mac skill isn't served: its folder is missing, or holds what the skills \
                 extension can't serve (a symbolic link, a SKILL.md without frontmatter: the \
                 lines above say which); the tools work without it"
            );
            return Self::none();
        };
        let files = match &found.skill.resources {
            rmcp::model::SkillResources::Files(files) => files.len(),
            _ => 0,
        };
        tracing::info!(
            skill = SKILL_URI,
            folder = %skill.display(),
            files,
            "serving the qnx-mac skill (MCP skills extension)"
        );
        Self {
            catalog: Some(Arc::new(catalog)),
        }
    }

    /// Whether the qnx-mac skill is served, and so resources and the skills extension declared.
    pub fn served(&self) -> bool {
        self.catalog.is_some()
    }

    /// Reads the folder again, so that `skills/list` and `skills/get` describe the files as they
    /// are now (an edit or a `git pull` while the client runs); until the next listing,
    /// `resources/read` serves the bytes of the last one, which match its digests. A folder that
    /// can no longer be read leaves the last listing in place.
    async fn refresh(catalog: &Arc<SkillCatalog>) {
        let catalog = Arc::clone(catalog);
        match tokio::task::spawn_blocking(move || catalog.reload()).await {
            Ok(Ok(changed)) => {
                if changed {
                    tracing::info!("the qnx-mac skill changed on disk; serving it as it is now");
                }
            }
            Ok(Err(error)) => {
                tracing::warn!(
                    "the skill couldn't be read again, so the last copy is served: {error}"
                );
            }
            Err(error) => {
                tracing::warn!(%error, "the skill couldn't be read again, so the last copy is served");
            }
        }
    }

    /// `skills/list`: every skill, as it is on disk now.
    pub async fn list(&self) -> Result<ListSkillsResult, ErrorData> {
        let catalog = self.catalog()?;
        Self::refresh(catalog).await;
        Ok(catalog.list_skills())
    }

    /// `skills/get`: one skill by its `SKILL.md` URI, as it is on disk now; `-32602` for any other.
    pub async fn get(&self, uri: &str) -> Result<GetSkillResult, ErrorData> {
        let catalog = self.catalog()?;
        Self::refresh(catalog).await;
        catalog.get_skill(uri)
    }

    /// `resources/list`: each skill's `SKILL.md`.
    pub fn resources(&self) -> Result<ListResourcesResult, ErrorData> {
        Ok(ListResourcesResult::with_all_items(
            self.catalog()?.resources(),
        ))
    }

    /// `resources/read`: a file of a skill; `-32602`, as SEP-2640 and the current protocol give an unknown resource, for any other URI.
    pub fn read(&self, uri: &str) -> Result<ReadResourceResult, ErrorData> {
        self.catalog()?
            .read_resource(uri)
            .ok_or_else(|| ErrorData::invalid_params(format!("unknown resource {uri}"), None))
    }

    /// `resources/directory/read`: the children of a skill's folder; `-32602` for anything else.
    pub fn directory(&self, uri: &str) -> Result<ReadResourceDirectoryResult, ErrorData> {
        self.catalog()?.read_resource_directory(uri)
    }

    /// The catalog, or `-32601` (method not found): without the skill the server declares neither
    /// resources nor the skills extension, so their methods are ones it doesn't have.
    fn catalog(&self) -> Result<&Arc<SkillCatalog>, ErrorData> {
        self.catalog.as_ref().ok_or_else(|| {
            ErrorData::new(
                rmcp::model::ErrorCode::METHOD_NOT_FOUND,
                "this server serves no resources: the qnx-mac skill's folder wasn't found",
                None,
            )
        })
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
    fn the_repository_s_skill_is_served_whole() {
        let skills = Skills::load_dir(&repository_skills());
        assert!(skills.served());
        let catalog = skills.catalog.as_ref().unwrap();
        let skill = catalog.get_skill(SKILL_URI).unwrap().skill;
        assert_eq!(skill.frontmatter.name, SKILL_NAME);
        let rmcp::model::SkillResources::Files(files) = &skill.resources else {
            panic!("the skill's files aren't listed");
        };
        let on_disk = std::fs::read_dir(repository_skills().join("qnx-mac/references"))
            .unwrap()
            .count()
            + 1;
        assert_eq!(files.len(), on_disk);
    }

    #[test]
    fn a_missing_folder_serves_nothing() {
        let scratch = tempfile::tempdir().unwrap();
        assert!(!Skills::load_dir(&scratch.path().join("skills")).served());
        // A skills folder without the qnx-mac skill.
        std::fs::create_dir(scratch.path().join("skills")).unwrap();
        assert!(!Skills::load_dir(&scratch.path().join("skills")).served());
    }

    #[test]
    fn a_skill_without_frontmatter_serves_nothing() {
        let scratch = tempfile::tempdir().unwrap();
        let skill = scratch.path().join("skills/qnx-mac");
        std::fs::create_dir_all(&skill).unwrap();
        std::fs::write(skill.join("SKILL.md"), "# qnx-mac\n").unwrap();
        assert!(!Skills::load_dir(&scratch.path().join("skills")).served());
    }
}
