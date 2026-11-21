//! The server against real QNX in the persistent VM: `QNX_MAC_MCP_E2E=1 cargo test --locked --test
//! e2e -- --test-threads=1`, with the installed SDP. It starts its own VM under a scratch
//! `QNX_MAC_HOME` (the target files are read from the real one), runs for a few minutes, and checks
//! that nothing of a session is left behind however it ends (docs/mcp.md, "End-to-end tests on real
//! QNX"). Without `QNX_MAC_MCP_E2E=1` it does nothing.

#![expect(
    clippy::unwrap_used,
    clippy::panic,
    reason = "test code: a failure is the test failing"
)]

pub mod support;

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use support::{Era, Launch, SERVER, Server, content, is_error, text};

fn repository() -> PathBuf {
    std::fs::canonicalize(Path::new(env!("CARGO_MANIFEST_DIR")).join("..")).unwrap()
}

struct Scratch {
    home: PathBuf,
    env: Vec<(String, String)>,
}

/// Stops the VM of a scratch `QNX_MAC_HOME`, if one runs: removing the directory under a running VM
/// would leave its QEMU behind with nothing to stop it.
#[expect(
    clippy::print_stderr,
    reason = "test code: a drop can't fail the test, so it says what went wrong"
)]
fn stop_vm(home: &Path) {
    #[expect(
        clippy::disallowed_methods,
        reason = "test code: vm stop runs to its end, outside the server"
    )]
    let status = std::process::Command::new(repository().join("bin/qnx-mac"))
        .args(["vm", "stop"])
        .env("QNX_MAC_HOME", home)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .status();
    if !status.is_ok_and(|status| status.success()) {
        eprintln!("e2e: qnx-mac vm stop failed for {}", home.display());
    }
}

impl Drop for Scratch {
    /// However the test ends, a panic included, the VM it started stops.
    fn drop(&mut self) {
        stop_vm(&self.home);
    }
}

fn scratch() -> Scratch {
    let repository = repository();
    let home = repository.join("build/mcp-e2e/home");
    stop_vm(&home);
    let _gone = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).unwrap();
    let user_home = PathBuf::from(std::env::var_os("HOME").unwrap());
    let sysroot = std::env::var_os("QNX_MAC_SYSROOT")
        .map_or_else(|| user_home.join(".qnx-mac/qnx800"), PathBuf::from);
    let mut env = vec![
        ("PATH".into(), std::env::var("PATH").unwrap()),
        ("HOME".into(), user_home.display().to_string()),
        ("QNX_MAC_HOME".into(), home.display().to_string()),
        ("QNX_MAC_SYSROOT".into(), sysroot.display().to_string()),
        ("QNX_MAC_MCP_LOG".into(), "debug".into()),
    ];
    // Code coverage's runtime is built in the scratch home from these sources, with no network.
    if let Ok(sources) = std::env::var("QNX_MAC_COVERAGE_SOURCES") {
        env.push(("QNX_MAC_COVERAGE_SOURCES".into(), sources));
    }
    if let Ok(record) = std::env::var("QNX_MAC_MCP_E2E_RECORD") {
        // tests/mi/record-qnx-mac stands in for qnx-mac and keeps each debug session's MI.
        std::fs::create_dir_all(&record).unwrap();
        env.push(("QNX_MAC_MCP_E2E_RECORD".into(), record));
        env.push((
            "QNX_MAC_REAL".into(),
            repository.join("bin/qnx-mac").display().to_string(),
        ));
        env.push((
            "QNX_MAC_RECORD_REPOSITORY".into(),
            repository.display().to_string(),
        ));
    }
    Scratch { home, env }
}

/// The qnx-mac the server runs: the relay that records MI, when recording.
fn qnx_mac(scratch: &Scratch) -> PathBuf {
    if scratch
        .env
        .iter()
        .any(|(name, _)| name == "QNX_MAC_MCP_E2E_RECORD")
    {
        repository().join("mcp/tests/mi/record-qnx-mac")
    } else {
        repository().join("bin/qnx-mac")
    }
}

async fn server(scratch: &Scratch) -> Server {
    let repository = repository();
    Server::start(Launch {
        program: PathBuf::from(SERVER),
        args: vec![
            "serve".into(),
            "--qnx-mac".into(),
            qnx_mac(scratch).display().to_string(),
            "--root".into(),
            repository.display().to_string(),
            "--allow-vm-shell".into(),
            "--allow-gdb-console".into(),
        ],
        cwd: repository,
        env: scratch.env.clone(),
        era: Era::Initialize,
    })
    .await
}

async fn finish_job(server: &Server, reply: Value) -> Value {
    let mut reply = reply;
    for _ in 0..30 {
        if reply["state"] != "running" {
            return reply;
        }
        let job = reply["job"].as_str().unwrap().to_owned();
        reply = content(
            &server
                .call("qnx_job_wait", json!({"job": job, "wait_seconds": 45}))
                .await,
        );
    }
    panic!("the job never finished: {reply}");
}

