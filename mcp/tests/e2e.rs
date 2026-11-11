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
use std::time::Duration;

use serde_json::{Value, json};
use support::{Era, Launch, SERVER, Server, content, is_error, text};

fn repository() -> PathBuf {
    std::fs::canonicalize(Path::new(env!("CARGO_MANIFEST_DIR")).join("..")).unwrap()
}

struct Scratch {
    home: PathBuf,
    env: Vec<(String, String)>,
}

fn scratch() -> Scratch {
    let repository = repository();
    let home = repository.join("build/mcp-e2e/home");
    let _gone = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).unwrap();
    let user_home = PathBuf::from(std::env::var_os("HOME").unwrap());
    let sysroot = std::env::var_os("QNX_MAC_SYSROOT")
        .map_or_else(|| user_home.join(".qnx-mac/qnx800"), PathBuf::from);
    let env = vec![
        ("PATH".into(), std::env::var("PATH").unwrap()),
        ("HOME".into(), user_home.display().to_string()),
        ("QNX_MAC_HOME".into(), home.display().to_string()),
        ("QNX_MAC_SYSROOT".into(), sysroot.display().to_string()),
        ("QNX_MAC_MCP_LOG".into(), "debug".into()),
    ];
    Scratch { home, env }
}

async fn server(scratch: &Scratch) -> Server {
    let repository = repository();
    Server::start(Launch {
        program: PathBuf::from(SERVER),
        args: vec![
            "serve".into(),
            "--qnx-mac".into(),
            repository.join("bin/qnx-mac").display().to_string(),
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
            json!({"args": ["tests/gonogo.c", "-std=gnu17", "-O2", "-o", "build/mcp-e2e/gonogo"]}),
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
    let variables = content(
        &server
            .call("qnx_debug_variables", json!({"session": id}))
            .await,
    );
    let arguments: Vec<&str> = variables["arguments"]
        .as_array()
        .unwrap()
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
    let next = content(
        &server
            .call("qnx_debug_resume", json!({"session": id, "action": "next"}))
            .await,
    );
    assert_eq!(next["stop"]["frame"]["line"], 23, "{next}");
    let finished = content(
        &server
            .call(
                "qnx_debug_resume",
                json!({"session": id, "action": "finish"}),
            )
            .await,
    );
    assert!(finished["stop"]["return_value"].is_string(), "{finished}");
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
    let stopped = content(&server.call("qnx_debug_stop", json!({"session": id})).await);
    assert_eq!(stopped["program"], "detached", "{stopped}");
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

    // A core file on QNX.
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
    let cores = shell(&server, &["sh", "-c", "ls -t /data/var/dumper/* | head -1"]).await;
    let core = cores.trim().to_owned();
    assert!(core.starts_with("/data/var/dumper/"), "{cores}");
    let opened = content(
        &server
            .call(
                "qnx_debug_start",
                json!({"mode": "core", "program": threads, "core": core}),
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

    let stopped = content(&server.call("qnx_vm_stop", json!({})).await);
    assert_eq!(stopped["was_running"], true, "{stopped}");
    let _ = server.close().await;
}
