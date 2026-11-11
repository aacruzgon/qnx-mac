//! The compiler arguments `qnx_build` accepts (docs/mcp.md, "Build arguments").
//!
//! `qnx-mac build` passes its arguments to Clang, which can load plugins and read or write
//! arbitrary files, so only an allowlist gets through: common options, options whose values are
//! paths (checked against the roots and replaced by their canonical form), and input files inside
//! the roots. Anything else is refused, naming the argument.

use std::path::{Path, PathBuf};

use crate::limits;
use crate::paths::{PathError, Roots, Use};

/// An argument `qnx_build` won't pass on.
#[derive(Debug, thiserror::Error)]
pub enum BuildArgError {
    /// No arguments.
    #[error("no compiler arguments were given")]
    Empty,
    /// Too many.
    #[error("{count} arguments were given; at most {max} are taken")]
    TooMany {
        /// How many.
        count: usize,
        /// The limit.
        max: usize,
    },
    /// One too long.
    #[error("an argument is {bytes} bytes long; at most {max} are taken")]
    TooLong {
        /// Its length.
        bytes: usize,
        /// The limit.
        max: usize,
    },
    /// An option off the allowlist.
    #[error("the option {0} isn't allowed")]
    NotAllowed(String),
    /// An option without its value at the end.
    #[error("the option {0} needs a value after it")]
    MissingValue(String),
    /// A value that isn't one of those allowed.
    #[error("{value:?} isn't allowed as the value of {option}")]
    BadValue {
        /// The option.
        option: String,
        /// The value.
        value: String,
    },
    /// A path that fails the root checks.
    #[error(transparent)]
    Path(#[from] PathError),
}

/// Options without a value.
const FLAGS: &[&str] = &[
    "-c",
    "-S",
    "-E",
    "-M",
    "-MM",
    "-MD",
    "-MMD",
    "-g",
    "-g0",
    "-g1",
    "-g2",
    "-g3",
    "-ggdb",
    "-O0",
    "-O1",
    "-O2",
    "-O3",
    "-Os",
    "-Oz",
    "-Og",
    "-O",
    "-pthread",
    "-shared",
    "-static",
    "-pie",
    "-no-pie",
    "-fPIC",
    "-fpic",
    "-fPIE",
    "-fpie",
    "-w",
    "-v",
    "-pedantic",
    "-pedantic-errors",
    "-ansi",
];

/// `-f` options that load code or read or write files outside the build's own outputs, refused
/// whatever their value.
const REFUSED_F_PREFIXES: &[&str] = &[
    "-fplugin",
    "-fpass-plugin",
    "-fcrash-diagnostics-dir",
    "-fmodules-cache-path",
    "-fmodule-map-file",
    "-fmodule-file",
    "-fprebuilt-module-path",
    "-foptimization-record-file",
    "-fsanitize-blacklist",
    "-fsanitize-ignorelist",
    "-fsanitize-system-ignorelist",
    "-fembed-offload-object",
];

/// `-f` options refused when they are given a value: their values are files to read or write
/// (`-fprofile-instr-use=x.profdata`, `-ftime-trace=out.json`).
const REFUSED_F_WITH_VALUE: &[&str] = &[
    "-fprofile-",
    "-fno-profile-",
    "-fcoverage-",
    "-fxray-",
    "-ftime-trace",
    "-fdepfile-entry",
    "-fbasic-block-sections",
];

/// `-m` options allowed.
const M_OPTIONS: &[&str] = &["-mcpu=", "-mtune=", "-march="];
const M_FLAGS: &[&str] = &["-mno-outline-atomics", "-moutline-atomics"];

/// Languages `-x` takes.
const LANGUAGES: &[&str] = &["c", "c++", "c-header", "c++-header", "none"];

/// Options whose value is a path, and what the path must be.
const PATH_OPTIONS: &[(&str, &str, Use)] = &[
    ("-isystem", "the -isystem directory", Use::MayNotExist),
    ("-iquote", "the -iquote directory", Use::MayNotExist),
    ("-include", "the -include file", Use::ExistingFile),
    ("-I", "the -I directory", Use::MayNotExist),
    ("-L", "the -L directory", Use::MayNotExist),
    ("-MF", "the -MF file", Use::MayNotExist),
    ("-o", "the output", Use::MayNotExist),
];

/// Options whose value is free text.
const TEXT_OPTIONS: &[&str] = &["-D", "-U", "-MT", "-MQ"];

/// The checked arguments, and the output file if there is one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BuildArgs {
    /// The arguments to pass, with paths made canonical.
    pub args: Vec<String>,
    /// The `-o` file, canonical.
    pub output: Option<PathBuf>,
}

