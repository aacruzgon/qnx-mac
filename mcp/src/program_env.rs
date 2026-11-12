//! Environment variables for a program on QNX: the `env` parameter of `qnx_run`,
//! `qnx_debug_start` and `qnx_cargo_test`, which becomes qnx-mac's `--env NAME=VALUE`.
//!
//! qnx-mac refuses what it can't pass to QNX's shell, and so does this, first, so that the model gets
//! a refusal naming the variable rather than a failed run.

use std::collections::BTreeMap;

use crate::limits;

/// An `env` that can't be passed to the program.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum EnvError {
    /// More variables than [`limits::ENV_MAX`].
    #[error("{given} environment variables were given; at most {max} are passed")]
    TooMany {
        /// How many were given.
        given: usize,
        /// The limit.
        max: usize,
    },
    /// A name QNX's shell can't assign.
    #[error("the environment variable name {0:?} isn't one QNX's shell can set")]
    BadName(String),
    /// A value with a NUL, which no environment can hold.
    #[error("the value of {0} contains a NUL character")]
    Nul(String),
    /// A value over [`limits::ENV_VALUE_MAX_BYTES`].
    #[error("the value of {name} is {bytes} bytes long; at most {max} are passed")]
    TooLong {
        /// The variable.
        name: String,
        /// Its value's length.
        bytes: usize,
        /// The limit.
        max: usize,
    },
}

/// Whether QNX's shell can assign a variable of this name: letters, digits and `_`, not starting
/// with a digit (qnx-mac's own rule).
fn valid_name(name: &str) -> bool {
    let mut chars = name.chars();
    chars
        .next()
        .is_some_and(|first| first.is_ascii_alphabetic() || first == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '_')
}

/// qnx-mac's arguments for `env`: `--env NAME=VALUE` for each variable, in name order.
pub fn args(env: &BTreeMap<String, String>) -> Result<Vec<String>, EnvError> {
    if env.len() > limits::ENV_MAX {
        return Err(EnvError::TooMany {
            given: env.len(),
            max: limits::ENV_MAX,
        });
    }
    let mut args = Vec::with_capacity(env.len() * 2);
    for (name, value) in env {
        if !valid_name(name) {
            return Err(EnvError::BadName(name.clone()));
        }
        if value.contains('\0') {
            return Err(EnvError::Nul(name.clone()));
        }
        if value.len() > limits::ENV_VALUE_MAX_BYTES {
            return Err(EnvError::TooLong {
                name: name.clone(),
                bytes: value.len(),
                max: limits::ENV_VALUE_MAX_BYTES,
            });
        }
        args.push("--env".to_owned());
        args.push(format!("{name}={value}"));
    }
    Ok(args)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn env(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
        pairs
            .iter()
            .map(|&(name, value)| (name.to_owned(), value.to_owned()))
            .collect()
    }

    #[test]
    fn variables_become_env_options_in_name_order() {
        let given = env(&[("RUST_LOG", "debug"), ("A_1", "two words, \"q\" $HOME\nl2")]);
        assert_eq!(
            args(&given).unwrap(),
            [
                "--env",
                "A_1=two words, \"q\" $HOME\nl2",
                "--env",
                "RUST_LOG=debug"
            ]
        );
        assert_eq!(args(&env(&[("_X", "")])).unwrap(), ["--env", "_X="]);
        assert_eq!(args(&BTreeMap::new()).unwrap(), Vec::<String>::new());
    }

    #[test]
    fn a_name_the_shell_cant_assign_is_refused() {
        for name in ["", "1A", "A-B", "A B", "A=B", "é"] {
            assert_eq!(
                args(&env(&[(name, "x")])),
                Err(EnvError::BadName(name.to_owned())),
                "{name:?}"
            );
        }
    }

    #[test]
    fn values_and_counts_have_limits() {
        assert_eq!(
            args(&env(&[("A", "a\0b")])),
            Err(EnvError::Nul("A".to_owned()))
        );
        let long = "x".repeat(limits::ENV_VALUE_MAX_BYTES + 1);
        assert!(matches!(
            args(&env(&[("A", &long)])),
            Err(EnvError::TooLong { bytes, .. }) if bytes == long.len()
        ));
        let just = "x".repeat(limits::ENV_VALUE_MAX_BYTES);
        assert!(args(&env(&[("A", &just)])).is_ok());
        let many: BTreeMap<String, String> = (0..=limits::ENV_MAX)
            .map(|i| (format!("V{i}"), String::new()))
            .collect();
        assert!(
            matches!(args(&many), Err(EnvError::TooMany { given, .. }) if given == limits::ENV_MAX + 1)
        );
        let most: BTreeMap<String, String> = (0..limits::ENV_MAX)
            .map(|i| (format!("V{i}"), String::new()))
            .collect();
        assert_eq!(args(&most).unwrap().len(), limits::ENV_MAX * 2);
    }
}
