//! Which paths the tools may use (docs/mcp.md, "Paths").
//!
//! Every path from the client (a program, `files`, a core file, build inputs and outputs, a working
//! directory) is checked here: it has no control characters, is resolved against a base, made
//! canonical (`..` and symbolic links resolved), and must be inside one of the server's roots, but
//! not in the home directory's own dot-directories or `~/Library`, nor in a dot-directory inside
//! the root. `files` are copied into the VM, where a program can print them back, so an unchecked
//! path would let a model read any of the user's files through QNX.

use std::path::{Component, Path, PathBuf};

/// A path the server won't use.
#[derive(Debug, thiserror::Error)]
pub enum PathError {
    /// A control character or NUL in it.
    #[error("{what} contains a control character")]
    ControlCharacter {
        /// What the path is for.
        what: &'static str,
    },
    /// The server has no roots.
    #[error("the server has no root directories")]
    NoRoots,
    /// It doesn't exist (or a directory on the way doesn't).
    #[error("{what} {path} doesn't exist")]
    NotFound {
        /// What the path is for.
        what: &'static str,
        /// The path as resolved.
        path: PathBuf,
    },
    /// It is outside every root.
    #[error("{what} {path} is outside the server's root directories")]
    Outside {
        /// What the path is for.
        what: &'static str,
        /// The canonical path.
        path: PathBuf,
    },
    /// It is in a protected directory.
    #[error("{what} {path} is in {protected}, which the server never reads")]
    Protected {
        /// What the path is for.
        what: &'static str,
        /// The canonical path.
        path: PathBuf,
        /// The protected directory.
        protected: PathBuf,
    },
    /// A path to create that goes up with `..` or names a dot-directory past what exists.
    #[error("{what} {path} can't be created: it uses .. or a name starting with a dot")]
    BadNewPath {
        /// What the path is for.
        what: &'static str,
        /// The path as given.
        path: PathBuf,
    },
    /// It isn't the kind of file expected.
    #[error("{what} {path} is not a {expected}")]
    WrongKind {
        /// What the path is for.
        what: &'static str,
        /// The canonical path.
        path: PathBuf,
        /// "file" or "directory".
        expected: &'static str,
    },
}

/// A root given to the server that it can't use.
#[derive(Debug, thiserror::Error)]
#[error("the root {path} can't be used: {source}")]
pub struct RootProblem {
    /// The root as given.
    pub path: PathBuf,
    /// Why.
    #[source]
    pub source: std::io::Error,
}

/// The server's root directories, canonical.
#[derive(Debug, Clone, Default)]
pub struct Roots {
    dirs: Vec<PathBuf>,
    home: Option<PathBuf>,
    sysroot: Option<PathBuf>,
}

/// What a path will be used for, which decides whether it must exist.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Use {
    /// A file that must exist.
    ExistingFile,
    /// A directory that must exist.
    ExistingDirectory,
    /// A file or directory that may not exist yet (an output, an include directory).
    MayNotExist,
}

impl Roots {
    /// The roots from `--root` options, or the working directory if there are none, unless it is
    /// `/` or the home directory. Roots that don't exist are reported and left out.
    pub fn new(
        given: &[PathBuf],
        cwd: &Path,
        home: Option<&Path>,
        sysroot: Option<&Path>,
    ) -> (Self, Vec<RootProblem>) {
        let home = home.and_then(|home| std::fs::canonicalize(home).ok());
        let mut problems = Vec::new();
        let mut roots = Vec::new();
        let candidates: Vec<PathBuf> = if given.is_empty() {
            let cwd = std::fs::canonicalize(cwd).unwrap_or_else(|_| cwd.to_owned());
            if cwd == Path::new("/") || Some(&cwd) == home.as_ref() {
                Vec::new()
            } else {
                vec![cwd]
            }
        } else {
            given
                .iter()
                .map(|root| {
                    if root.is_absolute() {
                        root.clone()
                    } else {
                        cwd.join(root)
                    }
                })
                .collect()
        };
        for root in candidates {
            match std::fs::canonicalize(&root) {
                Ok(canonical) if canonical.is_dir() => {
                    if !roots.contains(&canonical) {
                        roots.push(canonical);
                    }
                }
                Ok(_) => problems.push(RootProblem {
                    path: root,
                    source: std::io::Error::other("not a directory"),
                }),
                Err(source) => problems.push(RootProblem { path: root, source }),
            }
        }
        let sysroot = sysroot.and_then(|sysroot| std::fs::canonicalize(sysroot).ok());
        (
            Self {
                dirs: roots,
                home,
                sysroot,
            },
            problems,
        )
    }

