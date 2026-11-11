//! Identifiers handed to the client: debug sessions (`dbg_…`) and jobs (`job_…`).
//!
//! Each is 32 random bits written as 8 hex digits after its prefix. The tables that issue them
//! never reuse one (they draw again on a collision), and the types keep a job id from being passed
//! where a session id goes (docs/rust-style.md, rule 13).

use std::fmt;
use std::io::Read as _;

use serde::{Deserialize, Serialize};

/// Reads 32 random bits from `/dev/urandom`. If that fails, falls back to bits from the clock and
/// the process id, which are unique enough for ids that are also checked against the table.
pub fn random_u32() -> u32 {
    let mut bytes = [0_u8; 4];
    let read = std::fs::File::open("/dev/urandom").and_then(|mut file| file.read_exact(&mut bytes));
    if read.is_ok() {
        return u32::from_ne_bytes(bytes);
    }
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.subsec_nanos())
        .unwrap_or_default();
    nanos ^ std::process::id().rotate_left(16)
}

/// An error parsing an id the client sent.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{text:?} is not a {kind} id: those look like {prefix}1a2b3c4d")]
pub struct IdError {
    text: String,
    kind: &'static str,
    prefix: &'static str,
}

macro_rules! define_id {
    ($(#[$doc:meta])* $name:ident, $prefix:literal, $kind:literal) => {
        $(#[$doc])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
        pub struct $name(u32);

        impl $name {
            /// The id's prefix.
            pub const PREFIX: &'static str = $prefix;

            /// An id from its 32 bits.
            pub const fn from_bits(bits: u32) -> Self {
                Self(bits)
            }

            /// A new random id.
            pub fn random() -> Self {
                Self(random_u32())
            }
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                write!(f, "{}{:08x}", $prefix, self.0)
            }
        }

        impl std::str::FromStr for $name {
            type Err = IdError;

            fn from_str(text: &str) -> Result<Self, Self::Err> {
                let error = || IdError { text: text.to_owned(), kind: $kind, prefix: $prefix };
                let hex = text.strip_prefix($prefix).ok_or_else(error)?;
                if hex.len() != 8 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
                    return Err(error());
                }
                u32::from_str_radix(hex, 16).map(Self).map_err(|_| error())
            }
        }

        impl Serialize for $name {
            fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.collect_str(self)
            }
        }

        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let text = String::deserialize(deserializer)?;
                text.parse().map_err(serde::de::Error::custom)
            }
        }

        impl schemars::JsonSchema for $name {
            fn schema_name() -> std::borrow::Cow<'static, str> {
                stringify!($name).into()
            }

            fn inline_schema() -> bool {
                true
            }

            fn json_schema(_: &mut schemars::SchemaGenerator) -> schemars::Schema {
                schemars::json_schema!({
                    "type": "string",
                    "pattern": concat!("^", $prefix, "[0-9a-f]{8}$"),
                })
            }
        }
    };
}

define_id!(
    /// A debug session's id, such as `dbg_4b1e09aa`.
    SessionId,
    "dbg_",
    "debug session"
);
define_id!(
    /// A job's id, such as `job_7f3a91c2`.
    JobId,
    "job_",
    "job"
);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids_print_and_parse_back() {
        let id = SessionId::from_bits(0x4b1e_09aa);
        assert_eq!(id.to_string(), "dbg_4b1e09aa");
        assert_eq!("dbg_4b1e09aa".parse::<SessionId>(), Ok(id));
        let job = JobId::from_bits(7);
        assert_eq!(job.to_string(), "job_00000007");
        assert_eq!(serde_json::to_value(job).unwrap(), "job_00000007");
    }

    #[test]
    fn a_job_id_is_not_a_session_id() {
        let error = "job_00000007".parse::<SessionId>().unwrap_err();
        assert_eq!(
            error.to_string(),
            "\"job_00000007\" is not a debug session id: those look like dbg_1a2b3c4d"
        );
        assert!("dbg_1234567".parse::<SessionId>().is_err());
        assert!("dbg_123456789".parse::<SessionId>().is_err());
        assert!("dbg_+1234567".parse::<SessionId>().is_err());
        assert!("dbg_1234567g".parse::<SessionId>().is_err());
    }

    #[test]
    fn random_ids_differ() {
        let first = JobId::random();
        assert!((0..8).map(|_| JobId::random()).any(|id| id != first));
    }
}