/// Checks arguments against the allowlist, with relative paths resolved against `cwd`.
pub fn check(args: &[String], roots: &Roots, cwd: &Path) -> Result<BuildArgs, BuildArgError> {
    if args.is_empty() {
        return Err(BuildArgError::Empty);
    }
    if args.len() > limits::ARGS_MAX {
        return Err(BuildArgError::TooMany {
            count: args.len(),
            max: limits::ARGS_MAX,
        });
    }
    if let Some(long) = args.iter().find(|arg| arg.len() > limits::ARG_MAX_BYTES) {
        return Err(BuildArgError::TooLong {
            bytes: long.len(),
            max: limits::ARG_MAX_BYTES,
        });
    }
    let path = |what: &'static str, value: &str, purpose: Use| -> Result<String, BuildArgError> {
        let checked = roots.check(what, value, Some(cwd), purpose)?;
        Ok(checked.to_string_lossy().into_owned())
    };
    let no_control = |option: &str, value: &str| -> Result<(), BuildArgError> {
        if value.chars().any(char::is_control) {
            Err(BuildArgError::BadValue {
                option: option.to_owned(),
                value: value.to_owned(),
            })
        } else {
            Ok(())
        }
    };
    let mut out = Vec::with_capacity(args.len());
    let mut output = None;
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        no_control("an argument", arg)?;
        // Clang's driver reads this as -l oad, but it is a cc1 option for loading a plugin.
        if arg == "-load" {
            return Err(BuildArgError::NotAllowed(arg.clone()));
        }
        if !arg.starts_with('-') && !arg.starts_with('@') {
            out.push(path("the input file", arg, Use::ExistingFile)?);
            continue;
        }
        if FLAGS.contains(&arg.as_str()) || M_FLAGS.contains(&arg.as_str()) {
            out.push(arg.clone());
            continue;
        }
        // An option with a value, attached (-Iinclude) or as the next argument (-I include).
        let valued = |options: &[&'static str]| {
            options
                .iter()
                .copied()
                .find(|option| arg.starts_with(option))
        };
        if let Some((option, what, purpose)) = PATH_OPTIONS
            .iter()
            .copied()
            .find(|(option, _, _)| arg.starts_with(option))
        {
            let value = take_value(arg, option, &mut iter)?;
            let checked = path(what, &value, purpose)?;
            if option == "-o" {
                output = Some(PathBuf::from(&checked));
            }
            out.push(option.to_owned());
            out.push(checked);
            continue;
        }
        if let Some(option) = valued(TEXT_OPTIONS) {
            let value = take_value(arg, option, &mut iter)?;
            no_control(option, &value)?;
            out.push(format!("{option}{value}"));
            continue;
        }
        if let Some(value) = arg.strip_prefix("-l") {
            let value = if value.is_empty() {
                next_value(arg, &mut iter)?
            } else {
                value.to_owned()
            };
            if value.is_empty()
                || !value
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_+-.".contains(&b))
            {
                return Err(BuildArgError::BadValue {
                    option: "-l".into(),
                    value,
                });
            }
            out.push(format!("-l{value}"));
            continue;
        }
        if let Some(value) = arg.strip_prefix("-x") {
            let value = if value.is_empty() {
                next_value(arg, &mut iter)?
            } else {
                value.to_owned()
            };
            if !LANGUAGES.contains(&value.as_str()) {
                return Err(BuildArgError::BadValue {
                    option: "-x".into(),
                    value,
                });
            }
            out.push("-x".into());
            out.push(value);
            continue;
        }
        if let Some(standard) = arg.strip_prefix("-std=") {
            if standard.is_empty()
                || !standard
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'+')
            {
                return Err(BuildArgError::BadValue {
                    option: "-std".into(),
                    value: standard.to_owned(),
                });
            }
            out.push(arg.clone());
            continue;
        }
        if arg.starts_with("-W") {
            let refused = ["-Wl,", "-Wa,", "-Wp,"]
                .iter()
                .any(|prefix| arg.starts_with(prefix))
                || arg == "-W";
            if refused {
                return Err(BuildArgError::NotAllowed(arg.clone()));
            }
            out.push(arg.clone());
            continue;
        }
        if arg.starts_with("-f") && arg.len() > 2 {
            // A value with a path in it (-fdebug-prefix-map=/a=/b, -fsomething=@file) is refused too:
            // new options that take files keep appearing in Clang.
            let value = arg.split_once('=').map(|(_, value)| value);
            let path_like =
                value.is_some_and(|value| value.contains('/') || value.starts_with('@'));
            let refused = REFUSED_F_PREFIXES
                .iter()
                .any(|prefix| arg.starts_with(prefix))
                || (value.is_some()
                    && REFUSED_F_WITH_VALUE
                        .iter()
                        .any(|prefix| arg.starts_with(prefix)));
            if path_like || refused {
                return Err(BuildArgError::NotAllowed(arg.clone()));
            }
            out.push(arg.clone());
            continue;
        }
        if let Some(option) = M_OPTIONS.iter().find(|option| arg.starts_with(**option)) {
            let value = arg.get(option.len()..).unwrap_or_default();
            if value.is_empty()
                || !value
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-_.+".contains(&b))
            {
                return Err(BuildArgError::BadValue {
                    option: (*option).to_owned(),
                    value: value.to_owned(),
                });
            }
            out.push(arg.clone());
            continue;
        }
        return Err(BuildArgError::NotAllowed(arg.clone()));
    }
    Ok(BuildArgs { args: out, output })
}