    /// The roots.
    pub fn list(&self) -> &[PathBuf] {
        &self.dirs
    }

    /// The first root, against which relative paths are resolved.
    pub fn first(&self) -> Option<&Path> {
        self.dirs.first().map(PathBuf::as_path)
    }

    /// Checks a path from the client and returns it canonical. A relative path is resolved against
    /// `base`, or the first root.
    pub fn check(
        &self,
        what: &'static str,
        path: &str,
        base: Option<&Path>,
        purpose: Use,
    ) -> Result<PathBuf, PathError> {
        if path.chars().any(char::is_control) {
            return Err(PathError::ControlCharacter { what });
        }
        let base = base.or_else(|| self.first()).ok_or(PathError::NoRoots)?;
        let given = Path::new(path);
        let joined = if given.is_absolute() {
            given.to_owned()
        } else {
            base.join(given)
        };
        let canonical = match std::fs::canonicalize(&joined) {
            Ok(canonical) => canonical,
            Err(_) if purpose == Use::MayNotExist => Self::canonical_new(what, &joined)?,
            Err(_) => return Err(PathError::NotFound { what, path: joined }),
        };
        self.allowed(what, &canonical)?;
        match purpose {
            Use::ExistingFile if !canonical.is_file() => Err(PathError::WrongKind {
                what,
                path: canonical,
                expected: "file",
            }),
            Use::ExistingDirectory if !canonical.is_dir() => Err(PathError::WrongKind {
                what,
                path: canonical,
                expected: "directory",
            }),
            _ => Ok(canonical),
        }
    }

    /// A path that doesn't exist yet: its nearest existing ancestor made canonical, then the rest,
    /// which may not go up or name a dot-directory.
    fn canonical_new(what: &'static str, path: &Path) -> Result<PathBuf, PathError> {
        let mut existing = path.to_owned();
        let mut rest = Vec::new();
        loop {
            if let Ok(canonical) = std::fs::canonicalize(&existing) {
                let mut result = canonical;
                for name in rest.iter().rev() {
                    result.push(name);
                }
                return Ok(result);
            }
            match existing.components().next_back() {
                Some(Component::Normal(name)) if !name.to_string_lossy().starts_with('.') => {
                    rest.push(name.to_owned());
                }
                Some(Component::Normal(_) | Component::ParentDir | Component::CurDir) => {
                    return Err(PathError::BadNewPath {
                        what,
                        path: path.to_owned(),
                    });
                }
                Some(Component::RootDir | Component::Prefix(_)) | None => {
                    return Err(PathError::NotFound {
                        what,
                        path: path.to_owned(),
                    });
                }
            }
            if !existing.pop() {
                return Err(PathError::NotFound {
                    what,
                    path: path.to_owned(),
                });
            }
        }
    }

    /// Whether a canonical path may be used.
    fn allowed(&self, what: &'static str, canonical: &Path) -> Result<(), PathError> {
        if self.dirs.is_empty() {
            return Err(PathError::NoRoots);
        }
        if let Some(protected) = self.protected_home_dir(canonical) {
            return Err(PathError::Protected {
                what,
                path: canonical.to_owned(),
                protected,
            });
        }
        let root = self
            .dirs
            .iter()
            .filter(|root| canonical.starts_with(root))
            .max_by_key(|root| root.components().count())
            .ok_or_else(|| PathError::Outside {
                what,
                path: canonical.to_owned(),
            })?;
        // Inside the root, no dot-directory (.git, .ssh in a project); the root itself may sit in one.
        let mut inside = root.clone();
        for component in canonical
            .strip_prefix(root)
            .unwrap_or(canonical)
            .components()
        {
            inside.push(component);
            if component.as_os_str().to_string_lossy().starts_with('.') {
                return Err(PathError::Protected {
                    what,
                    path: canonical.to_owned(),
                    protected: inside,
                });
            }
        }
        Ok(())
    }

    /// The home directory's dot-directory or `~/Library` a path is in, if any.
    fn protected_home_dir(&self, canonical: &Path) -> Option<PathBuf> {
        let home = self.home.as_ref()?;
        let first = canonical.strip_prefix(home).ok()?.components().next()?;
        let name = first.as_os_str().to_string_lossy();
        (name.starts_with('.') || name == "Library").then(|| home.join(first))
    }

