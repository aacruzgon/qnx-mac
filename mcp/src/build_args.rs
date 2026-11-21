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
    "-w",
    "-v",
    "-pedantic",
    "-pedantic-errors",
    "-ansi",
];

/// `-f` flags taken as `-f<name>` and as `-fno-<name>`: those C and C++ code for QNX commonly
/// uses. None of them names a file. Every other `-f` option is refused: Clang keeps adding ones
/// that read or write files (`-fsanitize-coverage-allowlist=`, `-fstack-usage`,
/// `-fsave-optimization-record`), and a refused list can't keep up.
const F_FLAGS: &[&str] = &[
    // Language and runtime.
    "exceptions",
    "cxx-exceptions",
    "rtti",
    "unwind-tables",
    "asynchronous-unwind-tables",
    "threadsafe-statics",
    "use-cxa-atexit",
    "elide-constructors",
    "sized-deallocation",
    "aligned-allocation",
    "char8_t",
    "operator-names",
    "signed-char",
    "unsigned-char",
    "short-enums",
    "dollars-in-identifiers",
    "common",
    "builtin",
    "freestanding",
    // Hardening and code generation.
    "stack-protector",
    "stack-protector-strong",
    "stack-protector-all",
    "stack-clash-protection",
    "omit-frame-pointer",
    "function-sections",
    "data-sections",
    "pic",
    "PIC",
    "pie",
    "PIE",
    "plt",
    "semantic-interposition",
    "visibility-inlines-hidden",
    "lto",
    "verbose-asm",
    // Optimisation and its assumptions.
    "strict-aliasing",
    "strict-overflow",
    "strict-enums",
    "wrapv",
    "trapv",
    "inline",
    "inline-functions",
    "delete-null-pointer-checks",
    "merge-all-constants",
    "zero-initialized-in-bss",
    "jump-tables",
    "vectorize",
    "slp-vectorize",
    "unroll-loops",
    "math-errno",
    "fast-math",
    "finite-math-only",
    "unsafe-math-optimizations",
    "associative-math",
    "reciprocal-math",
    "signed-zeros",
    "trapping-math",
    "honor-nans",
    "honor-infinities",
    // Sanitizer and debug information settings: UBSan's trap, recover and merge settings bare, as
    // qnx-clang takes them (-fsanitize-trap is -fsanitize-trap=all).
    "sanitize-address-use-after-scope",
    "sanitize-minimal-runtime",
    "sanitize-trap",
    "sanitize-recover",
    "sanitize-merge",
    "standalone-debug",
    "limit-debug-info",
    // Source-based code coverage (qnx-mac run --coverage). The forms that name a file
    // (-fprofile-instr-generate=<file>) are refused.
    "profile-instr-generate",
    "coverage-mapping",
    "profile-continuous",
    "eliminate-unused-debug-types",
    // Diagnostics and checking only.
    "syntax-only",
    "color-diagnostics",
    "diagnostics-show-option",
    "caret-diagnostics",
    "show-column",
    "show-source-location",
];

/// What the value of a `-f<option>=<value>` must be.
#[derive(Debug, Clone, Copy)]
enum FValue {
    /// One of these words.
    OneOf(&'static [&'static str]),
    /// A whole number of at most nine digits.
    Number,
    /// A comma-separated list of [`SANITIZERS`]; `all` too when the flag is true.
    Sanitizers(bool),
}

