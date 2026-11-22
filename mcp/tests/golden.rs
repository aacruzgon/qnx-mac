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
use qnx_mac_mcp::core::{self as core_json, CoreList, CoreRemoved, CoreShow};
use qnx_mac_mcp::forward::{self as forward_json, ForwardAdded, ForwardList, ForwardRemoved};
use qnx_mac_mcp::log as log_json;
use qnx_mac_mcp::project::{self, ProjectCreated, TemplateList};
use qnx_mac_mcp::serial::{
    self as serial_json, SerialAttached, SerialDetached, SerialInfo, SerialList, SerialRecorded,
    SerialReplay, SerialReset, SerialStep,
};
use qnx_mac_mcp::trace::TraceReport;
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
    } else if name.starts_with("trace-") {
        to_value(serde_json::to_value(
            cli::parse::<TraceReport>("trace", bytes).unwrap(),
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
    } else if let Some(core) = name.strip_prefix("core-") {
        let reply = |value: Result<Value, serde_json::Error>| value.unwrap();
        match core.split(['-', '.']).next().unwrap() {
            "list" => reply(serde_json::to_value(
                core_json::parse::<CoreList>("core list", bytes).unwrap(),
            )),
            "show" | "refused" => reply(serde_json::to_value(
                core_json::parse::<CoreShow>("core show", bytes).unwrap(),
            )),
            "rm" => reply(serde_json::to_value(
                core_json::parse::<CoreRemoved>("core rm", bytes).unwrap(),
            )),
            other => panic!("no type for core-{other}"),
        }
    } else if let Some(serial) = name.strip_prefix("serial-") {
        let reply = |value: Result<Value, serde_json::Error>| value.unwrap();
        match serial.split(['-', '.']).next().unwrap() {
            "list" => reply(serde_json::to_value(
                serial_json::parse::<SerialList>("vm serial list", bytes).unwrap(),
            )),
            "attach" => reply(serde_json::to_value(
                serial_json::parse::<SerialAttached>("vm serial attach", bytes).unwrap(),
            )),
            "detach" => reply(serde_json::to_value(
                serial_json::parse::<SerialDetached>("vm serial detach", bytes).unwrap(),
            )),
            "reset" => reply(serde_json::to_value(
                serial_json::parse::<SerialReset>("vm serial reset", bytes).unwrap(),
            )),
            "record" => reply(serde_json::to_value(
                serial_json::parse::<SerialRecorded>("serial record", bytes).unwrap(),
            )),
            "info" => reply(serde_json::to_value(
                serial_json::parse::<SerialInfo>("serial info", bytes).unwrap(),
            )),
            "replay" => reply(serde_json::to_value(
                serial_json::parse::<SerialReplay>("vm serial replay", bytes).unwrap(),
            )),
            "step" => reply(serde_json::to_value(
                serial_json::parse::<SerialStep>("vm serial step", bytes).unwrap(),
            )),
            other => panic!("{name}: no type reads serial {other}; add one to this test"),
        }
    } else if let Some(forward) = name.strip_prefix("forward-") {
        let reply = |value: Result<Value, serde_json::Error>| value.unwrap();
        match forward.split(['-', '.']).next().unwrap() {
            "add" => reply(serde_json::to_value(
                forward_json::parse::<ForwardAdded>("vm forward add", bytes).unwrap(),
            )),
            "list" => reply(serde_json::to_value(
                forward_json::parse::<ForwardList>("vm forward list", bytes).unwrap(),
            )),
            "rm" => reply(serde_json::to_value(
                forward_json::parse::<ForwardRemoved>("vm forward rm", bytes).unwrap(),
            )),
            other => panic!("{name}: no type reads vm forward {other}; add one to this test"),
        }
    } else if name.starts_with("coverage-report") {
        to_value(serde_json::to_value(
            qnx_mac_mcp::coverage::parse("coverage report", bytes).unwrap(),
        ))
    } else if name.starts_with("log-") {
        to_value(serde_json::to_value(log_json::parse("log", bytes).unwrap()))
    } else if name.starts_with("new-list") {
        to_value(serde_json::to_value(
            project::parse::<TemplateList>("new --list", bytes).unwrap(),
        ))
    } else if name.starts_with("new-") {
        to_value(serde_json::to_value(
            project::parse::<ProjectCreated>("new", bytes).unwrap(),
        ))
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
        "trace-program",
        "trace-system",
        "trace-timeout",
        "trace-refused",
        "vm-start",
        "vm-status-",
        "vm-stop",
        "serial-list",
        "serial-attach",
        "serial-detach",
        "serial-reset",
        "serial-record",
        "serial-info",
        "serial-replay",
        "serial-step",
        "forward-add",
        "forward-add-refused",
        "forward-list",
        "forward-list-stopped",
        "forward-rm",
        "forward-rm-partial",
        "vm-status-forwards",
        "new-list",
        "new-project",
        "new-refused",
        "log-entries",
        "log-wait",
        "log-refused",
        "run-persistent-log",
        "run-persistent-stopped",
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
fn a_stopped_program_is_reported_as_killed_by_its_stop_signal() {
    let golden = std::fs::read(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/golden/run-persistent-stopped.json"),
    )
    .unwrap();
    let report = cli::parse::<RunReport>("run", &golden).unwrap();
    assert_eq!(report.exit_code, 151);
    assert_eq!(report.signal.as_deref(), Some("SIGSTOP"));
    assert_eq!(report.signal_source.as_deref(), Some("stop"));
}

#[test]
fn a_renamed_serial_field_or_value_fails() {
    let golden = std::fs::read_to_string(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/golden/serial-step.json"),
    )
    .unwrap();
    assert!(serial_json::parse::<SerialStep>("vm serial step", golden.as_bytes()).is_ok());
    let renamed = golden.replace("remaining_packets", "packets_left");
    assert!(
        serial_json::parse::<SerialStep>("vm serial step", renamed.as_bytes()).is_err(),
        "remaining_packets renamed"
    );
    let retyped = br#"{"ok":true,"vm":"halted","ports":[],"devices":[]}"#;
    assert!(
        serial_json::parse::<SerialList>("vm serial list", retyped).is_err(),
        "an unknown vm state"
    );
    let failed = serial_json::parse::<SerialList>(
        "vm serial list",
        br#"{"ok":false,"error":"the persistent VM isn't running"}"#,
    )
    .unwrap();
    assert!(!failed.ok && failed.result.is_none() && failed.error.is_some());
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