async fn shell(server: &Server, argv: &[&str]) -> String {
    let result = server.call("qnx_vm_shell", json!({"argv": argv})).await;
    content(&result)["stdout"]
        .as_str()
        .unwrap_or_default()
        .to_owned()
}

/// What a session must not leave: its container, pdebug or program on QNX, its directory on QNX,
/// its directory in the VM's state.
async fn nothing_left(server: &Server, scratch: &Scratch, what: &str) {
    #[expect(
        clippy::disallowed_methods,
        reason = "the test looks at docker as a user would"
    )]
    let containers = tokio::process::Command::new("docker")
        .args([
            "ps",
            "--filter",
            "name=qnx-mac-debug-",
            "--format",
            "{{.Names}}",
        ])
        .output()
        .await
        .unwrap();
    let mut left = Vec::new();
    let names = String::from_utf8_lossy(&containers.stdout)
        .trim()
        .to_owned();
    if !names.is_empty() {
        left.push(format!("containers {names}"));
    }
    let processes = shell(server, &["pidin", "-F", "%a %A"]).await;
    for line in processes
        .lines()
        .filter(|line| line.contains("pdebug") || line.contains("/tmp/qnx-mac-"))
    {
        left.push(format!("on QNX: {line}"));
    }
    let dirs = shell(
        server,
        &["sh", "-c", "ls -d /tmp/qnx-mac-* 2>/dev/null; true"],
    )
    .await;
    if !dirs.trim().is_empty() {
        left.push(format!("directories on QNX: {}", dirs.trim()));
    }
    let state = scratch.home.join("vm/persistent");
    for entry in std::fs::read_dir(&state).into_iter().flatten().flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with("debug.") || name.starts_with("run.") {
            left.push(format!("in the VM's state: {name}"));
        }
    }
    assert!(left.is_empty(), "{what} left {left:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn on_real_qnx() {
    if std::env::var("QNX_MAC_MCP_E2E").as_deref() != Ok("1") {
        eprintln!("skipped: set QNX_MAC_MCP_E2E=1 to run on real QNX (a few minutes, one VM)");
        return;
    }
    let scratch = scratch();
    let server = server(&scratch).await;
    let started = server
        .call("qnx_vm_start", json!({"timeout_seconds": 600}))
        .await;
    let started = finish_job(&server, content(&started)).await;
    assert_eq!(started["result"]["state"], "running", "{started}");

    // Build and run.
    let built = server
        .call(
            "qnx_build",
            json!({"args": ["tests/gonogo.c", "-std=gnu17", "-O2", "-o", "build/mcp-e2e/gonogo", "-lm"]}),
        )
        .await;
    assert_eq!(content(&built)["result"]["ok"], true, "{}", text(&built));
    let ran = server
        .call("qnx_run", json!({"program": "build/mcp-e2e/gonogo"}))
        .await;
    let ran = finish_job(&server, content(&ran)).await;
    assert_eq!(ran["result"]["exit_code"], 0, "{ran}");
    assert_eq!(ran["result"]["vm"], "persistent");
    assert!(
        ran["result"]["stdout"]
            .as_str()
            .unwrap()
            .contains("gonogo: PASS"),
        "{ran}"
    );
    let threads = "build/mcp-e2e/threads";
    let built = server
        .call(
            "qnx_build",
            json!({"args": ["tests/debug/threads.cpp", "-g", "-O0", "-o", threads]}),
        )
        .await;
    assert_eq!(content(&built)["result"]["ok"], true, "{}", text(&built));

    // env reaches the program on QNX.
    let built = server
        .call(
            "qnx_build",
            json!({"args": ["tests/debug/env.c", "-o", "build/mcp-e2e/env"]}),
        )
        .await;
    assert_eq!(content(&built)["result"]["ok"], true, "{}", text(&built));
    let env_run = server
        .call(
            "qnx_run",
            json!({"program": "build/mcp-e2e/env", "args": ["E1", "E2"], "env": {"E1": "1", "E2": "two words, \"q\""}}),
        )
        .await;
    let env_run = finish_job(&server, content(&env_run)).await;
    assert_eq!(
        env_run["result"]["stdout"], "env E1 [1]\nenv E2 [two words, \"q\"]",
        "{env_run}"
    );

    // memcheck: QNX's librcheck finds tests/memerr.c's overrun, with its stack on the Mac; and a
    // program built with UBSan reports through the SDP's libubsan, which the run installs.
    let built = server
        .call(
            "qnx_build",
            json!({"args": ["tests/memerr.c", "-g", "-O0", "-o", "build/mcp-e2e/memerr"]}),
        )
        .await;
    assert_eq!(content(&built)["result"]["ok"], true, "{}", text(&built));
    let checked = server
        .call(
            "qnx_run",
            json!({"program": "build/mcp-e2e/memerr", "args": ["overflow"], "memcheck": "report"}),
        )
        .await;
    let checked = finish_job(&server, content(&checked)).await;
    let memcheck = &checked["result"]["memcheck"];
    assert_eq!(checked["result"]["exit_code"], 0, "{checked}");
    assert_eq!(memcheck["error_count"], 1, "{checked}");
    assert_eq!(memcheck["errors"][0]["function"], "memset", "{checked}");
    assert_eq!(
        memcheck["errors"][0]["stack"][0]["function"], "write_past",
        "{checked}"
    );
    assert_eq!(checked["result"]["stderr"], "", "{checked}");
    // A crash under memcheck: librcheck catches the SIGSEGV and ends the program with SIGABRT; the
    // run reports the program's own signal, the signal error first, and leaves out the errors
    // librcheck found in its own unwinder.
    let crashed = server
        .call(
            "qnx_run",
            json!({"program": "build/mcp-e2e/memerr", "args": ["null"], "memcheck": "report"}),
        )
        .await;
    let crashed = finish_job(&server, content(&crashed)).await;
    let memcheck = &crashed["result"]["memcheck"];
    assert_eq!(crashed["result"]["exit_code"], 139, "{crashed}");
    assert_eq!(crashed["result"]["signal"], "SIGSEGV", "{crashed}");
    assert_eq!(crashed["result"]["signal_source"], "memcheck", "{crashed}");
    assert_eq!(memcheck["signal"], "SIGSEGV", "{crashed}");
    assert_eq!(memcheck["ended_by_signal"], "SIGABRT", "{crashed}");
    assert_eq!(memcheck["errors"][0]["code"], 15, "{crashed}");
    assert!(
        memcheck["internal_error_count"].as_u64().unwrap() > 0,
        "{crashed}"
    );
    assert_eq!(memcheck["complete"], false, "{crashed}");
    let built = server
        .call(
            "qnx_build",
            json!({"args": ["tests/ubcheck.c", "-g", "-O0", "-fsanitize=undefined", "-o", "build/mcp-e2e/ubcheck"]}),
        )
        .await;
    assert_eq!(content(&built)["result"]["ok"], true, "{}", text(&built));
    let undefined = server
        .call(
            "qnx_run",
            json!({"program": "build/mcp-e2e/ubcheck", "args": ["add"]}),
        )
        .await;
    let undefined = finish_job(&server, content(&undefined)).await;
    assert_eq!(undefined["result"]["exit_code"], 0, "{undefined}");
    assert!(
        undefined["result"]["ubsan"][0]["message"]
            .as_str()
            .unwrap()
            .starts_with("signed integer overflow"),
        "{undefined}"
    );

    // The system log: tests/log-probe.c writes slog2 entries at every severity and from a child;
    // qnx_run with log returns them, and qnx_log reads them with its filters, and waits for new ones.
    let built = server
        .call(
            "qnx_build",
            json!({"args": ["tests/log-probe.c", "-std=gnu17", "-O2", "-o", "build/mcp-e2e/log-probe", "-lslog2"]}),
        )
        .await;
    assert_eq!(content(&built)["result"]["ok"], true, "{}", text(&built));
    let logged = server
        .call(
            "qnx_run",
            json!({"program": "build/mcp-e2e/log-probe", "args": ["E2E1"], "log": true}),
        )
        .await;
    let logged = finish_job(&server, content(&logged)).await;
    let log = &logged["result"]["log"];
    assert_eq!(logged["result"]["exit_code"], 0, "{logged}");
    assert_eq!(log["error"], json!(null), "{logged}");
    assert_eq!(log["matched"], 16, "{logged}");
    assert_eq!(log["entries"][0]["process"], "log-probe", "{logged}");
    assert!(
        log["entries"]
            .as_array()
            .unwrap()
            .iter()
            .any(|entry| entry["buffer_set"] == "logprobe_child"),
        "{logged}"
    );
    let read = server
        .call(
            "qnx_log",
            json!({"buffer_set": ["logprobe"], "severity": "error", "lines": 10}),
        )
        .await;
    assert!(!is_error(&read), "{}", text(&read));
    let entries = content(&read)["entries"].as_array().unwrap().clone();
    assert!(
        entries
            .iter()
            .all(|entry| entry["severity_level"].as_u64().unwrap() <= 2),
        "{entries:?}"
    );
    assert!(
        entries
            .iter()
            .any(|entry| entry["message"] == "E2E1 error: level 2"),
        "{entries:?}"
    );
    let ran_later = server
        .call(
            "qnx_run",
            json!({"program": "build/mcp-e2e/log-probe", "args": ["--sleep", "3", "E2E2"], "wait_seconds": 0}),
        )
        .await;
    let waited = server
        .call(
            "qnx_log",
            json!({"buffer_set": ["logprobe"], "lines": 1, "wait_seconds": 30}),
        )
        .await;
    let waited = content(&waited);
    assert!(waited["new_entries"].as_u64().unwrap() >= 1, "{waited}");
    assert!(
        waited["entries"]
            .as_array()
            .unwrap()
            .iter()
            .any(|entry| entry["message"].as_str().unwrap().starts_with("E2E2 ")),
        "{waited}"
    );
    finish_job(&server, content(&ran_later)).await;
    assert_eq!(
        shell(
            &server,
            &[
                "/bin/sh",
                "-c",
                "pidin -F '%N' | grep -c -e qnx-mac-slog -e slog2info || true"
            ]
        )
        .await
        .trim(),
        "0"
    );

    // Code coverage: covspike (tests/coverage) built with coverage, run with it, and reported. The
    // runtime is built in the scratch home from QNX_MAC_COVERAGE_SOURCES; without it, skipped.
    if std::env::var_os("QNX_MAC_COVERAGE_SOURCES").is_some() {
        // A directory of this run's own: an earlier run's build of covspike is another program build.
        let _gone = std::fs::remove_dir_all(repository().join("build/mcp-e2e/qnx-coverage"));
        let built = server
            .call(
                "qnx_build",
                json!({"args": ["-g", "-O0", "-fprofile-instr-generate", "-fcoverage-mapping", "-fprofile-update=atomic",
                                "-Itests/coverage", "tests/coverage/covspike.c", "tests/coverage/covlib.c",
                                "-o", "build/mcp-e2e/covspike"]}),
            )
            .await;
        assert_eq!(content(&built)["result"]["ok"], true, "{}", text(&built));
        let ran = server
            .call(
                "qnx_run",
                json!({"program": "build/mcp-e2e/covspike", "args": ["all"], "coverage": true}),
            )
            .await;
        let ran = finish_job(&server, content(&ran)).await;
        let coverage = &ran["result"]["coverage"];
        assert_eq!(ran["result"]["exit_code"], 0, "{ran}");
        assert_eq!(coverage["complete"], true, "{coverage}");
        assert_eq!(
            coverage["profiles"].as_array().unwrap().len(),
            1,
            "{coverage}"
        );
        assert_eq!(coverage["summary"]["functions"]["count"], 10, "{coverage}");
        assert_eq!(coverage["summary"]["functions"]["covered"], 8, "{coverage}");
        let report = server
            .call(
                "qnx_coverage_report",
                json!({"dir": "build/mcp-e2e/qnx-coverage"}),
            )
            .await;
        assert!(!is_error(&report), "{}", text(&report));
        let report = content(&report);
        let mut not_run: Vec<&str> = report["files"]
            .as_array()
            .unwrap()
            .iter()
            .flat_map(|file| file["functions_not_run"].as_array().unwrap())
            .map(|function| function["name"].as_str().unwrap())
            .collect();
        not_run.sort_unstable();
        assert_eq!(not_run, ["covlib_unused", "never_called"], "{report}");
    }

    // A port forward: tests/forward-probe.c serves HTTP on QNX, and the test fetches from the Mac.
    let built = server
        .call(
            "qnx_build",
            json!({"args": ["tests/forward-probe.c", "-std=gnu17", "-O2", "-o", "build/mcp-e2e/forward-probe", "-lsocket"]}),
        )
        .await;
    assert_eq!(content(&built)["result"]["ok"], true, "{}", text(&built));
    let port = std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let serving = server
        .call(
            "qnx_run",
            json!({"program": "build/mcp-e2e/forward-probe", "args": ["serve", port.to_string(), "0.0.0.0", "120"], "wait_seconds": 0}),
        )
        .await;
    let serving = content(&serving)["job"].as_str().unwrap().to_owned();
    let listening = format!(".{port} ");
    let mut ready = false;
    for _ in 0..60 {
        if shell(&server, &["netstat", "-an", "-f", "inet"])
            .await
            .lines()
            .any(|line| line.contains(&listening) && line.contains("LISTEN"))
        {
            ready = true;
            break;
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    assert!(ready, "forward-probe didn't start listening on QNX");
    let added = server
        .call("qnx_vm_forward_add", json!({"guest_port": port}))
        .await;
    let added = content(&added);
    assert_eq!(
        (
            added["forward"]["state"].clone(),
            added["guest_listener"].clone()
        ),
        (json!("active"), json!("0.0.0.0")),
        "{added}"
    );
    let fetch = move || -> std::io::Result<String> {
        use std::io::{Read as _, Write as _};
        let mut stream = std::net::TcpStream::connect(("127.0.0.1", port))?;
        stream.set_read_timeout(Some(Duration::from_secs(10)))?;
        stream.write_all(b"GET / HTTP/1.0\r\nHost: qnx\r\n\r\n")?;
        let mut reply = String::new();
        stream.read_to_string(&mut reply)?;
        Ok(reply)
    };
    let reply = tokio::task::spawn_blocking(fetch).await.unwrap().unwrap();
    assert!(reply.contains("hello from QNX, request 1"), "{reply}");
    let removed = server
        .call("qnx_vm_forward_remove", json!({"host_ports": [port]}))
        .await;
    assert_eq!(content(&removed)["removed"][0]["host_port"], port);
    let closed = tokio::task::spawn_blocking(fetch).await.unwrap();
    assert!(closed.is_err(), "the port stayed open: {closed:?}");
    let cancelled = server.call("qnx_job_cancel", json!({"job": serving})).await;
    assert!(!is_error(&cancelled), "{}", text(&cancelled));

    // A trace of tests/trace-probe.c: the summary, then the high thread's states from the file.
    let built = server
        .call(
            "qnx_build",
            json!({"args": ["tests/trace-probe.c", "-std=gnu17", "-g", "-O1", "-o", "build/mcp-e2e/trace-probe"]}),
        )
        .await;
    assert_eq!(content(&built)["result"]["ok"], true, "{}", text(&built));
    let traced = server
        .call("qnx_trace", json!({"program": "build/mcp-e2e/trace-probe"}))
        .await;
    let traced = finish_job(&server, content(&traced)).await;
    let trace = &traced["result"]["trace"];
    assert_eq!(traced["result"]["exit_code"], 0, "{traced}");
    assert_eq!(trace["timing"], "emulated", "{traced}");
    let high = trace["process"]["threads"]
        .as_array()
        .unwrap()
        .iter()
        .find(|thread| thread["name"] == "high-30")
        .unwrap_or_else(|| panic!("no high-30 thread: {traced}"));
    assert_eq!(high["longest_blocked"]["state"], "MUTEX", "{traced}");
    let path = trace["path"].as_str().unwrap().to_owned();
    assert!(
        path.ends_with("build/mcp-e2e/trace-probe-trace.json"),
        "{traced}"
    );
    let states = server
        .call(
            "qnx_trace_query",
            json!({"trace": path, "pid": trace["process"]["pid"], "tid": high["tid"], "kinds": ["state"]}),
        )
        .await;
    assert!(
        content(&states)["slices"]
            .as_array()
            .unwrap()
            .iter()
            .any(|slice| slice["name"] == "MUTEX 30"),
        "{}",
        text(&states)
    );

    // Rust: tests/rust built for QNX, run, and tested through qnx-mac cargo's runner in the VM.
    let built = server
        .call("qnx_cargo_build", json!({"cwd": "tests/rust"}))
        .await;
    let built = finish_job(&server, content(&built)).await;
    assert_eq!(built["result"]["ok"], true, "{built}");
    let program = built["result"]["artifacts"][0]["path"]
        .as_str()
        .unwrap()
        .to_owned();
    assert!(
        program.ends_with("/aarch64-unknown-qnx/debug/rust-check"),
        "{built}"
    );
    let ran = server
        .call("qnx_run", json!({"program": program, "args": ["c"]}))
        .await;
    let ran = finish_job(&server, content(&ran)).await;
    assert_eq!(ran["result"]["stdout"], "c: add 5, channel 1", "{ran}");
    let tested = server
        .call(
            "qnx_cargo_test",
            json!({"cwd": "tests/rust", "env": {"QNX_MAC_CHECK_FAIL": "1"}}),
        )
        .await;
    let tested = finish_job(&server, content(&tested)).await;
    let result = &tested["result"];
    assert_eq!(result["exit_code"], 101, "a failing test: {tested}");
    assert_eq!(result["tests"][0]["failed"], 1, "{tested}");
    assert_eq!(result["tests"][0]["passed"], 3, "{tested}");
    assert_eq!(
        result["tests"][3]["doctests"], "qnx_mac_rust_check",
        "{tested}"
    );
    assert_eq!(result["tests"][3]["passed"], 1, "{tested}");
    assert_eq!(result["runs"][0]["vm"], "persistent", "{tested}");

    // A run longer than one wait, and a cancelled run.
    let long = server
        .call(
            "qnx_run",
            json!({"program": threads, "args": ["wait"], "timeout_seconds": 5, "wait_seconds": 1}),
        )
        .await;
    assert_eq!(content(&long)["state"], "running");
    let long = finish_job(&server, content(&long)).await;
    assert_eq!(long["result"]["exit_code"], 124, "{long}");
    let cancelled = server
        .call(
            "qnx_run",
            json!({"program": threads, "args": ["wait"], "wait_seconds": 3}),
        )
        .await;
    let job = content(&cancelled)["job"].as_str().unwrap().to_owned();
    let cancelled = content(&server.call("qnx_job_cancel", json!({"job": job})).await);
    assert_eq!(cancelled["state"], "cancelled", "{cancelled}");
    assert!(
        matches!(
            cancelled["result"]["exit_code"].as_i64(),
            Some(129 | 130 | 143)
        ),
        "{cancelled}"
    );

    // A debug session from main to the end.
    let start = server
        .call(
            "qnx_debug_start",
            json!({"program": threads, "breakpoints": ["threads.cpp:22"]}),
        )
        .await;
    let mut state = content(&start);
    let id = state["session"].as_str().unwrap().to_owned();
    for _ in 0..6 {
        if state["state"] != "starting" && state["state"] != "running" {
            break;
        }
        state = content(&server.call("qnx_debug_wait", json!({"session": id})).await);
    }
    assert_eq!(state["stop"]["frame"]["function"], "main", "{state}");
    let guard = server
        .call(
            "qnx_debug_console",
            json!({"session": id, "command": "print $_shell(\"id\")"}),
        )
        .await;
    assert!(
        content(&guard)["error"]
            .as_str()
            .unwrap_or_default()
            .contains("turned off by qnx-mac's MCP server"),
        "{}",
        text(&guard)
    );
    let state = content(
        &server
            .call(
                "qnx_debug_resume",
                json!({"session": id, "action": "continue"}),
            )
            .await,
    );
    assert_eq!(state["stop"]["frame"]["line"], 22, "{state}");
    assert_eq!(
        state["stop"]["source"][3]["line"], 22,
        "the source lines around the stop"
    );
    let stack = content(
        &server
            .call("qnx_debug_stack", json!({"session": id, "threads": "all"}))
            .await,
    );
    assert!(stack["threads"].as_array().unwrap().len() >= 2, "{stack}");
    let variables_reply = server
        .call("qnx_debug_variables", json!({"session": id}))
        .await;
    let variables = content(&variables_reply);
    let arguments: Vec<&str> = variables["arguments"]
        .as_array()
        .unwrap_or_else(|| panic!("{}", text(&variables_reply)))
        .iter()
        .map(|v| v["name"].as_str().unwrap())
        .collect();
    assert_eq!(arguments, ["id", "step"], "{variables}");
    let value = content(
        &server
            .call(
                "qnx_debug_evaluate",
                json!({"session": id, "expression": "id * 100 + step"}),
            )
            .await,
    );
    assert!(
        value["value"].as_str().unwrap().parse::<i64>().is_ok(),
        "{value}"
    );
    let memory = content(
        &server
            .call(
                "qnx_debug_memory",
                json!({"session": id, "address": "&grand_total", "bytes": 8}),
            )
            .await,
    );
    assert_eq!(memory["memory"]["bytes"], 8, "{memory}");
    // An address starting with "-", which GDB read as an option before the server put "--" first.
    let minus = content(
        &server
            .call(
                "qnx_debug_memory",
                json!({"session": id, "address": "-8+8+(char*)&grand_total", "bytes": 8}),
            )
            .await,
    );
    assert_eq!(minus["memory"]["hex"], memory["memory"]["hex"], "{minus}");
    let next = content(
        &server
            .call("qnx_debug_resume", json!({"session": id, "action": "next"}))
            .await,
    );
    // The other worker runs while this one steps, and may reach the breakpoint first: in GDB's
    // all-stop mode that ends the step with a stop there instead (README, "A breakpoint that two
    // threads reach at once").
    let stepping = state["stop"]["thread"].clone();
    let other_hit = |stop: &Value| {
        stop["reason"] == "breakpoint-hit"
            && stop["frame"]["line"] == 22
            && stop["thread"] != stepping
    };
    assert!(
        next["stop"]["frame"]["line"] == 23 || other_hit(&next["stop"]),
        "{next}"
    );
    let finished = content(
        &server
            .call(
                "qnx_debug_resume",
                json!({"session": id, "action": "finish"}),
            )
            .await,
    );
    assert!(
        finished["stop"]["return_value"].is_string() || other_hit(&finished["stop"]),
        "{finished}"
    );
    let list = content(
        &server
            .call(
                "qnx_debug_breakpoint",
                json!({"session": id, "action": "list"}),
            )
            .await,
    );
    let number = list["breakpoints"][0]["number"].as_u64().unwrap();
    server
        .call(
            "qnx_debug_breakpoint",
            json!({"session": id, "action": "delete", "number": number}),
        )
        .await;
    let mut state = content(
        &server
            .call(
                "qnx_debug_resume",
                json!({"session": id, "action": "continue"}),
            )
            .await,
    );
    for _ in 0..4 {
        if state["state"] != "running" {
            break;
        }
        state = content(&server.call("qnx_debug_wait", json!({"session": id})).await);
    }
    assert_eq!(state["state"], "exited", "{state}");
    assert_eq!(state["stop"]["exit_code"], 0);
    let stopped = content(&server.call("qnx_debug_stop", json!({"session": id})).await);
    assert_eq!(stopped["cleanup"], "clean", "{stopped}");
    nothing_left(&server, &scratch, "a session that ran to the end").await;

    // A pause of a running program.
    let start = content(
        &server
            .call(
                "qnx_debug_start",
                json!({"program": threads, "args": ["wait"]}),
            )
            .await,
    );
    let id = start["session"].as_str().unwrap().to_owned();
    let running = content(
        &server
            .call(
                "qnx_debug_resume",
                json!({"session": id, "action": "continue", "wait_seconds": 3}),
            )
            .await,
    );
    assert_eq!(running["state"], "running", "{running}");
    let paused = content(
        &server
            .call("qnx_debug_interrupt", json!({"session": id}))
            .await,
    );
    assert_eq!(paused["stop"]["signal"]["name"], "SIGINT", "{paused}");
    let stopped = content(&server.call("qnx_debug_stop", json!({"session": id})).await);
    assert_eq!(stopped["program"], "killed", "{stopped}");
    nothing_left(&server, &scratch, "a paused session").await;

    // Attach to a running program, detach, and cancel its run.
    let run = content(
        &server
            .call(
                "qnx_run",
                json!({"program": threads, "args": ["wait"], "wait_seconds": 3}),
            )
            .await,
    );
    let job = run["job"].as_str().unwrap().to_owned();
    let processes = content(
        &server
            .call("qnx_vm_processes", json!({"filter": "threads wait"}))
            .await,
    );
    let pid = processes["processes"][0]["pid"]
        .as_u64()
        .unwrap_or_else(|| panic!("{processes}"));
    let attached = content(
        &server
            .call(
                "qnx_debug_start",
                json!({"mode": "attach", "program": threads, "pid": pid}),
            )
            .await,
    );
    assert_eq!(attached["stop"]["reason"], "attached", "{attached}");
    let id = attached["session"].as_str().unwrap().to_owned();
    let twice = server
        .call(
            "qnx_debug_start",
            json!({"mode": "attach", "program": threads, "pid": pid}),
        )
        .await;
    assert!(
        is_error(&twice) && text(&twice).contains("already being debugged"),
        "{}",
        text(&twice)
    );
    let stopped = content(&server.call("qnx_debug_stop", json!({"session": id})).await);
    assert_eq!(stopped["program"], "detached", "{stopped}");
    let missing = server
        .call(
            "qnx_debug_start",
            json!({"mode": "attach", "program": threads, "pid": 999_999}),
        )
        .await;
    let failed = content(&missing);
    assert!(is_error(&missing), "{failed}");
    assert_eq!(failed["ended"]["reason"], "start_failed", "{failed}");
    assert!(
        failed["ended"]["gdb_message"]
            .as_str()
            .is_some_and(|message| message.contains("Failed to attach")),
        "{failed}"
    );
    let still = content(
        &server
            .call("qnx_vm_processes", json!({"filter": "threads wait"}))
            .await,
    );
    assert_eq!(
        still["processes"][0]["pid"].as_u64(),
        Some(pid),
        "the process keeps running after a detach"
    );
    server.call("qnx_job_cancel", json!({"job": job})).await;

    // A crash: qnx_run keeps its core, qnx_core_show says where it happened, and qnx_debug_start
    // opens it by its id, with nothing left on QNX's disk.
    let crashed = finish_job(
        &server,
        content(
            &server
                .call("qnx_run", json!({"program": threads, "args": ["crash"]}))
                .await,
        ),
    )
    .await;
    assert_eq!(crashed["result"]["signal"], "SIGSEGV", "{crashed}");
    assert_eq!(crashed["result"]["signal_source"], "core", "{crashed}");
    let core_id = crashed["result"]["core"]["id"]
        .as_str()
        .unwrap_or_else(|| panic!("no core id: {crashed}"))
        .to_owned();
    let left = shell(&server, &["sh", "-c", "ls /data/var/dumper"]).await;
    assert_eq!(left.trim(), "", "a core left on QNX");
    let shown = content(&server.call("qnx_core_show", json!({"id": core_id})).await);
    assert_eq!(shown["faulting_thread"], 1, "{shown}");
    assert_eq!(shown["build_id_match"], true, "{shown}");
    assert!(
        shown["threads"][0]["frames"]
            .as_array()
            .unwrap()
            .iter()
            .any(|frame| frame["function"] == "main"),
        "{shown}"
    );
    let opened = content(
        &server
            .call(
                "qnx_debug_start",
                json!({"mode": "core", "core_id": core_id}),
            )
            .await,
    );
    assert_eq!(opened["stop"]["reason"], "core", "{opened}");
    let id = opened["session"].as_str().unwrap().to_owned();
    let stack = content(&server.call("qnx_debug_stack", json!({"session": id})).await);
    assert!(
        serde_json::to_string(&stack).unwrap().contains("main"),
        "{stack}"
    );
    server.call("qnx_debug_stop", json!({"session": id})).await;
    let deleted = content(
        &server
            .call("qnx_core_delete", json!({"ids": [core_id]}))
            .await,
    );
    assert_eq!(deleted["removed"][0], core_id, "{deleted}");

    // $_shell is refused before GDB sees it.
    let start = content(
        &server
            .call("qnx_debug_start", json!({"program": threads}))
            .await,
    );
    let id = start["session"].as_str().unwrap().to_owned();
    let refused = server
        .call(
            "qnx_debug_evaluate",
            json!({"session": id, "expression": "$_shell(\"id\")"}),
        )
        .await;
    assert!(is_error(&refused), "{}", text(&refused));
    let _ = server.close().await;
    // Closing the server's input with a session open leaves nothing.
    let server = self::server(&scratch).await;
    nothing_left(&server, &scratch, "closing the server's input mid-session").await;

    // SIGTERM with a session open: the server stops it and exits within the 2 seconds after which
    // Codex sends SIGKILL, leaving nothing.
    let start = content(
        &server
            .call("qnx_debug_start", json!({"program": threads}))
            .await,
    );
    assert_eq!(start["state"], "stopped", "{start}");
    server.signal(rustix::process::Signal::TERM);
    let (status, took, log) = server.wait_exit().await;
    eprintln!("the server exited {took:?} after SIGTERM");
    assert!(status.success(), "{log}");
    assert!(took < Duration::from_secs(2), "{took:?} after SIGTERM");
    let server = self::server(&scratch).await;
    nothing_left(&server, &scratch, "a SIGTERM to the server").await;

    // SIGKILL to the server with a session open: the session tears itself down.
    let start = content(
        &server
            .call("qnx_debug_start", json!({"program": threads}))
            .await,
    );
    assert_eq!(start["state"], "stopped", "{start}");
    let group = rustix::process::Pid::from_raw(server.pid()).unwrap();
    rustix::process::kill_process_group(group, rustix::process::Signal::KILL).unwrap();
    let _killed = server.wait_exit().await;
    tokio::time::sleep(Duration::from_secs(20)).await;
    let server = self::server(&scratch).await;
    nothing_left(&server, &scratch, "a SIGKILL of the server").await;

    // QEMU killed under a running and a stopped session: both end, saying why, and leave no
    // container.
    let running = content(
        &server
            .call(
                "qnx_debug_start",
                json!({"program": threads, "args": ["wait"]}),
            )
            .await,
    );
    let running = running["session"].as_str().unwrap().to_owned();
    let resumed = content(
        &server
            .call(
                "qnx_debug_resume",
                json!({"session": running, "action": "continue", "wait_seconds": 2}),
            )
            .await,
    );
    assert_eq!(resumed["state"], "running", "{resumed}");
    let stopped = content(
        &server
            .call("qnx_debug_start", json!({"program": threads}))
            .await,
    );
    assert_eq!(stopped["state"], "stopped", "{stopped}");
    let qemu = content(&server.call("qnx_status", json!({})).await)["vm"]["pid"]
        .as_i64()
        .and_then(|pid| i32::try_from(pid).ok())
        .and_then(rustix::process::Pid::from_raw)
        .expect("the VM's pid");
    rustix::process::kill_process(qemu, rustix::process::Signal::KILL).unwrap();
    let killed = Instant::now();
    let mut sessions = json!([]);
    while killed.elapsed() < Duration::from_secs(60) {
        sessions = content(&server.call("qnx_status", json!({})).await)["sessions"].clone();
        if sessions
            .as_array()
            .is_some_and(|all| all.iter().all(|session| session["state"] == "ended"))
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    eprintln!(
        "sessions ended {:?} after QEMU was killed",
        killed.elapsed()
    );
    assert!(
        killed.elapsed() < Duration::from_secs(30),
        "sessions after QEMU was killed: {sessions}"
    );
    for id in [&running, &stopped["session"].as_str().unwrap().to_owned()] {
        let state = content(
            &server
                .call("qnx_debug_wait", json!({"session": id, "wait_seconds": 1}))
                .await,
        );
        assert_eq!(state["ended"]["reason"], "vm_gone", "{state}");
    }
    #[expect(
        clippy::disallowed_methods,
        reason = "the test looks at docker as a user would"
    )]
    let containers = tokio::process::Command::new("docker")
        .args([
            "ps",
            "--filter",
            "name=qnx-mac-debug-",
            "--format",
            "{{.Names}}",
        ])
        .output()
        .await
        .unwrap();
    assert!(
        containers.stdout.trim_ascii().is_empty(),
        "containers left: {}",
        String::from_utf8_lossy(&containers.stdout)
    );
    let _ = server.call("qnx_vm_stop", json!({})).await;
    let _ = server.close().await;
}