/// `-f` options with a value, each with the values it takes.
const F_VALUED: &[(&str, FValue)] = &[
    (
        "-fvisibility",
        FValue::OneOf(&["default", "hidden", "protected", "internal"]),
    ),
    (
        "-fdiagnostics-color",
        FValue::OneOf(&["always", "never", "auto"]),
    ),
    ("-flto", FValue::OneOf(&["thin", "full"])),
    (
        "-ffp-contract",
        FValue::OneOf(&["fast", "on", "off", "fast-honor-pragmas"]),
    ),
    (
        "-ftrivial-auto-var-init",
        FValue::OneOf(&["uninitialized", "zero", "pattern"]),
    ),
    ("-finput-charset", FValue::OneOf(&["UTF-8", "utf-8"])),
    ("-fexec-charset", FValue::OneOf(&["UTF-8", "utf-8"])),
    ("-fpack-struct", FValue::Number),
    ("-fmessage-length", FValue::Number),
    ("-ferror-limit", FValue::Number),
    ("-ftabstop", FValue::Number),
    ("-ftemplate-depth", FValue::Number),
    ("-ftemplate-backtrace-limit", FValue::Number),
    ("-fmacro-backtrace-limit", FValue::Number),
    ("-fconstexpr-depth", FValue::Number),
    ("-fconstexpr-steps", FValue::Number),
    ("-fbracket-depth", FValue::Number),
    (
        "-fprofile-update",
        FValue::OneOf(&["atomic", "prefer-atomic", "single"]),
    ),
    ("-fsanitize", FValue::Sanitizers(false)),
    ("-fno-sanitize", FValue::Sanitizers(true)),
    ("-fsanitize-recover", FValue::Sanitizers(true)),
    ("-fno-sanitize-recover", FValue::Sanitizers(true)),
    ("-fsanitize-trap", FValue::Sanitizers(true)),
    ("-fno-sanitize-trap", FValue::Sanitizers(true)),
];

/// The sanitizers and `UBSan` checks `-fsanitize=` and its relatives take.
const SANITIZERS: &[&str] = &[
    "address",
    "hwaddress",
    "thread",
    "memory",
    "leak",
    "undefined",
    "safe-stack",
    "shadow-call-stack",
    "pointer-compare",
    "pointer-subtract",
    "integer",
    "nullability",
    "implicit-conversion",
    "implicit-integer-truncation",
    "implicit-integer-sign-change",
    "implicit-signed-integer-truncation",
    "implicit-unsigned-integer-truncation",
    "alignment",
    "array-bounds",
    "bool",
    "bounds",
    "builtin",
    "enum",
    "float-cast-overflow",
    "float-divide-by-zero",
    "function",
    "integer-divide-by-zero",
    "local-bounds",
    "nonnull-attribute",
    "null",
    "nullability-arg",
    "nullability-assign",
    "nullability-return",
    "object-size",
    "pointer-overflow",
    "return",
    "returns-nonnull-attribute",
    "shift",
    "shift-base",
    "shift-exponent",
    "signed-integer-overflow",
    "unreachable",
    "unsigned-integer-overflow",
    "unsigned-shift-base",
    "vla-bound",
    "vptr",
];

