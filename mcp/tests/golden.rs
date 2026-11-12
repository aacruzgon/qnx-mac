//! The JSON that the real `bin/qnx-mac` prints, written to `tests/golden/` by `tests/mcp-golden.sh`
//! in the repository, parsed with the server's types (docs/rust-style.md, rule 30): a field that
//! qnx-mac renames or retypes fails here, and so does one the types would drop.

#![expect(
    clippy::unwrap_used,
    clippy::panic,
    reason = "test code: a failure is the test failing"
)]

use std::path::Path;

use qnx_mac_mcp::cli::{
    self, BuildReport, CargoReport, DoctorReport, RunReport, VmOutcome, VmStatus, VmStopped,
};
use serde_json::Value;

/// Every key path in `golden` that `parsed` lacks.
fn missing(golden: &Value, parsed: &Value, path: &str, found: &mut Vec<String>) {
    match (golden, parsed) {
        (Value::Object(golden), Value::Object(parsed)) => {
            for (key, value) in golden {
                match parsed.get(key) {
                    Some(other) => missing(value, other, &format!("{path}.{key}"), found),
                    None => found.push(format!("{path}.{key}")),
                }
            }
        }
        (Value::Array(golden), Value::Array(parsed)) => {
            for (i, (value, other)) in golden.iter().zip(parsed).enumerate() {
                missing(value, other, &format!("{path}[{i}]"), found);
            }
        }
        _ => {}
    }
}

/// The golden read with the type for its command, and written back.
fn reserialized(name: &str, bytes: &[u8]) -> Value {
    let to_value = |value: Result<Value, serde_json::Error>| value.unwrap();
    if name.starts_with("doctor-") {
        to_value(serde_json::to_value(
            cli::parse::<DoctorReport>("doctor", bytes).unwrap(),
        ))
    } else if name.starts_with("build-") {
        to_value(serde_json::to_value(
            cli::parse::<BuildReport>("build", bytes).unwrap(),
        ))
    } else if name.starts_with("run-") {
        to_value(serde_json::to_value(
            cli::parse::<RunReport>("run", bytes).unwrap(),
        ))
    } else if name.starts_with("cargo-") {
        to_value(serde_json::to_value(
            cli::parse::<CargoReport>("cargo", bytes).unwrap(),
        ))
    } else if name.starts_with("vm-stop") {
        match cli::parse_vm::<VmStopped>("vm stop", bytes).unwrap() {
            VmOutcome::Done(stopped) => to_value(serde_json::to_value(stopped)),
            VmOutcome::Failed(failure) => to_value(serde_json::to_value(failure)),
        }
    } else if name.starts_with("vm-status-") || name.starts_with("vm-start") {
        match cli::parse_vm::<VmStatus>("vm", bytes).unwrap() {
            VmOutcome::Done(status) => to_value(serde_json::to_value(status)),
            VmOutcome::Failed(failure) => to_value(serde_json::to_value(failure)),
        }
    } else {
        panic!("{name}: no type reads this golden; add one to this test");
    }
}

#[test]
fn the_types_read_every_golden_and_keep_every_field() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/golden");
    let mut names: Vec<String> = std::fs::read_dir(&dir)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|name| {
            Path::new(name)
                .extension()
                .is_some_and(|extension| extension == "json")
        })
        .collect();
    names.sort();
    for prefix in [
        "doctor-",
        "build-",
        "cargo-",
        "run-one-shot-",
        "run-persistent-",
        "vm-start",
        "vm-status-",
        "vm-stop",
    ] {
        assert!(
            names.iter().any(|name| name.starts_with(prefix)),
            "no golden for {prefix}: run tests/mcp-golden.sh"
        );
    }
    for name in &names {
        let bytes = std::fs::read(dir.join(name)).unwrap();
        let golden: Value = serde_json::from_slice(&bytes).unwrap();
        let parsed = reserialized(name, &bytes);
        let mut found = Vec::new();
        missing(&golden, &parsed, "", &mut found);
        assert!(found.is_empty(), "{name}: the types drop {found:?}");
    }
}

#[test]
fn a_renamed_field_or_a_retyped_value_fails() {
    let renamed = br#"{"ok":true,"state":"running","healthy":true,"pid":1,"ssh_port":2,"ssh_user":"root","ssh_key":"/k","known_hosts":"/h","console":"/c","stale":false}"#;
    assert!(
        cli::parse_vm::<VmStatus>("vm status", renamed).is_err(),
        "image_stale renamed"
    );
    let retyped = br#"{"ok":true,"exit_code":"0","vm":"persistent"}"#;
    assert!(
        cli::parse::<RunReport>("run", retyped).is_err(),
        "exit_code as a string"
    );
}