/// The value of an option: attached, or the next argument.
fn take_value<'a>(
    arg: &str,
    option: &str,
    iter: &mut impl Iterator<Item = &'a String>,
) -> Result<String, BuildArgError> {
    match arg.get(option.len()..) {
        Some(value) if !value.is_empty() => Ok(value.to_owned()),
        _ => next_value(arg, iter),
    }
}

fn next_value<'a>(
    arg: &str,
    iter: &mut impl Iterator<Item = &'a String>,
) -> Result<String, BuildArgError> {
    iter.next()
        .cloned()
        .ok_or_else(|| BuildArgError::MissingValue(arg.to_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Project {
        _dir: tempfile::TempDir,
        root: PathBuf,
        roots: Roots,
    }

    fn project() -> Project {
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap().join("p");
        std::fs::create_dir_all(root.join("include")).unwrap();
        std::fs::write(root.join("main.cpp"), "").unwrap();
        std::fs::write(root.join("config.h"), "").unwrap();
        let (roots, _) = Roots::new(std::slice::from_ref(&root), &root, None, None);
        Project {
            _dir: dir,
            root,
            roots,
        }
    }

    fn args(text: &[&str]) -> Vec<String> {
        text.iter().map(|s| (*s).to_owned()).collect()
    }

    #[test]
    fn allowed_options_pass_with_paths_made_canonical() {
        let p = project();
        let checked = check(
            &args(&[
                "-g",
                "-O0",
                "-std=c++17",
                "-Wall",
                "-Wno-unused",
                "-fno-exceptions",
                "-fsanitize=address",
                "-DNAME=\"x y\"",
                "-D",
                "OTHER",
                "-Iinclude",
                "-isystem",
                "include",
                "-include",
                "config.h",
                "-lm",
                "-l",
                "c++",
                "-x",
                "c++",
                "-mcpu=cortex-a710",
                "-moutline-atomics",
                "-pthread",
                "-MD",
                "-MF",
                "build/main.d",
                "main.cpp",
                "-o",
                "build/main",
            ]),
            &p.roots,
            &p.root,
        )
        .unwrap();
        let root = p.root.display();
        assert_eq!(checked.output, Some(p.root.join("build/main")));
        let text = checked.args.join(" ");
        assert!(text.contains(&format!("-I {root}/include")), "{text}");
        assert!(
            text.contains(&format!("{root}/main.cpp -o {root}/build/main")),
            "{text}"
        );
        assert!(text.contains("-DNAME=\"x y\" -DOTHER"), "{text}");
        assert!(text.contains("-lm -lc++ -x c++"), "{text}");
    }

    #[test]
    fn options_that_reach_files_or_code_are_refused() {
        let p = project();
        for refused in [
            "@args.txt",
            "-Xclang",
            "-Xlinker",
            "-Wl,-rpath,/x",
            "-Wa,-x",
            "-Wp,-x",
            "-B/tmp",
            "--ld-path=/bin/sh",
            "-fuse-ld=/bin/sh",
            "--config=x.cfg",
            "-specs=x",
            "--sysroot=/",
            "-target",
            "-load",
            "-fplugin=x.so",
            "-fpass-plugin=x.so",
            "-fprofile-instr-generate=/tmp/x",
            "-fcrash-diagnostics-dir=/tmp",
            "-fmodules-cache-path=/tmp",
            "-foptimization-record-file=/tmp/x",
            "-fsanitize-ignorelist=x.txt",
            "-fdebug-prefix-map=/a=/b",
            "-fprofile-instr-use=x.profdata",
            "-ftime-trace=t.json",
            "-isysroot",
            "-mllvm",
            "-W",
            "--",
            "-",
        ] {
            let result = check(&args(&[refused, "main.cpp"]), &p.roots, &p.root);
            assert!(
                matches!(result, Err(BuildArgError::NotAllowed(ref arg)) if arg == refused),
                "{refused}: {result:?}"
            );
        }
    }

    #[test]
    fn values_are_checked() {
        let p = project();
        for (bad, option) in [
            (vec!["-x", "assembler"], "-x"),
            (vec!["-l", "../x"], "-l"),
            (vec!["-std=c++17;rm"], "-std"),
            (vec!["-mcpu=$(x)"], "-mcpu="),
        ] {
            let mut list = bad.clone();
            list.push("main.cpp");
            let result = check(&args(&list), &p.roots, &p.root);
            assert!(
                matches!(result, Err(BuildArgError::BadValue { option: ref o, .. }) if o == option),
                "{bad:?}: {result:?}"
            );
        }
        assert!(matches!(
            check(&args(&["main.cpp", "-o"]), &p.roots, &p.root),
            Err(BuildArgError::MissingValue(_))
        ));
        assert!(matches!(
            check(&args(&["-DX\n-Y"]), &p.roots, &p.root),
            Err(BuildArgError::BadValue { .. })
        ));
    }

    #[test]
    fn paths_must_be_inside_the_roots() {
        let p = project();
        for list in [
            vec!["/etc/hosts"],
            vec!["main.cpp", "-o", "/tmp/out"],
            vec!["-I/usr/include", "main.cpp"],
            vec!["-include", "/etc/hosts", "main.cpp"],
            vec!["missing.cpp"],
        ] {
            let result = check(&args(&list), &p.roots, &p.root);
            assert!(
                matches!(result, Err(BuildArgError::Path(_))),
                "{list:?}: {result:?}"
            );
        }
        // The same shapes inside the root pass.
        assert!(check(&args(&["main.cpp", "-o", "out"]), &p.roots, &p.root).is_ok());
    }

    #[test]
    fn counts_and_lengths() {
        let p = project();
        assert!(matches!(
            check(&[], &p.roots, &p.root),
            Err(BuildArgError::Empty)
        ));
        let many = vec!["-g".to_owned(); limits::ARGS_MAX + 1];
        assert!(matches!(
            check(&many, &p.roots, &p.root),
            Err(BuildArgError::TooMany { .. })
        ));
        let long = vec![format!("-D{}", "x".repeat(limits::ARG_MAX_BYTES))];
        assert!(matches!(
            check(&long, &p.roots, &p.root),
            Err(BuildArgError::TooLong { .. })
        ));
    }
}