    /// Whether the server may show lines of this source file: inside a root by the same rules, or
    /// in the target files.
    pub fn may_read_source(&self, path: &Path) -> Option<PathBuf> {
        let canonical = std::fs::canonicalize(path).ok()?;
        if self.allowed("the source file", &canonical).is_ok()
            || self
                .sysroot
                .as_ref()
                .is_some_and(|sysroot| canonical.starts_with(sysroot))
        {
            Some(canonical)
        } else {
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Tree {
        _dir: tempfile::TempDir,
        home: PathBuf,
        project: PathBuf,
    }

    fn tree() -> Tree {
        let dir = tempfile::tempdir().unwrap();
        let home = std::fs::canonicalize(dir.path()).unwrap().join("home");
        let project = home.join("project");
        for sub in ["src", ".git", "build"] {
            std::fs::create_dir_all(project.join(sub)).unwrap();
        }
        std::fs::create_dir_all(home.join(".ssh")).unwrap();
        std::fs::create_dir_all(home.join("Library/Keychains")).unwrap();
        std::fs::create_dir_all(home.join(".claude/worktrees/wt/src")).unwrap();
        std::fs::write(project.join("src/main.c"), "int main;").unwrap();
        std::fs::write(project.join(".git/config"), "").unwrap();
        std::fs::write(home.join(".ssh/id_ed25519"), "secret").unwrap();
        std::fs::write(home.join("notes.txt"), "").unwrap();
        std::fs::write(home.join(".claude/worktrees/wt/src/a.c"), "").unwrap();
        std::os::unix::fs::symlink(home.join(".ssh/id_ed25519"), project.join("src/key")).unwrap();
        std::os::unix::fs::symlink(project.join("src/main.c"), project.join("link.c")).unwrap();
        Tree {
            _dir: dir,
            home,
            project,
        }
    }

    fn roots(tree: &Tree, given: &[&Path]) -> Roots {
        let given: Vec<PathBuf> = given.iter().map(|p| p.to_path_buf()).collect();
        let (roots, problems) = Roots::new(&given, &tree.project, Some(&tree.home), None);
        assert!(problems.is_empty(), "{problems:?}");
        roots
    }

    #[test]
    fn inside_a_root_is_accepted_and_outside_refused() {
        let tree = tree();
        let roots = roots(&tree, &[&tree.project]);
        assert_eq!(
            roots
                .check("the program", "src/main.c", None, Use::ExistingFile)
                .unwrap(),
            tree.project.join("src/main.c")
        );
        let absolute = tree.project.join("src/main.c");
        assert!(
            roots
                .check(
                    "the program",
                    absolute.to_str().unwrap(),
                    None,
                    Use::ExistingFile
                )
                .is_ok()
        );
        let outside = tree.home.join("notes.txt");
        assert!(matches!(
            roots.check(
                "the program",
                outside.to_str().unwrap(),
                None,
                Use::ExistingFile
            ),
            Err(PathError::Outside { .. })
        ));
        assert!(matches!(
            roots.check("the program", "/etc/hosts", None, Use::ExistingFile),
            Err(PathError::Outside { .. })
        ));
    }

    #[test]
    fn dot_dot_and_symbolic_links_are_resolved_first() {
        let tree = tree();
        let roots = roots(&tree, &[&tree.project]);
        assert!(matches!(
            roots.check("a file", "../notes.txt", None, Use::ExistingFile),
            Err(PathError::Outside { .. })
        ));
        assert!(
            roots
                .check("a file", "src/../src/main.c", None, Use::ExistingFile)
                .is_ok()
        );
        // A link inside the root to a file outside it is judged by where it leads.
        assert!(matches!(
            roots.check("a file", "src/key", None, Use::ExistingFile),
            Err(PathError::Protected { .. })
        ));
        assert_eq!(
            roots
                .check("a file", "link.c", None, Use::ExistingFile)
                .unwrap(),
            tree.project.join("src/main.c")
        );
    }

    #[test]
    fn dot_directories_and_library_are_protected() {
        let tree = tree();
        let roots = roots(&tree, &[&tree.project, &tree.home]);
        assert!(matches!(
            roots.check("a file", ".git/config", None, Use::ExistingFile),
            Err(PathError::Protected { .. })
        ));
        let key = tree.home.join(".ssh/id_ed25519");
        let Err(PathError::Protected { protected, .. }) =
            roots.check("a file", key.to_str().unwrap(), None, Use::ExistingFile)
        else {
            panic!("the key was accepted");
        };
        assert_eq!(protected, tree.home.join(".ssh"));
        let keychains = tree.home.join("Library/Keychains");
        assert!(matches!(
            roots.check(
                "a dir",
                keychains.to_str().unwrap(),
                None,
                Use::ExistingDirectory
            ),
            Err(PathError::Protected { .. })
        ));
        // With home as a root, its ordinary files are fine.
        let notes = tree.home.join("notes.txt");
        assert!(
            roots
                .check("a file", notes.to_str().unwrap(), None, Use::ExistingFile)
                .is_ok()
        );
    }

    #[test]
    fn a_root_may_itself_sit_in_a_dot_directory() {
        let tree = tree();
        let worktree = tree.home.join(".claude/worktrees/wt");
        let roots = roots(&tree, &[&worktree]);
        // The home rule protects ~/.claude itself, so such a root needs no home rule exemption to be
        // listed, but its files are refused by the home rule: the root is in a home dot-directory.
        assert!(
            roots
                .check("a file", "src/a.c", None, Use::ExistingFile)
                .is_err()
        );
        // Inside a project, a worktree in .claude/worktrees is fine.
        let nested = tree.project.join(".claude/worktrees/wt2");
        std::fs::create_dir_all(nested.join("src")).unwrap();
        std::fs::write(nested.join("src/b.c"), "").unwrap();
        let roots = self::roots(&tree, &[&nested]);
        assert!(
            roots
                .check("a file", "src/b.c", None, Use::ExistingFile)
                .is_ok()
        );
    }

    #[test]
    fn outputs_may_not_exist_yet() {
        let tree = tree();
        let roots = roots(&tree, &[&tree.project]);
        assert_eq!(
            roots
                .check("the output", "build/new/prog", None, Use::MayNotExist)
                .unwrap(),
            tree.project.join("build/new/prog")
        );
        assert!(matches!(
            roots.check("the output", "build/.hidden/prog", None, Use::MayNotExist),
            Err(PathError::BadNewPath { .. })
        ));
        assert!(matches!(
            roots.check(
                "the output",
                "build/x/../../../notes",
                None,
                Use::MayNotExist
            ),
            Err(PathError::BadNewPath { .. })
        ));
        assert!(matches!(
            roots.check("the program", "build/missing", None, Use::ExistingFile),
            Err(PathError::NotFound { .. })
        ));
    }

    #[test]
    fn control_characters_and_kinds() {
        let tree = tree();
        let roots = roots(&tree, &[&tree.project]);
        assert!(matches!(
            roots.check("a file", "src/main.c\n", None, Use::ExistingFile),
            Err(PathError::ControlCharacter { .. })
        ));
        assert!(matches!(
            roots.check("a file", "src", None, Use::ExistingFile),
            Err(PathError::WrongKind { .. })
        ));
        assert!(matches!(
            roots.check("a dir", "src/main.c", None, Use::ExistingDirectory),
            Err(PathError::WrongKind { .. })
        ));
        assert!(
            roots
                .check(
                    "a file",
                    "main.c",
                    Some(&tree.project.join("src")),
                    Use::ExistingFile
                )
                .is_ok()
        );
    }

    #[test]
    fn the_default_root_is_the_working_directory_unless_it_is_home_or_slash() {
        let tree = tree();
        let (roots, _) = Roots::new(&[], &tree.project, Some(&tree.home), None);
        assert_eq!(roots.list(), std::slice::from_ref(&tree.project));
        let (roots, _) = Roots::new(&[], &tree.home, Some(&tree.home), None);
        assert_eq!(roots.list().len(), 0);
        assert!(matches!(
            roots.check("a file", "notes.txt", Some(&tree.home), Use::ExistingFile),
            Err(PathError::NoRoots)
        ));
        let (roots, _) = Roots::new(&[], Path::new("/"), Some(&tree.home), None);
        assert_eq!(roots.list().len(), 0);
        let (_, problems) = Roots::new(
            &[tree.home.join("missing")],
            &tree.project,
            Some(&tree.home),
            None,
        );
        assert_eq!(problems.len(), 1);
    }

    #[test]
    fn sources_may_come_from_the_target_files() {
        let tree = tree();
        let sysroot = tree.home.join(".qnx-mac/qnx800");
        std::fs::create_dir_all(sysroot.join("usr/include")).unwrap();
        std::fs::write(sysroot.join("usr/include/stdio.h"), "").unwrap();
        let (roots, _) = Roots::new(
            std::slice::from_ref(&tree.project),
            &tree.project,
            Some(&tree.home),
            Some(&sysroot),
        );
        assert!(
            roots
                .may_read_source(&sysroot.join("usr/include/stdio.h"))
                .is_some()
        );
        assert!(
            roots
                .may_read_source(&tree.project.join("src/main.c"))
                .is_some()
        );
        assert!(
            roots
                .may_read_source(&tree.home.join(".ssh/id_ed25519"))
                .is_none()
        );
    }
}