/// Checks a `-f` option against [`F_FLAGS`] and [`F_VALUED`].
fn check_f(arg: &str) -> Result<(), BuildArgError> {
    if let Some((option, value)) = arg.split_once('=') {
        let Some((_, kind)) = F_VALUED.iter().find(|(name, _)| *name == option) else {
            return Err(BuildArgError::NotAllowed(arg.to_owned()));
        };
        let allowed = match *kind {
            FValue::OneOf(words) => words.contains(&value),
            FValue::Number => {
                !value.is_empty() && value.len() <= 9 && value.bytes().all(|b| b.is_ascii_digit())
            }
            FValue::Sanitizers(all) => value
                .split(',')
                .all(|name| SANITIZERS.contains(&name) || (all && name == "all")),
        };
        return if allowed {
            Ok(())
        } else {
            Err(BuildArgError::BadValue {
                option: option.to_owned(),
                value: value.to_owned(),
            })
        };
    }
    // -fno-builtin-memcpy and the like: one builtin function left alone.
    if let Some(function) = arg.strip_prefix("-fno-builtin-")
        && !function.is_empty()
        && function
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_')
    {
        return Ok(());
    }
    let name = arg
        .strip_prefix("-fno-")
        .or_else(|| arg.strip_prefix("-f"))
        .unwrap_or(arg);
    if F_FLAGS.contains(&name) {
        Ok(())
    } else {
        Err(BuildArgError::NotAllowed(arg.to_owned()))
    }
}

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
        if arg.starts_with("-f") {
            check_f(arg)?;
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
    fn source_based_coverage_s_flags_pass_and_its_file_naming_forms_are_refused() {
        let p = project();
        let coverage = [
            "-fprofile-instr-generate",
            "-fcoverage-mapping",
            "-fprofile-update=atomic",
            "-fprofile-continuous",
            "-fno-profile-instr-generate",
        ];
        let mut given = args(&coverage);
        given.push("main.cpp".to_owned());
        let checked = check(&given, &p.roots, &p.root).unwrap();
        assert_eq!(&checked.args[..coverage.len()], coverage);
        for refused in [
            "-fprofile-update=whatever",
            "-fprofile-instr-generate=x.profraw",
            "--coverage",
        ] {
            assert!(
                check(&args(&[refused, "main.cpp"]), &p.roots, &p.root).is_err(),
                "{refused}"
            );
        }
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

    /// The options an audit used to read files outside the roots through Clang's diagnostics
    /// (a symlink `k` to a key, `.env`), `-fuse-ld=` in every form, and others that read or write
    /// files: none is on the `-f` allowlist.
    #[test]
    fn f_options_off_the_allowlist_are_refused() {
        let p = project();
        for refused in [
            "-fsanitize-coverage=trace-pc-guard",
            "-fsanitize-coverage-allowlist=k",
            "-fsanitize-coverage-ignorelist=.env",
            "-fsanitize-coverage-allowlist",
            "-fsanitize-ignorelist=x.txt",
            "-fsanitize-blacklist=x.txt",
            "-fuse-ld=bfd",
            "-fuse-ld=lld",
            "-fuse-ld=ld",
            "-fuse-ld=gold",
            "-fuse-ld=/bin/sh",
            "-fuse-ld=",
            "-fuse-ld",
            "-fno-use-ld",
            "-fstack-usage",
            "-fsave-optimization-record",
            "-fsave-optimization-record=yaml",
            "-fmodules",
            "-fimplicit-module-maps",
            "-fprofile-use",
            "-fxray-instrument",
            "-ftime-trace",
            "-fmacro-prefix-map=a=b",
            "-fdebug-compilation-dir=.",
            "-fembed-bitcode",
            "-fno-plugin",
            "-f",
            "-fno-",
            "-fno-builtin-",
            "-fno-builtin-mem.cpy",
        ] {
            let result = check(&args(&[refused, "main.cpp"]), &p.roots, &p.root);
            assert!(
                matches!(result, Err(BuildArgError::NotAllowed(ref arg)) if arg == refused),
                "{refused}: {result:?}"
            );
        }
        for (refused, option) in [
            ("-fsanitize=address,coverage", "-fsanitize"),
            ("-fsanitize=all", "-fsanitize"),
            ("-fsanitize=", "-fsanitize"),
            ("-fvisibility=hidden/x", "-fvisibility"),
            ("-fdiagnostics-color=k", "-fdiagnostics-color"),
            ("-flto=jobserver", "-flto"),
            ("-ftemplate-depth=1e9", "-ftemplate-depth"),
            ("-ftemplate-depth=1234567890", "-ftemplate-depth"),
            ("-finput-charset=latin1", "-finput-charset"),
        ] {
            let result = check(&args(&[refused, "main.cpp"]), &p.roots, &p.root);
            assert!(
                matches!(result, Err(BuildArgError::BadValue { option: ref o, .. }) if o == option),
                "{refused}: {result:?}"
            );
        }
    }

    #[test]
    fn f_options_on_the_allowlist_pass_as_given() {
        let p = project();
        let allowed = [
            "-fexceptions",
            "-fno-exceptions",
            "-fno-rtti",
            "-fvisibility=hidden",
            "-fvisibility-inlines-hidden",
            "-fstack-protector-strong",
            "-fno-stack-protector",
            "-fno-omit-frame-pointer",
            "-ffunction-sections",
            "-fdata-sections",
            "-fsanitize=address,undefined",
            "-fno-sanitize=vptr",
            "-fno-sanitize-recover=all",
            "-fsanitize-trap=signed-integer-overflow",
            "-fsanitize=undefined",
            "-fsanitize-trap",
            "-fno-sanitize-trap",
            "-fsanitize-recover",
            "-fno-sanitize-merge",
            "-fdiagnostics-color=always",
            "-fcolor-diagnostics",
            "-fno-strict-aliasing",
            "-fno-common",
            "-fno-builtin",
            "-fno-builtin-memcpy",
            "-fwrapv",
            "-fPIC",
            "-fno-pic",
            "-fPIE",
            "-flto=thin",
            "-ftemplate-depth=2048",
            "-fsyntax-only",
        ];
        let mut list = allowed.to_vec();
        list.push("main.cpp");
        let checked = check(&args(&list), &p.roots, &p.root).unwrap();
        assert_eq!(
            checked.args.get(..allowed.len()),
            Some(args(&allowed).as_slice())
        );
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
