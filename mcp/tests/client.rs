//! The built server, started as clients start it and driven with rmcp's client, against the fake
//! qnx-mac in `tests/fake-qnx-mac` (docs/mcp.md, "Testing"). Nothing here needs QNX, docker or
//! QEMU.

pub mod support;

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use support::{Era, Launch, SERVER, Server, alive, content, eventually, is_error, read, text};

struct Fixture {
    _dir: tempfile::TempDir,
    base: PathBuf,
    root: PathBuf,
    fake_dir: PathBuf,
    qnx_mac_home: PathBuf,
    qnx_mac: PathBuf,
    home: PathBuf,
}

fn fixture() -> Fixture {
    let dir = tempfile::tempdir().unwrap();
    let base = std::fs::canonicalize(dir.path()).unwrap();
    let home = base.join("home");
    let root = home.join("project");
    let fake_dir = base.join("fake");
    let qnx_mac_home = base.join("qnx-mac-home");
    let checkout = base.join("checkout");
    for path in [&root, &fake_dir, &qnx_mac_home, &checkout.join("bin")] {
        std::fs::create_dir_all(path).unwrap();
    }
    let qnx_mac = checkout.join("bin/qnx-mac");
    std::fs::copy(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fake-qnx-mac"),
        &qnx_mac,
    )
    .unwrap();
    std::fs::write(root.join("prog"), "\x7fELF").unwrap();
    std::fs::write(root.join("app.core"), "core").unwrap();
    let source = (1..=63).fold(String::new(), |mut text, n| {
        use std::fmt::Write as _;
        writeln!(text, "source line {n}").unwrap();
        text
    });
    std::fs::write(root.join("threads.cpp"), source).unwrap();
    Fixture {
        _dir: dir,
        base,
        root,
        fake_dir,
        qnx_mac_home,
        qnx_mac,
        home,
    }
}

impl Fixture {
    fn env(&self, extra: &[(&str, &str)]) -> Vec<(String, String)> {
        let mut env: Vec<(String, String)> = vec![
            ("PATH".into(), "/usr/bin:/bin:/usr/sbin:/sbin".into()),
            ("HOME".into(), self.home.display().to_string()),
            ("FAKE_DIR".into(), self.fake_dir.display().to_string()),
            (
                "QNX_MAC_HOME".into(),
                self.qnx_mac_home.display().to_string(),
            ),
            (
                "FAKE_SOURCE".into(),
                self.root.join("threads.cpp").display().to_string(),
            ),
            ("QNX_MAC_MCP_LOG".into(), "debug".into()),
            (
                "FAKE_GOLDEN".into(),
                Path::new(env!("CARGO_MANIFEST_DIR"))
                    .join("tests/golden")
                    .display()
                    .to_string(),
            ),
        ];
        env.extend(
            extra
                .iter()
                .map(|(k, v)| ((*k).to_owned(), (*v).to_owned())),
        );
        env
    }

    fn launch(&self, args: &[&str], extra: &[(&str, &str)]) -> Launch {
        let mut all = vec![
            "serve".to_owned(),
            "--qnx-mac".into(),
            self.qnx_mac.display().to_string(),
            "--root".into(),
            self.root.display().to_string(),
        ];
        all.extend(args.iter().map(|arg| (*arg).to_owned()));
        Launch {
            program: PathBuf::from(SERVER),
            args: all,
            cwd: self.root.clone(),
            env: self.env(extra),
            era: Era::Initialize,
        }
    }

    async fn start(&self, args: &[&str], extra: &[(&str, &str)]) -> Server {
        Server::start(self.launch(args, extra)).await
    }

    /// Makes the fake's persistent VM "running", with this test process standing in for QEMU.
    fn vm_up(&self) {
        self.vm_up_with(std::process::id());
    }

    /// Makes the fake's persistent VM "running", with `pid` standing in for QEMU.
    fn vm_up_with(&self, pid: u32) {
        std::fs::write(self.fake_dir.join("vm-state"), "").unwrap();
        let state = self.qnx_mac_home.join("vm/persistent");
        std::fs::create_dir_all(&state).unwrap();
        std::fs::write(state.join("state"), format!("state=running\npid={pid}\n")).unwrap();
    }

    fn calls(&self) -> Vec<Vec<String>> {
        read(&self.fake_dir.join("calls"))
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }

    fn debug_log(&self) -> String {
        read(&self.fake_dir.join("debug.log"))
    }
}

fn session(result: &rmcp::model::CallToolResult) -> String {
    content(result)["session"]
        .as_str()
        .unwrap_or_else(|| panic!("no session in {}", text(result)))
        .to_owned()
}

// ------------------------------------------------------------------------------- tools and schemas

#[tokio::test(flavor = "multi_thread")]
async fn tools_are_listed_in_both_eras_with_schemas_and_annotations() {
    let fixture = fixture();
    for era in [Era::Initialize, Era::Discover] {
        let mut launch = fixture.launch(&[], &[]);
        launch.era = era;
        let server = Server::start(launch).await;
        let tools = server.client.list_all_tools().await.unwrap();
        assert_eq!(tools.len(), 33, "{era:?}");
        for tool in &tools {
            assert!(tool.output_schema.is_some(), "{}", tool.name);
            assert_eq!(
                tool.annotations.as_ref().and_then(|a| a.open_world_hint),
                Some(false),
                "{}",
                tool.name
            );
            assert!(
                !serde_json::to_string(tool).unwrap().contains("$ref"),
                "{}",
                tool.name
            );
        }
        let run = tools.iter().find(|tool| tool.name == "qnx_run").unwrap();
        assert_eq!(
            run.annotations.as_ref().unwrap().read_only_hint,
            Some(false)
        );
        assert_eq!(
            run.meta.as_ref().unwrap().0["anthropic/maxResultSizeChars"],
            500_000
        );
        let status = server.call("qnx_status", json!({})).await;
        assert!(!is_error(&status), "{era:?}: {}", text(&status));
        assert_eq!(content(&status)["vm"]["state"], "stopped");
        // The same JSON is in the text, for clients that read only text.
        assert_eq!(
            serde_json::from_str::<Value>(&text(&status)).unwrap(),
            content(&status)
        );
        let (status, _, log) = server.close().await;
        assert!(status.success(), "{log}");
        let protocol = if era == Era::Initialize {
            "protocol="
        } else {
            "per request"
        };
        assert!(log.contains(protocol), "{log}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn opt_in_tools_need_their_flags() {
    let fixture = fixture();
    let server = fixture
        .start(&["--allow-vm-shell", "--allow-gdb-console"], &[])
        .await;
    let names: Vec<String> = server
        .client
        .list_all_tools()
        .await
        .unwrap()
        .into_iter()
        .map(|t| t.name.into_owned())
        .collect();
    assert_eq!(names.len(), 35);
    assert!(names.contains(&"qnx_vm_shell".into()) && names.contains(&"qnx_debug_console".into()));
    assert!(!names.iter().any(|name| name.starts_with("qnx_serial_")));
    server.close().await;
    let server = fixture.start(&[], &[]).await;
    let refused = server
        .client
        .call_tool(
            rmcp::model::CallToolRequestParams::new("qnx_vm_shell")
                .with_arguments(json!({"argv": ["id"]}).as_object().unwrap().clone()),
        )
        .await;
    assert!(
        refused.is_err() || refused.as_ref().is_ok_and(is_error),
        "an unlisted tool can't be called: {refused:?}"
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn unknown_arguments_are_errors_the_model_can_read() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    let result = server.call("qnx_status", json!({"verbose": true})).await;
    assert!(is_error(&result));
    assert!(
        text(&result).contains("unknown field `verbose`"),
        "{}",
        text(&result)
    );
    let result = server
        .call("qnx_job_wait", json!({"job": "dbg_00000001"}))
        .await;
    assert!(
        is_error(&result) && text(&result).contains("not a job id"),
        "{}",
        text(&result)
    );
    server.close().await;
}

// ------------------------------------------------------------------------------- doctor and status

#[tokio::test(flavor = "multi_thread")]
async fn doctor_adds_the_server_s_checks_and_a_failure_is_an_error_with_content() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    let result = server.call("qnx_doctor", json!({})).await;
    let report = content(&result);
    let names: Vec<&str> = report["checks"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| c["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        names,
        [
            "host",
            "container-runtime",
            "mcp-binary",
            "mcp-path",
            "mcp-roots"
        ]
    );
    assert_eq!(report["checks"][4]["status"], "ok");
    server.close().await;

    let server = fixture.start(&[], &[("FAKE_DOCTOR", "fail")]).await;
    let result = server.call("qnx_doctor", json!({})).await;
    assert!(is_error(&result));
    assert_eq!(content(&result)["ok"], false);
    assert_eq!(
        content(&result)["checks"][1]["fix"],
        "start OrbStack or Docker Desktop"
    );
    server.close().await;
}

// ------------------------------------------------------------------------------- paths and builds

#[tokio::test(flavor = "multi_thread")]
async fn paths_must_be_inside_the_roots() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    let outside = server
        .call(
            "qnx_build",
            json!({"args": ["/etc/hosts", "-o", "build/x"]}),
        )
        .await;
    assert!(is_error(&outside));
    assert!(
        text(&outside).contains("outside the server's root directories"),
        "{}",
        text(&outside)
    );
    let outside = server.call("qnx_run", json!({"program": "/bin/ls"})).await;
    assert!(
        is_error(&outside) && text(&outside).contains("outside"),
        "{}",
        text(&outside)
    );
    let refused = server
        .call(
            "qnx_build",
            json!({"args": ["threads.cpp", "-fplugin=evil.so"]}),
        )
        .await;
    assert!(
        is_error(&refused) && text(&refused).contains("-fplugin=evil.so"),
        "{}",
        text(&refused)
    );
    // Inside the root, the same shapes go through.
    let built = server
        .call(
            "qnx_build",
            json!({"args": ["threads.cpp", "-g", "-O0", "-o", "build/sub/threads"]}),
        )
        .await;
    assert!(!is_error(&built), "{}", text(&built));
    let result = &content(&built)["result"];
    assert_eq!(result["ok"], true);
    assert_eq!(result["interpreter"], "/usr/lib/ldqnx-64.so.2");
    assert!(
        fixture.root.join("build/sub/threads").is_file(),
        "the output directory was created"
    );
    let build_call = fixture
        .calls()
        .into_iter()
        .find(|call| call[0] == "build")
        .unwrap();
    assert!(
        build_call.contains(&fixture.root.join("threads.cpp").display().to_string()),
        "{build_call:?}"
    );
    std::fs::write(fixture.root.join("error.c"), "").unwrap();
    let failed = server
        .call("qnx_build", json!({"args": ["error.c"], "cwd": "."}))
        .await;
    assert!(
        !is_error(&failed),
        "compiler errors are a result: {}",
        text(&failed)
    );
    assert_eq!(content(&failed)["result"]["ok"], false);
    assert!(
        content(&failed)["result"]["diagnostics"]
            .as_str()
            .unwrap()
            .contains("error:")
    );
    server.close().await;
}

// ------------------------------------------------------------------------------- runs and jobs

#[tokio::test(flavor = "multi_thread")]
async fn a_run_longer_than_its_wait_becomes_a_job_with_progress() {
    let fixture = fixture();
    let server = fixture.start(&[], &[("FAKE_RUN", "sleep:5")]).await;
    let started = server
        .call(
            "qnx_run",
            json!({"program": "prog", "args": ["a b"], "wait_seconds": 1}),
        )
        .await;
    let reply = content(&started);
    assert_eq!(reply["state"], "running", "{reply}");
    assert!(
        reply["activity"].as_str().unwrap().contains("booting QNX"),
        "{reply}"
    );
    let job = reply["job"].as_str().unwrap().to_owned();
    let waited = server
        .call("qnx_job_wait", json!({"job": job, "wait_seconds": 30}))
        .await;
    let reply = content(&waited);
    assert_eq!(reply["state"], "finished", "{reply}");
    assert_eq!(reply["result"]["stdout"], "hello from QNX\n[a b]\n");
    assert_eq!(reply["result"]["vm"], "one-shot");
    let progress = server.progress.lock().unwrap().clone();
    assert!(
        !progress.is_empty(),
        "progress notifications arrive while waiting"
    );
    assert!(
        progress.iter().all(|p| p
            .message
            .as_deref()
            .is_some_and(|m| m.contains("booting QNX"))),
        "{progress:?}"
    );
    let run = fixture
        .calls()
        .into_iter()
        .find(|call| call[0] == "run")
        .unwrap();
    assert_eq!(
        &run[1..6],
        ["--json", "--timeout", "300", "--max-output", "16384"]
    );
    assert_eq!(run.last().unwrap(), "a b");
    let status = server.call("qnx_status", json!({})).await;
    assert_eq!(content(&status)["jobs"][0]["state"], "finished");
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn run_output_is_cut_and_counted() {
    let fixture = fixture();
    let server = fixture.start(&[], &[("FAKE_RUN", "bytes:100000")]).await;
    let result = server
        .call(
            "qnx_run",
            json!({"program": "prog", "max_output_bytes": 4096}),
        )
        .await;
    let run = &content(&result)["result"];
    let stdout = run["stdout"].as_str().unwrap();
    assert!(stdout.len() <= 4096, "{}", stdout.len());
    // qnx-mac kept 4,096 of the 100,000 bytes and said how many it left out; the server reports
    // that count (its own cut is tested where it cuts, in the unit tests).
    let omitted = run["omitted_bytes"]["stdout"].as_u64().unwrap();
    assert_eq!(usize::try_from(omitted).unwrap() + stdout.len(), 100_000);
    let run_call = fixture
        .calls()
        .into_iter()
        .find(|call| call[0] == "run")
        .unwrap();
    assert!(
        run_call
            .windows(2)
            .any(|pair| pair == ["--max-output", "4096"]),
        "{run_call:?}"
    );
    let refused = server
        .call(
            "qnx_run",
            json!({"program": "prog", "max_output_bytes": 10}),
        )
        .await;
    assert!(
        is_error(&refused) && text(&refused).contains("max_output_bytes"),
        "{}",
        text(&refused)
    );
    server.close().await;
}

// ------------------------------------------------------------------------------------------ traces

#[tokio::test(flavor = "multi_thread")]
async fn a_trace_is_a_job_and_its_file_can_be_queried() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    // Only the persistent VM records traces.
    let no_vm = server.call("qnx_trace", json!({"program": "prog"})).await;
    assert!(
        is_error(&no_vm) && text(&no_vm).contains("qnx_vm_start"),
        "{}",
        text(&no_vm)
    );
    fixture.vm_up();
    for (params, why) in [
        (json!({}), "a program, or seconds alone"),
        (json!({"seconds": 0.05}), "seconds below 0.1"),
        (json!({"seconds": 601}), "seconds above 600"),
        (json!({"program": "prog", "max_mb": 0}), "max_mb 0"),
        (
            json!({"program": "prog", "max_mb": 513}),
            "max_mb above 512",
        ),
        (
            json!({"program": "prog", "ring": true, "max_mb": 385}),
            "a ring above 384 MB",
        ),
        (
            json!({"seconds": 1, "args": ["x"]}),
            "args without a program",
        ),
        (
            json!({"program": "prog", "output": "/tmp/t.json"}),
            "an output outside the roots",
        ),
        (
            json!({"program": "prog", "output": "."}),
            "a directory as the output",
        ),
        (
            json!({"program": "prog", "bogus": 1}),
            "an unknown parameter",
        ),
    ] {
        let refused = server.call("qnx_trace", params).await;
        assert!(is_error(&refused), "{why} was taken: {}", text(&refused));
    }

    let traced = server
        .call(
            "qnx_trace",
            json!({"program": "prog", "args": ["a b"], "fast": true, "interrupts": false}),
        )
        .await;
    assert!(!is_error(&traced), "{}", text(&traced));
    let reply = content(&traced);
    assert_eq!(reply["kind"], "trace", "{reply}");
    assert_eq!(reply["state"], "finished", "{reply}");
    let result = &reply["result"];
    assert_eq!(result["exit_code"], 0);
    assert_eq!(result["stdout"], "hello from QNX\n[a b]\n");
    let trace = &result["trace"];
    let path = fixture.root.join("prog-trace.json");
    assert_eq!(
        trace["path"],
        path.display().to_string(),
        "next to the program"
    );
    assert_eq!(trace["timing"], "emulated");
    assert_eq!(trace["process"]["name"], "probe");
    assert_eq!(
        trace["process"]["threads"][2]["longest_blocked"]["state"],
        "MUTEX"
    );
    assert_eq!(trace["user_events"][0]["text"], "probe: start");
    let call = fixture
        .calls()
        .into_iter()
        .find(|call| call[0] == "trace")
        .unwrap();
    assert_eq!(
        &call[1..12],
        [
            "--json",
            "--timeout",
            "300",
            "--max-output",
            "16384",
            "--max-mb",
            "64",
            "--output",
            &path.display().to_string(),
            "--fast",
            "--no-interrupts"
        ]
    );
    assert_eq!(call.last().unwrap(), "a b");

    // The query reads the file: a thread's states, a window, kinds, the limit.
    let path = path.display().to_string();
    let high = server
        .call(
            "qnx_trace_query",
            json!({"trace": path, "pid": 8200, "tid": 3, "kinds": ["state"]}),
        )
        .await;
    assert!(!is_error(&high), "{}", text(&high));
    let high_content = content(&high);
    let names: Vec<&str> = high_content["slices"]
        .as_array()
        .unwrap()
        .iter()
        .map(|slice| slice["name"].as_str().unwrap())
        .collect();
    // Thread id 3 is two threads: high-30, then shortlived, which QNX gave the id once high-30 ended.
    assert_eq!(
        names,
        [
            "READY 30",
            "RUNNING 30",
            "MUTEX 30",
            "READY 30",
            "RUNNING 30",
            "RUNNING 30",
            "READY 10",
            "RUNNING 10",
            "NANOSLEEP 15",
            "RUNNING 15"
        ]
    );
    let later = &high_content["slices"][6];
    assert_eq!(
        (&later["tid"], &later["track"], &later["thread"]),
        (&json!(3), &json!(1_000_003), &json!("shortlived (tid 3)"))
    );
    let mutex = &content(&high)["slices"][2];
    assert_eq!(mutex["thread"], "high-30");
    assert_eq!(mutex["seconds"], 0.000769);
    assert_eq!(mutex["kind"], "state");
    assert_eq!(content(&high)["timing"], "emulated");
    let window = server
        .call(
            "qnx_trace_query",
            json!({"trace": path, "kinds": ["user"], "from_seconds": 0.0005, "to_seconds": 0.0018}),
        )
        .await;
    let window_content = content(&window);
    let users: Vec<&str> = window_content["slices"]
        .as_array()
        .unwrap()
        .iter()
        .map(|slice| slice["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        users,
        [
            "user 1: low: has the lock",
            "user 2: low: releasing",
            "user 3: 7, 42"
        ]
    );
    let limited = server
        .call("qnx_trace_query", json!({"trace": path, "max_slices": 3}))
        .await;
    assert_eq!(content(&limited)["slices"].as_array().unwrap().len(), 3);
    assert!(content(&limited)["omitted"].as_u64().unwrap() > 50);
    for (params, why) in [
        (json!({"trace": path, "tid": 3}), "tid without pid"),
        (
            json!({"trace": path, "max_slices": 501}),
            "more than 500 slices",
        ),
        (
            json!({"trace": path, "kinds": ["bogus"]}),
            "an unknown kind",
        ),
        (json!({"trace": "/etc/hosts"}), "a file outside the roots"),
        (json!({"trace": "threads.cpp"}), "a file that isn't a trace"),
    ] {
        let refused = server.call("qnx_trace_query", params).await;
        assert!(is_error(&refused), "{why} was taken: {}", text(&refused));
    }

    // The whole system, for seconds.
    let system = server.call("qnx_trace", json!({"seconds": 1.5})).await;
    let result = &content(&system)["result"];
    assert!(result["trace"]["process"].is_null(), "{result}");
    assert_eq!(result["trace"]["processes"][0]["name"], "probe");
    assert_eq!(
        result["trace"]["path"],
        fixture.root.join("qnx-trace.json").display().to_string()
    );
    let call = fixture
        .calls()
        .into_iter()
        .rfind(|call| call[0] == "trace")
        .unwrap();
    assert!(
        call.windows(2).any(|pair| pair == ["--seconds", "1.5"]),
        "{call:?}"
    );

    // Another tracelogger in the VM: qnx-mac's refusal is the result, a failed call.
    server.close().await;
    let server = fixture.start(&[], &[("FAKE_TRACE", "busy")]).await;
    let busy = server.call("qnx_trace", json!({"program": "prog"})).await;
    assert!(is_error(&busy), "{}", text(&busy));
    assert_eq!(content(&busy)["result"]["exit_code"], 126);
    assert!(content(&busy)["result"]["trace"].is_null());
    assert!(
        content(&busy)["result"]["error"]
            .as_str()
            .unwrap()
            .contains("only one trace")
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn an_exported_qnx_mac_coverage_never_reaches_qnx_mac() {
    let fixture = fixture();
    let server = fixture
        .start(&[], &[("QNX_MAC_COVERAGE", "/somewhere/qnx-coverage")])
        .await;
    let ran = server.call("qnx_run", json!({"program": "prog"})).await;
    assert!(!is_error(&ran), "{}", text(&ran));
    let covered = server
        .call("qnx_run", json!({"program": "prog", "coverage": true}))
        .await;
    assert!(!is_error(&covered), "{}", text(&covered));
    let seen = read(&fixture.fake_dir.join("coverage-env"));
    assert!(
        !seen.is_empty() && seen.lines().all(|line| line == "(unset)"),
        "{seen}"
    );
    let runs: Vec<Vec<String>> = fixture
        .calls()
        .into_iter()
        .filter(|call| call[0] == "run")
        .collect();
    assert_eq!(runs.len(), 2, "{runs:?}");
    assert!(
        !runs[0].iter().any(|arg| arg.starts_with("--coverage")),
        "{runs:?}"
    );
    assert!(
        runs[1].iter().any(|arg| arg.starts_with("--coverage=")),
        "{runs:?}"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn env_reaches_qnx_mac_as_env_options_and_bad_names_are_refused() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    let ran = server
        .call(
            "qnx_run",
            json!({"program": "prog", "args": ["a"], "env": {"RUST_BACKTRACE": "1", "A_B": "two words\n\"q\""}}),
        )
        .await;
    assert!(!is_error(&ran), "{}", text(&ran));
    let run = fixture
        .calls()
        .into_iter()
        .find(|call| call[0] == "run")
        .unwrap();
    let program = fixture.root.join("prog").display().to_string();
    let at = run.iter().position(|arg| *arg == program).unwrap();
    assert_eq!(
        &run[at - 4..],
        [
            "--env",
            "A_B=two words\n\"q\"",
            "--env",
            "RUST_BACKTRACE=1",
            &program,
            "a"
        ],
        "{run:?}"
    );
    for (env, says) in [
        (json!({"1X": "y"}), "isn't one QNX's shell can set"),
        (json!({"A-B": "y"}), "letters, digits and _"),
        (json!({"A": "a\u{0}b"}), "NUL"),
        (json!({"A": "x".repeat(4097)}), "at most 4096"),
    ] {
        let refused = server
            .call("qnx_run", json!({"program": "prog", "env": env}))
            .await;
        assert!(
            is_error(&refused) && text(&refused).contains(says),
            "{env}: {}",
            text(&refused)
        );
    }
    let many: serde_json::Map<String, Value> =
        (0..65).map(|i| (format!("V{i}"), json!(""))).collect();
    let refused = server
        .call("qnx_run", json!({"program": "prog", "env": many}))
        .await;
    assert!(
        is_error(&refused) && text(&refused).contains("at most 64"),
        "{}",
        text(&refused)
    );
    assert_eq!(
        fixture
            .calls()
            .iter()
            .filter(|call| call[0] == "run")
            .count(),
        1,
        "nothing refused reached qnx-mac"
    );

    // A launched debug session gets them too, before the program; an attach can't.
    fixture.vm_up();
    let started = server
        .call(
            "qnx_debug_start",
            json!({"program": "prog", "env": {"RUST_LOG": "debug"}, "wait_seconds": 30}),
        )
        .await;
    assert!(!is_error(&started), "{}", text(&started));
    let debug_call = fixture
        .calls()
        .into_iter()
        .find(|call| call[0] == "debug")
        .unwrap();
    assert_eq!(
        debug_call,
        [
            "debug",
            "--interpreter",
            "mi2",
            "--env",
            "RUST_LOG=debug",
            &program
        ]
    );
    let stopped = server
        .call("qnx_debug_stop", json!({"session": session(&started)}))
        .await;
    assert!(!is_error(&stopped), "{}", text(&stopped));
    let refused = server
        .call(
            "qnx_debug_start",
            json!({"program": "prog", "mode": "attach", "pid": 12, "env": {"A": "1"}}),
        )
        .await;
    assert!(
        is_error(&refused) && text(&refused).contains("env is for a launched program"),
        "{}",
        text(&refused)
    );
    let refused = server
        .call(
            "qnx_debug_start",
            json!({"program": "prog", "env": {"9": "1"}}),
        )
        .await;
    assert!(
        is_error(&refused) && text(&refused).contains("\"9\""),
        "{}",
        text(&refused)
    );
    server.close().await;
}

// ------------------------------------------------------------------------------------------ cargo

/// A cargo project in the fixture's root, in `dir`.
fn cargo_project(fixture: &Fixture, dir: &str) -> PathBuf {
    let project = fixture.root.join(dir);
    std::fs::create_dir_all(&project).unwrap();
    std::fs::write(project.join("Cargo.toml"), "[package]\nname = \"app\"\n").unwrap();
    project
}

#[tokio::test(flavor = "multi_thread")]
async fn memcheck_reaches_qnx_mac_and_its_findings_come_back() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    // Off by default: no --memcheck, and the result's memcheck is null.
    let plain = server.call("qnx_run", json!({"program": "prog"})).await;
    assert!(!is_error(&plain), "{}", text(&plain));
    assert!(content(&plain)["result"]["memcheck"].is_null());
    let runs = |fixture: &Fixture| -> Vec<Vec<String>> {
        fixture
            .calls()
            .into_iter()
            .filter(|call| call[0] == "run")
            .collect()
    };
    assert!(
        !runs(&fixture)[0]
            .iter()
            .any(|arg| arg.starts_with("--memcheck")),
        "{:?}",
        runs(&fixture)
    );
    let checked = server
        .call(
            "qnx_run",
            json!({"program": "prog", "memcheck": "report", "memcheck_stacks": true, "memcheck_status": 3}),
        )
        .await;
    assert!(!is_error(&checked), "{}", text(&checked));
    let run = runs(&fixture).pop().unwrap();
    let program = fixture.root.join("prog").display().to_string();
    let at = run.iter().position(|arg| *arg == program).unwrap();
    assert_eq!(
        &run[at - 4..at],
        ["--memcheck", "--memcheck-stacks", "--memcheck-status", "3"],
        "{run:?}"
    );
    let result = &content(&checked)["result"];
    assert_eq!(result["exit_code"], 3, "{result}");
    assert_eq!(result["memcheck"]["status_applied"], true);
    assert_eq!(result["memcheck"]["error_count"], 1);
    assert_eq!(result["memcheck"]["errors"][0]["function"], "memset");
    assert_eq!(result["memcheck"]["leaks"][0]["allocated_by"], "malloc");
    assert_eq!(result["memcheck"]["tool"], "librcheck");
    assert_eq!(result["ubsan"][0]["line"], 3);
    let aborted = server
        .call("qnx_run", json!({"program": "prog", "memcheck": "abort"}))
        .await;
    assert_eq!(content(&aborted)["result"]["memcheck"]["mode"], "abort");
    let run = runs(&fixture).pop().unwrap();
    assert!(run.iter().any(|arg| arg == "--memcheck=abort"), "{run:?}");
    // What can't be passed is refused, before qnx-mac runs.
    let before = runs(&fixture).len();
    for (params, says) in [
        (
            json!({"program": "prog", "memcheck_stacks": true}),
            "need memcheck",
        ),
        (
            json!({"program": "prog", "memcheck_status": 3}),
            "need memcheck",
        ),
        (
            json!({"program": "prog", "memcheck": "report", "memcheck_status": 124}),
            "124 to 126 are qnx-mac's own",
        ),
        (
            json!({"program": "prog", "memcheck": "report", "memcheck_status": 0}),
            "124 to 126 are qnx-mac's own",
        ),
    ] {
        let refused = server.call("qnx_run", params.clone()).await;
        assert!(
            is_error(&refused) && text(&refused).contains(says),
            "{params}: {}",
            text(&refused)
        );
    }
    let refused = server
        .call(
            "qnx_run",
            json!({"program": "prog", "memcheck": "valgrind"}),
        )
        .await;
    assert!(is_error(&refused), "{}", text(&refused));
    assert_eq!(runs(&fixture).len(), before);
    // qnx_cargo_test: the same options, each run's findings and their sum.
    cargo_project(&fixture, "app");
    let tested = server
        .call(
            "qnx_cargo_test",
            json!({"cwd": "app", "memcheck": "report", "memcheck_status": 7}),
        )
        .await;
    assert!(!is_error(&tested), "{}", text(&tested));
    let call = fixture
        .calls()
        .into_iter()
        .find(|call| call[0] == "cargo")
        .unwrap();
    let test_at = call.iter().position(|arg| arg == "test").unwrap();
    assert_eq!(
        &call[test_at - 3..test_at],
        ["--memcheck", "--memcheck-status", "7"],
        "{call:?}"
    );
    let result = &content(&tested)["result"];
    assert_eq!(result["exit_code"], 7, "{result}");
    assert_eq!(result["memcheck"]["leak_count"], 1);
    assert_eq!(
        result["memcheck"]["programs_with_findings"][0],
        result["runs"][0]["program"]
    );
    assert_eq!(result["runs"][0]["memcheck"]["error_count"], 1);
    // leaks: --memcheck=leaks.
    let leaks = server
        .call("qnx_run", json!({"program": "prog", "memcheck": "leaks"}))
        .await;
    assert_eq!(content(&leaks)["result"]["memcheck"]["mode"], "leaks");
    let run = runs(&fixture).pop().unwrap();
    assert!(run.iter().any(|arg| arg == "--memcheck=leaks"), "{run:?}");
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_crash_under_memcheck_says_its_signal() {
    let fixture = fixture();
    let server = fixture.start(&[], &[("FAKE_MEMCHECK", "crash")]).await;
    let crashed = server
        .call("qnx_run", json!({"program": "prog", "memcheck": "report"}))
        .await;
    assert!(!is_error(&crashed), "{}", text(&crashed));
    let result = &content(&crashed)["result"];
    assert_eq!(result["exit_code"], 139, "{result}");
    assert_eq!(result["signal"], "SIGSEGV");
    assert_eq!(result["signal_source"], "memcheck");
    let memcheck = &result["memcheck"];
    assert_eq!(memcheck["signal"], "SIGSEGV");
    assert_eq!(memcheck["ended_by_signal"], "SIGABRT");
    assert_eq!(memcheck["errors"][0]["code"], 15);
    assert_eq!(memcheck["internal_error_count"], 1);
    assert_eq!(memcheck["complete"], false);
    assert!(
        memcheck["incomplete_reason"]
            .as_str()
            .unwrap()
            .contains("SIGSEGV")
    );
    // Small enough to be returned whole: nothing said about what was left out.
    assert!(memcheck.get("server_omitted").is_none(), "{memcheck}");
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn memcheck_findings_are_listed_in_part_in_a_small_result() {
    let fixture = fixture();
    let server = fixture.start(&[], &[("FAKE_MEMCHECK", "many")]).await;
    let checked = server
        .call("qnx_run", json!({"program": "prog", "memcheck": "report"}))
        .await;
    assert!(!is_error(&checked), "{}", text(&checked));
    let memcheck = &content(&checked)["result"]["memcheck"];
    // qnx-mac listed 100 errors and 100 leaks of 20 frames: the server keeps 16 errors of 8.
    let errors = memcheck["errors"].as_array().unwrap();
    assert_eq!(errors.len(), 16, "{memcheck}");
    assert!(
        errors
            .iter()
            .all(|error| error["stack"].as_array().unwrap().len() == 8)
    );
    assert_eq!(memcheck["leaks"], json!([]));
    assert_eq!(
        memcheck["server_omitted"],
        json!({"errors": 84, "leaks": 100, "frames": 16 * 12})
    );
    // The counts are of all the findings.
    assert_eq!(
        (
            memcheck["error_count"].as_u64(),
            memcheck["leak_count"].as_u64()
        ),
        (Some(150), Some(150))
    );
    assert!(serde_json::to_vec(memcheck).unwrap().len() < 32 * 1024);
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_cargo_build_is_a_job_with_the_programs_built() {
    let fixture = fixture();
    let project = cargo_project(&fixture, "app");
    let server = fixture.start(&[], &[]).await;
    let built = server
        .call(
            "qnx_cargo_build",
            json!({"cwd": "app", "release": true, "package": "app", "features": ["serde/derive", "tls"], "no_default_features": true}),
        )
        .await;
    assert!(!is_error(&built), "{}", text(&built));
    let reply = content(&built);
    assert_eq!(reply["kind"], "cargo_build", "{reply}");
    assert_eq!(reply["state"], "finished", "{reply}");
    let result = &reply["result"];
    assert_eq!(result["ok"], true);
    assert_eq!(result["toolchain"], "stable");
    assert_eq!(result["bootstrap"], true);
    assert_eq!(
        result["artifacts"][0]["path"],
        project
            .join("target/aarch64-unknown-qnx/release/app")
            .display()
            .to_string()
    );
    assert_eq!(
        result["artifacts"][0]["interpreter"],
        "/usr/lib/ldqnx-64.so.2"
    );
    let call = fixture
        .calls()
        .into_iter()
        .find(|call| call[0] == "cargo")
        .unwrap();
    let manifest = project.join("Cargo.toml").display().to_string();
    assert_eq!(
        call,
        [
            "cargo",
            "--json",
            "build",
            "--manifest-path",
            &manifest,
            "--release",
            "--package",
            "app",
            "--features",
            "serde/derive,tls",
            "--no-default-features"
        ]
    );
    let status = server.call("qnx_status", json!({})).await;
    assert_eq!(content(&status)["jobs"][0]["kind"], "cargo_build");

    // Compiler errors are a result; qnx-mac's refusal (no rust-src) is a failed operation.
    server.close().await;
    let server = fixture.start(&[], &[("FAKE_CARGO", "error")]).await;
    let failed = server.call("qnx_cargo_build", json!({"cwd": "app"})).await;
    assert!(!is_error(&failed), "{}", text(&failed));
    assert_eq!(content(&failed)["result"]["exit_code"], 101);
    assert!(
        content(&failed)["result"]["diagnostics"]
            .as_str()
            .unwrap()
            .contains("E0425")
    );
    server.close().await;
    let server = fixture.start(&[], &[("FAKE_CARGO", "refuse")]).await;
    let refused = server.call("qnx_cargo_build", json!({"cwd": "app"})).await;
    assert!(is_error(&refused), "{}", text(&refused));
    assert_eq!(content(&refused)["result"]["exit_code"], 126);
    assert!(
        content(&refused)["result"]["error"]
            .as_str()
            .unwrap()
            .contains("rustup component add rust-src"),
        "{}",
        text(&refused)
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn cargo_parameters_are_fields_never_options() {
    let fixture = fixture();
    cargo_project(&fixture, "app");
    std::fs::create_dir_all(fixture.root.join("empty")).unwrap();
    let server = fixture.start(&[], &[]).await;
    for (params, says) in [
        (
            json!({"cwd": "app", "package": "--config=x"}),
            "isn't a cargo name",
        ),
        (
            json!({"cwd": "app", "features": ["-Zunstable-options"]}),
            "isn't a cargo name",
        ),
        (
            json!({"cwd": "app", "release": true, "profile": "abort"}),
            "can't be given together",
        ),
        (json!({"cwd": "empty"}), "has no Cargo.toml"),
        (json!({"cwd": "/etc"}), "outside"),
        (json!({"cwd": "app", "args": ["--config"]}), "unknown field"),
    ] {
        let refused = server.call("qnx_cargo_build", params.clone()).await;
        assert!(
            is_error(&refused) && text(&refused).contains(says),
            "{params}: {}",
            text(&refused)
        );
    }
    for (params, says) in [
        (
            json!({"cwd": "app", "filter": "--include-ignored"}),
            "can't start with -",
        ),
        (json!({"cwd": "app", "test": "a b"}), "isn't a cargo name"),
        (
            json!({"cwd": "app", "env": {"1": "x"}}),
            "isn't one QNX's shell can set",
        ),
        (
            json!({"cwd": "app", "timeout_seconds": 0}),
            "timeout_seconds",
        ),
    ] {
        let refused = server.call("qnx_cargo_test", params.clone()).await;
        assert!(
            is_error(&refused) && text(&refused).contains(says),
            "{params}: {}",
            text(&refused)
        );
    }
    assert!(
        !fixture.calls().iter().any(|call| call[0] == "cargo"),
        "nothing refused reached qnx-mac"
    );
    // The same project, with good fields, goes through.
    let built = server
        .call("qnx_cargo_build", json!({"cwd": "app", "profile": "abort"}))
        .await;
    assert!(!is_error(&built), "{}", text(&built));
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_cargo_test_runs_on_qnx_with_counts_and_cut_output() {
    let fixture = fixture();
    let project = cargo_project(&fixture, "app");
    let server = fixture.start(&[], &[("FAKE_CARGO", "testfail")]).await;
    let tested = server
        .call(
            "qnx_cargo_test",
            json!({"cwd": "app", "test": "integration", "filter": "tests::adds", "env": {"RUST_BACKTRACE": "1"},
                   "timeout_seconds": 600, "max_output_bytes": 2048}),
        )
        .await;
    assert!(
        !is_error(&tested),
        "a failed test is a result: {}",
        text(&tested)
    );
    let reply = content(&tested);
    assert_eq!(reply["kind"], "cargo_test");
    let result = &reply["result"];
    assert_eq!(result["exit_code"], 101);
    assert_eq!(result["tests"][0]["failed"], 1);
    assert_eq!(result["tests"][0]["passed"], 1);
    assert_eq!(result["tests"][1]["doctests"], "app");
    assert_eq!(result["runs"][0]["exit_code"], 101);
    assert_eq!(result["runs"][0]["args"], json!(["tests::adds"]));
    assert!(
        result["runs"][0]["stdout"]
            .as_str()
            .unwrap()
            .contains("test fails ... FAILED")
    );
    assert!(
        result["output"]
            .as_str()
            .unwrap()
            .contains("src/lib.rs - add")
    );
    let call = fixture
        .calls()
        .into_iter()
        .find(|call| call[0] == "cargo")
        .unwrap();
    let manifest = project.join("Cargo.toml").display().to_string();
    assert_eq!(
        call,
        [
            "cargo",
            "--json",
            "--timeout",
            "600",
            "--max-output",
            "2048",
            "--env",
            "RUST_BACKTRACE=1",
            "test",
            "--manifest-path",
            &manifest,
            "--no-fail-fast",
            "--test",
            "integration",
            "--",
            "tests::adds"
        ]
    );
    server.close().await;
    // A test that prints a lot: qnx-mac cut it to max_output_bytes, and the server keeps it within
    // that and reports the count.
    let server = fixture.start(&[], &[("FAKE_CARGO", "big")]).await;
    let tested = server
        .call(
            "qnx_cargo_test",
            json!({"cwd": "app", "max_output_bytes": 4096}),
        )
        .await;
    let run = &content(&tested)["result"]["runs"][0];
    assert!(run["stdout"].as_str().unwrap().len() <= 4096, "{run}");
    assert!(
        run["omitted_bytes"]["stdout"].as_u64().unwrap() > 90_000,
        "{run}"
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_crash_is_a_result_and_qnx_mac_s_failure_is_an_error() {
    let fixture = fixture();
    let server = fixture.start(&[], &[("FAKE_RUN", "exit:139")]).await;
    let crashed = server.call("qnx_run", json!({"program": "prog"})).await;
    assert!(!is_error(&crashed));
    assert_eq!(content(&crashed)["result"]["signal"], "SIGSEGV");
    assert_eq!(content(&crashed)["result"]["ok"], false);
    server.close().await;
    let server = fixture.start(&[], &[("FAKE_RUN", "fail:125")]).await;
    let failed = server.call("qnx_run", json!({"program": "prog"})).await;
    assert!(is_error(&failed));
    assert_eq!(content(&failed)["result"]["exit_code"], 125);
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn cancelling_a_run_call_cancels_its_job() {
    let fixture = fixture();
    let server = fixture.start(&[], &[("FAKE_RUN", "sleep:30")]).await;
    let call = server
        .start_call("qnx_run", json!({"program": "prog", "wait_seconds": 40}))
        .await;
    assert!(
        eventually(Duration::from_secs(5), || fixture
            .fake_dir
            .join("run-pid")
            .exists())
        .await
    );
    call.cancel(Some("test".into())).await.unwrap();
    assert!(
        eventually(Duration::from_secs(10), || fixture
            .fake_dir
            .join("run-got-term")
            .exists())
        .await,
        "qnx-mac got SIGTERM"
    );
    let status = server.call("qnx_status", json!({})).await;
    assert_eq!(content(&status)["jobs"][0]["state"], "cancelled");
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_cancelled_wait_leaves_the_job_running_and_job_cancel_stops_it() {
    let fixture = fixture();
    let server = fixture.start(&[], &[("FAKE_RUN", "sleep:30")]).await;
    let started = server
        .call("qnx_run", json!({"program": "prog", "wait_seconds": 0}))
        .await;
    let job = content(&started)["job"].as_str().unwrap().to_owned();
    let wait = server
        .start_call("qnx_job_wait", json!({"job": job, "wait_seconds": 30}))
        .await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    wait.cancel(None).await.unwrap();
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(
        !fixture.fake_dir.join("run-got-term").exists(),
        "the job goes on"
    );
    let job_now = server
        .call("qnx_job_wait", json!({"job": job, "wait_seconds": 1}))
        .await;
    assert_eq!(content(&job_now)["state"], "running");
    let cancelled = server.call("qnx_job_cancel", json!({"job": job})).await;
    let reply = content(&cancelled);
    assert_eq!(reply["state"], "cancelled", "{reply}");
    assert_eq!(reply["result"]["exit_code"], 143);
    assert_eq!(
        reply["result"]["stdout"], "started\n",
        "qnx-mac's output so far is kept"
    );
    assert!(fixture.fake_dir.join("run-got-term").exists());
    let unknown = server
        .call("qnx_job_wait", json!({"job": "job_00000000"}))
        .await;
    assert!(
        is_error(&unknown) && text(&unknown).contains("There is no job"),
        "{}",
        text(&unknown)
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn runs_in_the_vm_are_limited_by_max_runs() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture
        .start(&["--max-runs", "1"], &[("FAKE_RUN", "sleep:3")])
        .await;
    let first = server
        .call("qnx_run", json!({"program": "prog", "wait_seconds": 0}))
        .await;
    assert_eq!(content(&first)["state"], "running");
    let second = server
        .call("qnx_run", json!({"program": "prog", "wait_seconds": 0}))
        .await;
    assert!(
        is_error(&second) && text(&second).contains("1 runs are already going"),
        "{}",
        text(&second)
    );
    let job = content(&first)["job"].as_str().unwrap().to_owned();
    let done = server.call("qnx_job_wait", json!({"job": job})).await;
    assert_eq!(content(&done)["result"]["vm"], "persistent");
    let third = server
        .call("qnx_run", json!({"program": "prog", "wait_seconds": 0}))
        .await;
    assert!(
        !is_error(&third),
        "the slot is free again: {}",
        text(&third)
    );
    server.close().await;
}

// ------------------------------------------------------------------------------- the VM

#[tokio::test(flavor = "multi_thread")]
async fn the_vm_starts_stops_and_shows_its_processes() {
    let fixture = fixture();
    let server = fixture
        .start(&["--allow-vm-shell"], &[("FAKE_VM_ACTIVE", "2")])
        .await;
    let refused = server.call("qnx_vm_processes", json!({})).await;
    assert!(
        is_error(&refused) && text(&refused).contains("qnx_vm_start"),
        "{}",
        text(&refused)
    );
    let shell_refused = server
        .call("qnx_vm_shell", json!({"argv": ["echo", "hi"]}))
        .await;
    assert!(is_error(&shell_refused));
    let started = server.call("qnx_vm_start", json!({})).await;
    let reply = content(&started);
    assert_eq!(reply["state"], "finished", "{reply}");
    assert_eq!(reply["result"]["state"], "running");
    assert!(
        reply["result"].get("ssh_key").is_none(),
        "the VM's key path stays out"
    );
    let processes = server
        .call("qnx_vm_processes", json!({"filter": "threads"}))
        .await;
    assert_eq!(
        content(&processes)["processes"],
        json!([{"pid": 245782, "arguments": "/tmp/qnx-mac-1a2b/threads wait"}])
    );
    let shell = server
        .call("qnx_vm_shell", json!({"argv": ["echo", "two words"]}))
        .await;
    assert_eq!(content(&shell)["stdout"], "[echo]\n[two words]\n");
    assert_eq!(content(&shell)["stderr"], "to stderr\n");
    assert_eq!(content(&shell)["exit_code"], 0);
    let slow = server
        .call(
            "qnx_vm_shell",
            json!({"argv": ["sleep", "30"], "timeout_seconds": 1}),
        )
        .await;
    assert_eq!(content(&slow)["timed_out"], true);
    assert_eq!(content(&slow)["stdout"], "sleeping\n");
    assert!(
        fixture.fake_dir.join("shell-got-term").exists(),
        "the local command was stopped"
    );
    let stopped = server.call("qnx_vm_stop", json!({})).await;
    assert_eq!(content(&stopped)["was_running"], true);
    assert_eq!(content(&stopped)["active_sessions"], 2, "qnx-mac's count");
    let status = server.call("qnx_status", json!({})).await;
    assert_eq!(content(&status)["vm"]["state"], "stopped");
    server.close().await;
}

// ------------------------------------------------------------------------------- system log

#[tokio::test(flavor = "multi_thread")]
async fn the_system_log_is_read_with_qnx_mac_log_and_its_filters() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    let tools = server.client.list_all_tools().await.unwrap();
    let tool = tools.iter().find(|tool| tool.name == "qnx_log").unwrap();
    assert_eq!(
        tool.annotations.as_ref().unwrap().read_only_hint,
        Some(true)
    );
    // No follow mode: a bounded wait only.
    let schema = serde_json::to_string(&tool.input_schema).unwrap();
    assert!(!schema.contains("follow"), "{schema}");

    // Without the persistent VM: qnx-mac's error, as a failed result.
    let refused = server.call("qnx_log", json!({})).await;
    assert!(is_error(&refused), "{}", text(&refused));
    assert!(
        content(&refused)["error"]
            .as_str()
            .unwrap()
            .contains("qnx-mac vm start"),
        "{}",
        content(&refused)
    );

    fixture.vm_up();
    let read = server
        .call(
            "qnx_log",
            json!({"program": ["io-sock"], "buffer_set": ["logprobe"], "pid": [143372],
                   "severity": "warning", "lines": 3}),
        )
        .await;
    assert!(!is_error(&read), "{}", text(&read));
    let result = content(&read);
    assert_eq!(result["ok"], true);
    assert_eq!(result["entries"].as_array().unwrap().len(), 3, "{result}");
    // A message whose second line imitates another process's entry is one entry, of its writer's.
    assert_eq!(result["entries"][1]["buffer_set"], "logforge");
    assert!(
        result["entries"][1]["message"]
            .as_str()
            .unwrap()
            .starts_with("REC forge2\n"),
        "{result}"
    );
    assert_eq!(result["messages_cut"], 0);
    let call = fixture.calls().last().unwrap().clone();
    assert_eq!(
        call,
        [
            "log",
            "--json",
            "--lines",
            "3",
            "--program",
            "io-sock",
            "--buffer-set",
            "logprobe",
            "--pid",
            "143372",
            "--severity",
            "warning"
        ]
    );
    let waited = server.call("qnx_log", json!({"wait_seconds": 2})).await;
    assert_eq!(content(&waited)["new_entries"], 0, "{}", text(&waited));
    assert_eq!(
        fixture.calls().last().unwrap()[4..],
        ["--wait".to_owned(), "2".to_owned()]
    );

    // Refused before qnx-mac runs: a severity it doesn't know, too many lines, a long wait, a name
    // with a space, a follow.
    let before = fixture.calls().len();
    for params in [
        json!({"severity": "loud"}),
        json!({"lines": 101}),
        json!({"lines": 0}),
        json!({"wait_seconds": 41}),
        json!({"program": ["a b"]}),
        json!({"pid": [0]}),
        json!({"follow": true}),
    ] {
        let refused = server.call("qnx_log", params.clone()).await;
        assert!(is_error(&refused), "{params} was taken");
    }
    assert_eq!(fixture.calls().len(), before);
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn log_results_stay_small() {
    let fixture = fixture();
    let server = fixture.start(&[], &[("FAKE_LOG", "many")]).await;
    fixture.vm_up();
    let read = server.call("qnx_log", json!({"lines": 100})).await;
    let result = content(&read);
    // qnx-mac gave 100 entries of 3,000-byte messages: each is cut to 512 bytes, and counted, and
    // the newest whose JSON fits in 48 KiB are kept, so that the result stays within Claude Code's
    // 25,000 tokens.
    let kept = result["entries"].as_array().unwrap().len();
    assert!((60..100).contains(&kept), "{kept}");
    assert_eq!(result["messages_cut"].as_u64(), Some(100));
    assert!(text(&read).len() < 52 * 1024, "{}", text(&read).len());
    assert!(
        result["entries"]
            .as_array()
            .unwrap()
            .iter()
            .all(|entry| entry["message"].as_str().unwrap().len() <= 512)
    );
    assert_eq!(
        (
            result["matched"].as_u64(),
            result["omitted"].as_u64(),
            result["server_omitted"].as_u64()
        ),
        (
            Some(300),
            Some(300 - u64::try_from(kept).unwrap()),
            Some(100 - u64::try_from(kept).unwrap())
        )
    );
    assert_eq!(
        result["entries"][kept - 1]["code"],
        100,
        "the newest are kept"
    );
    server.close().await;

    // Messages of control characters, 6 bytes of JSON each: the cap is on the JSON's size, so the
    // result stays as small (it was over 300 KB).
    let server = fixture.start(&[], &[("FAKE_LOG", "controls")]).await;
    let read = server.call("qnx_log", json!({"lines": 100})).await;
    let result = content(&read);
    let kept = result["entries"].as_array().unwrap().len();
    assert_eq!(kept, 15, "{}", text(&read).len());
    assert!(text(&read).len() < 52 * 1024, "{}", text(&read).len());
    assert_eq!(result["server_omitted"].as_u64(), Some(85));
    let ran = server
        .call("qnx_run", json!({"program": "prog", "log": true}))
        .await;
    let log = &content(&ran)["result"]["log"];
    assert_eq!(log["entries"].as_array().unwrap().len(), 5, "{log}");
    assert_eq!(
        (log["omitted"].as_u64(), log["server_omitted"].as_u64()),
        (Some(45), Some(45))
    );
    assert!(
        log.to_string().len() < 17 * 1024,
        "{}",
        log.to_string().len()
    );
    server.close().await;
    let server = fixture.start(&[], &[("FAKE_LOG", "many")]).await;

    // A run's log keeps its 50 newest entries, and counts the rest.
    let ran = server
        .call("qnx_run", json!({"program": "prog", "log": true}))
        .await;
    let log = &content(&ran)["result"]["log"];
    let entries = log["entries"].as_array().unwrap();
    assert_eq!(entries.len(), 50, "{log}");
    assert_eq!(entries[0]["code"], 71);
    assert_eq!(
        (log["matched"].as_u64(), log["omitted"].as_u64()),
        (Some(120), Some(70))
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_run_with_log_returns_its_entries() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    let ran = server
        .call("qnx_run", json!({"program": "prog", "log": true}))
        .await;
    assert!(!is_error(&ran), "{}", text(&ran));
    assert!(
        fixture
            .calls()
            .last()
            .unwrap()
            .contains(&"--log".to_owned())
    );
    let log = &content(&ran)["result"]["log"];
    assert_eq!(
        log["entries"][0]["message"], "the program wrote this",
        "{log}"
    );
    assert_eq!(log["entries"][0]["process"], "prog");
    assert!(log.get("messages_cut").is_none(), "{log}");
    let plain = server.call("qnx_run", json!({"program": "prog"})).await;
    assert!(
        !fixture
            .calls()
            .last()
            .unwrap()
            .contains(&"--log".to_owned())
    );
    assert_eq!(content(&plain)["result"]["log"], json!(null));
    server.close().await;
}

// ------------------------------------------------------------------------------ coverage

/// The `--coverage=` directories the fake qnx-mac was given, in order.
fn coverage_dirs(fixture: &Fixture) -> Vec<String> {
    std::fs::read_to_string(fixture.fake_dir.join("coverage-dirs"))
        .unwrap_or_default()
        .lines()
        .map(str::to_owned)
        .collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn a_run_with_coverage_brings_its_profiles_back_into_a_directory_in_a_root() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    let plain = server.call("qnx_run", json!({"program": "prog"})).await;
    assert!(content(&plain)["result"]["coverage"].is_null());
    assert_eq!(coverage_dirs(&fixture), Vec::<String>::new());
    // By default next to the program.
    let covered = server
        .call("qnx_run", json!({"program": "prog", "coverage": true}))
        .await;
    assert!(!is_error(&covered), "{}", text(&covered));
    let beside = fixture.root.join("qnx-coverage").display().to_string();
    assert_eq!(coverage_dirs(&fixture), std::slice::from_ref(&beside));
    let coverage = &content(&covered)["result"]["coverage"];
    assert_eq!(coverage["dir"], beside.as_str(), "{coverage}");
    assert_eq!(coverage["complete"], true);
    assert_eq!(coverage["summary"]["lines"]["count"], 9);
    assert_eq!(coverage["summary"]["lines"]["percent"], 77.78);
    // A directory of the model's, in a root; continuous mode.
    let continuous = server
        .call(
            "qnx_run",
            json!({"program": "prog", "coverage_continuous": true, "coverage_dir": "out/cov"}),
        )
        .await;
    assert!(!is_error(&continuous), "{}", text(&continuous));
    assert_eq!(
        coverage_dirs(&fixture).last().unwrap(),
        &fixture.root.join("out/cov").display().to_string()
    );
    assert!(
        fixture
            .calls()
            .last()
            .unwrap()
            .contains(&"--coverage-continuous".to_owned())
    );
    assert_eq!(
        content(&continuous)["result"]["coverage"]["continuous"],
        true
    );
    // Refused before qnx-mac runs: a directory outside the roots, a directory without coverage.
    let runs = fixture.calls().len();
    let outside = server
        .call(
            "qnx_run",
            json!({"program": "prog", "coverage": true, "coverage_dir": "/tmp/elsewhere"}),
        )
        .await;
    assert!(is_error(&outside), "{}", text(&outside));
    let alone = server
        .call("qnx_run", json!({"program": "prog", "coverage_dir": "cov"}))
        .await;
    assert!(is_error(&alone), "{}", text(&alone));
    assert!(
        text(&alone).contains("coverage_dir needs coverage: true"),
        "{}",
        text(&alone)
    );
    assert_eq!(fixture.calls().len(), runs);
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_cargo_test_with_coverage_sums_up_its_runs() {
    let fixture = fixture();
    let project = cargo_project(&fixture, "rusty");
    let server = fixture.start(&[], &[]).await;
    let tested = server
        .call("qnx_cargo_test", json!({"cwd": "rusty", "coverage": true}))
        .await;
    assert!(!is_error(&tested), "{}", text(&tested));
    let dir = project.join("qnx-coverage").display().to_string();
    assert_eq!(coverage_dirs(&fixture), std::slice::from_ref(&dir));
    let result = &content(&tested)["result"];
    assert_eq!(result["coverage"]["dir"], dir.as_str(), "{result}");
    assert_eq!(result["coverage"]["runs"], 1);
    assert_eq!(result["runs"][0]["coverage"]["dir"], dir.as_str());
    let plain = server.call("qnx_cargo_test", json!({"cwd": "rusty"})).await;
    assert!(content(&plain)["result"]["coverage"].is_null());
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_coverage_report_lists_the_files_with_the_most_lines_never_run_in_part() {
    let fixture = fixture();
    std::fs::create_dir_all(fixture.root.join("qnx-coverage")).unwrap();
    std::fs::create_dir_all(fixture.root.join("cov-empty")).unwrap();
    let server = fixture.start(&[], &[]).await;
    let tools = server.client.list_all_tools().await.unwrap();
    let tool = tools
        .iter()
        .find(|tool| tool.name == "qnx_coverage_report")
        .unwrap();
    assert_eq!(
        tool.annotations.as_ref().unwrap().idempotent_hint,
        Some(true)
    );
    let read = server
        .call(
            "qnx_coverage_report",
            json!({"dir": "qnx-coverage", "ignore": ["/tests/"], "include_system": true}),
        )
        .await;
    assert!(!is_error(&read), "{}", text(&read));
    let result = content(&read);
    assert_eq!(result["ok"], true);
    assert_eq!(result["summary"]["functions"]["count"], 2, "{result}");
    assert_eq!(result["files"][0]["uncovered"], json!([[6, 7]]), "{result}");
    assert_eq!(result["files_omitted"], 0);
    let args: Vec<Value> = std::fs::read_to_string(fixture.fake_dir.join("coverage-report-args"))
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(
        args[0],
        json!([
            "report",
            "--format",
            "json",
            "--ignore=/tests/",
            "--all-files",
            fixture.root.join("qnx-coverage").display().to_string()
        ])
    );
    // Many files: the 16 with the most lines never run, 32 ranges and functions each.
    let many_server = fixture.start(&[], &[("FAKE_COVERAGE", "many")]).await;
    let many = many_server
        .call("qnx_coverage_report", json!({"dir": "qnx-coverage"}))
        .await;
    let result = content(&many);
    assert_eq!(result["files"].as_array().unwrap().len(), 16, "{result}");
    assert_eq!(result["files_omitted"], 24);
    assert_eq!(result["files"][0]["path"], "/p/src/f1.c");
    assert_eq!(
        result["files"][0]["uncovered"].as_array().unwrap().len(),
        32
    );
    assert_eq!(result["files"][0]["uncovered_omitted"], 68);
    assert_eq!(result["files"][0]["functions_not_run_omitted"], 18);
    assert!(text(&many).len() < 64 * 1024, "{}", text(&many).len());
    many_server.close().await;
    // Nothing to report on: qnx-mac's reason, as a failed result; a directory outside the roots is
    // refused.
    let empty = server
        .call("qnx_coverage_report", json!({"dir": "cov-empty"}))
        .await;
    assert!(is_error(&empty), "{}", text(&empty));
    assert!(
        content(&empty)["error"]
            .as_str()
            .unwrap()
            .contains("there are no profiles"),
        "{}",
        content(&empty)
    );
    let outside = server
        .call("qnx_coverage_report", json!({"dir": "/tmp"}))
        .await;
    assert!(is_error(&outside), "{}", text(&outside));
    server.close().await;
}

// ------------------------------------------------------------------------------- forward

#[tokio::test(flavor = "multi_thread")]
async fn forward_tools_are_listed_by_default_and_report_qnx_mac_s_results() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    let tools = server.client.list_all_tools().await.unwrap();
    for name in [
        "qnx_vm_forward_add",
        "qnx_vm_forward_list",
        "qnx_vm_forward_remove",
    ] {
        let tool = tools.iter().find(|tool| tool.name == name);
        assert!(tool.is_some(), "{name} isn't listed");
        // Loopback only: no tool parameter can open a port to the network.
        let schema = serde_json::to_string(&tool.unwrap().input_schema).unwrap();
        assert!(!schema.contains("address"), "{name}: {schema}");
        // None is read-only: list re-opens saved forwards that aren't open, and can start an ssh
        // connection to do it, so a client mustn't approve it as one.
        assert_eq!(
            tool.unwrap().annotations.as_ref().unwrap().read_only_hint,
            Some(false),
            "{name}"
        );
    }

    let list = server.call("qnx_vm_forward_list", json!({})).await;
    assert!(!is_error(&list), "{}", text(&list));
    assert_eq!(content(&list)["vm"], "stopped");
    assert_eq!(content(&list)["forwards"][0]["state"], "waiting");

    // The server refuses what qnx-mac would, before running it.
    let before = fixture.calls().len();
    for params in [
        json!({"guest_port": 0}),
        json!({"guest_port": 8080, "host_port": 80}),
        json!({"guest_port": 8080, "address": "0.0.0.0"}),
    ] {
        let refused = server.call("qnx_vm_forward_add", params.clone()).await;
        assert!(is_error(&refused), "{params} was taken");
    }
    let low = server
        .call(
            "qnx_vm_forward_add",
            json!({"guest_port": 8080, "host_port": 1023}),
        )
        .await;
    assert!(text(&low).contains("1024"), "{}", text(&low));
    for params in [
        json!({}),
        json!({"host_ports": [], "all": false}),
        json!({"host_ports": [8080], "all": true}),
        json!({"host_ports": [0]}),
    ] {
        let refused = server.call("qnx_vm_forward_remove", params.clone()).await;
        assert!(is_error(&refused), "{params} was taken");
    }
    assert_eq!(fixture.calls().len(), before, "a refusal ran qnx-mac");

    let added = server
        .call(
            "qnx_vm_forward_add",
            json!({"guest_port": 80, "host_port": 0}),
        )
        .await;
    assert!(!is_error(&added), "{}", text(&added));
    let reply = content(&added);
    assert_eq!(
        (reply["ok"].clone(), reply["forward"]["state"].clone()),
        (json!(true), json!("active"))
    );
    assert_eq!(reply["forward"]["url"], "http://127.0.0.1:18080/");
    assert_eq!(reply["guest_listener"], "0.0.0.0");
    assert_eq!(
        fixture.calls().last().unwrap(),
        &["vm", "forward", "add", "--json", "--host-port", "0", "80"]
    );
    let warned = server
        .call("qnx_vm_forward_add", json!({"guest_port": 18081}))
        .await;
    assert!(!is_error(&warned));
    assert!(
        content(&warned)["warnings"][0]
            .as_str()
            .unwrap()
            .contains("0.0.0.0 (INADDR_ANY)"),
        "{}",
        content(&warned)
    );
    assert_eq!(
        fixture.calls().last().unwrap(),
        &["vm", "forward", "add", "--json", "18081"]
    );
    // qnx-mac couldn't: a failed operation with its error and who holds the port.
    let taken = server
        .call(
            "qnx_vm_forward_add",
            json!({"guest_port": 8080, "host_port": 18082}),
        )
        .await;
    assert!(is_error(&taken));
    assert_eq!(content(&taken)["ok"], false);
    assert_eq!(content(&taken)["holder"]["command"], "perl");
    assert!(
        content(&taken)["error"]
            .as_str()
            .unwrap()
            .contains("in use by perl"),
        "{}",
        content(&taken)
    );

    let started = server.call("qnx_vm_start", json!({})).await;
    assert_eq!(content(&started)["result"]["state"], "running");
    assert!(content(&started)["result"]["forwards"].is_array());
    let list = server.call("qnx_vm_forward_list", json!({})).await;
    assert_eq!(content(&list)["vm"], "running");
    assert_eq!(content(&list)["forwards"][1]["state"], "active");
    assert_eq!(content(&list)["extra"], json!([]));
    let status = server.call("qnx_status", json!({})).await;
    assert!(
        content(&status)["vm"]["forwards"].is_array(),
        "{}",
        content(&status)
    );

    let removed = server
        .call("qnx_vm_forward_remove", json!({"host_ports": [18081]}))
        .await;
    assert!(!is_error(&removed), "{}", text(&removed));
    assert_eq!(content(&removed)["removed"][0]["state"], "removed");
    assert_eq!(
        fixture.calls().last().unwrap(),
        &["vm", "forward", "rm", "--json", "18081"]
    );
    let unknown = server
        .call("qnx_vm_forward_remove", json!({"host_ports": [9]}))
        .await;
    assert!(is_error(&unknown) && text(&unknown).contains("isn't forwarded"));
    // A removal that fails partway still says which forwards it removed.
    let partial = server
        .call(
            "qnx_vm_forward_remove",
            json!({"host_ports": [18080, 18083]}),
        )
        .await;
    assert!(is_error(&partial), "{}", text(&partial));
    let reply = content(&partial);
    assert_eq!(reply["ok"], false);
    assert!(
        reply["error"].as_str().unwrap().contains("still open"),
        "{reply}"
    );
    assert_eq!(
        reply["removed"].as_array().map(Vec::len),
        Some(1),
        "{reply}"
    );
    assert_eq!(reply["removed"][0]["host_port"], 18083);
    assert_eq!(reply["removed"][0]["state"], "removed");
    assert_eq!(reply["warnings"], json!([]));
    let all = server
        .call("qnx_vm_forward_remove", json!({"all": true}))
        .await;
    assert!(!is_error(&all));
    assert_eq!(
        fixture.calls().last().unwrap(),
        &["vm", "forward", "rm", "--json", "--all"]
    );
    server.close().await;
}

// ------------------------------------------------------------------------------- serial

#[tokio::test(flavor = "multi_thread")]
async fn serial_tools_are_listed_only_with_allow_serial() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    let names: Vec<String> = server
        .client
        .list_all_tools()
        .await
        .unwrap()
        .into_iter()
        .map(|t| t.name.into_owned())
        .collect();
    assert!(
        !names.iter().any(|name| name.starts_with("qnx_serial_")),
        "{names:?}"
    );
    let refused = server
        .client
        .call_tool(rmcp::model::CallToolRequestParams::new("qnx_serial_list"))
        .await;
    assert!(
        refused.is_err() || refused.as_ref().is_ok_and(is_error),
        "an unlisted tool can't be called: {refused:?}"
    );
    let status = server.call("qnx_status", json!({})).await;
    assert_eq!(content(&status)["server"]["serial"], "disabled");
    server.close().await;
    let server = fixture.start(&["--allow-serial"], &[]).await;
    let names: Vec<String> = server
        .client
        .list_all_tools()
        .await
        .unwrap()
        .into_iter()
        .map(|t| t.name.into_owned())
        .collect();
    assert_eq!(names.len(), 41, "{names:?}");
    assert_eq!(
        names
            .iter()
            .filter(|name| name.starts_with("qnx_serial_"))
            .count(),
        8
    );
    let status = server.call("qnx_status", json!({})).await;
    assert_eq!(content(&status)["server"]["serial"], "enabled");
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn serial_tools_pass_their_parameters_and_report_qnx_mac_s_results() {
    let fixture = fixture();
    let server = fixture.start(&["--allow-serial"], &[]).await;
    let list = server.call("qnx_serial_list", json!({})).await;
    assert!(!is_error(&list));
    assert_eq!(content(&list)["vm"], "stopped");
    let no_vm = server
        .call(
            "qnx_serial_attach",
            json!({"device": "/dev/cu.usbserial-0001"}),
        )
        .await;
    assert!(
        is_error(&no_vm) && text(&no_vm).contains("qnx_vm_start"),
        "{}",
        text(&no_vm)
    );
    let started = server.call("qnx_vm_start", json!({})).await;
    assert_eq!(content(&started)["result"]["state"], "running");

    // Only /dev/cu.* devices, recordings inside the roots, as .pcapng files.
    for device in ["/dev/tty.usbserial-0001", "/dev/cu.a b", "/etc/passwd"] {
        let refused = server
            .call("qnx_serial_attach", json!({"device": device}))
            .await;
        assert!(is_error(&refused), "{device} was taken");
    }
    let outside = server
        .call(
            "qnx_serial_attach",
            json!({"device": "/dev/cu.usbserial-0001", "record_path": "/tmp/a.pcapng"}),
        )
        .await;
    assert!(is_error(&outside), "{}", text(&outside));
    let not_pcapng = server
        .call(
            "qnx_serial_attach",
            json!({"device": "/dev/cu.usbserial-0001", "record_path": "a.txt"}),
        )
        .await;
    assert!(
        is_error(&not_pcapng) && text(&not_pcapng).contains(".pcapng"),
        "{}",
        text(&not_pcapng)
    );
    let before = fixture.calls().len();
    let attached = server
        .call(
            "qnx_serial_attach",
            json!({"device": "/dev/cu.usbserial-0001", "port": 3, "baud": 460800,
                   "record_path": "a.pcapng", "reset": true}),
        )
        .await;
    assert!(!is_error(&attached), "{}", text(&attached));
    let reply = content(&attached);
    assert_eq!(
        (reply["ok"].clone(), reply["port"].clone()),
        (json!(true), json!(3))
    );
    assert_eq!(reply["guest_device"], "/dev/ser3");
    let call = fixture.calls().get(before).cloned().unwrap();
    let record = fixture.root.join("a.pcapng").display().to_string();
    assert_eq!(
        call,
        [
            "vm",
            "serial",
            "attach",
            "--json",
            "/dev/cu.usbserial-0001",
            "--port",
            "3",
            "--baud",
            "460800",
            "--record",
            &record,
            "--reset"
        ]
    );
    // qnx-mac couldn't: a failed operation with its error, not a refusal.
    let busy = server
        .call("qnx_serial_attach", json!({"device": "/dev/cu.busy"}))
        .await;
    assert!(is_error(&busy));
    assert_eq!(content(&busy)["ok"], false);
    assert!(
        content(&busy)["error"]
            .as_str()
            .unwrap()
            .contains("already in use"),
        "{}",
        content(&busy)
    );
    let status = server.call("qnx_status", json!({})).await;
    assert_eq!(content(&status)["serial"].as_array().unwrap().len(), 7);
    assert_eq!(content(&status)["serial"][1]["mode"], "bridge");

    let both = server
        .call("qnx_serial_detach", json!({"port": 3, "all": true}))
        .await;
    assert!(is_error(&both) && text(&both).contains("one of"));
    let detached = server.call("qnx_serial_detach", json!({"all": true})).await;
    assert_eq!(content(&detached)["detached"][0]["port"], 3);
    assert_eq!(
        fixture.calls().last().unwrap(),
        &["vm", "serial", "detach", "--json", "--all"]
    );

    std::fs::write(fixture.root.join("r.pcapng"), "").unwrap();
    let info = server
        .call("qnx_serial_info", json!({"file": "r.pcapng"}))
        .await;
    assert_eq!(content(&info)["interfaces"][0]["label"], "A0");
    let modes = server
        .call(
            "qnx_serial_replay",
            json!({"file": "r.pcapng", "max": true, "step": true}),
        )
        .await;
    assert!(is_error(&modes) && text(&modes).contains("at most one"));
    let replay = server
        .call(
            "qnx_serial_replay",
            json!({"file": "r.pcapng", "map": [{"interface": "A0", "port": 3}, {"interface": "1", "port": 4}],
                   "speed": 4.0, "from_seconds": 1.5, "loop": true, "capture_path": "c.pcapng"}),
        )
        .await;
    assert!(!is_error(&replay), "{}", text(&replay));
    let capture = fixture.root.join("c.pcapng").display().to_string();
    let file = fixture.root.join("r.pcapng").display().to_string();
    assert_eq!(
        fixture.calls().last().unwrap(),
        &[
            "vm",
            "serial",
            "replay",
            "--json",
            &file,
            "--map",
            "A0=3",
            "--map",
            "1=4",
            "--speed",
            "4",
            "--from",
            "1.5",
            "--loop",
            "--capture",
            &capture
        ]
    );
    let step = server
        .call("qnx_serial_step", json!({"port": 5, "seconds": 0.25}))
        .await;
    assert_eq!(content(&step)["sent_packets"], 2);
    assert_eq!(
        fixture.calls().last().unwrap(),
        &["vm", "serial", "step", "--json", "5", "--seconds", "0.25"]
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_recording_is_a_job_that_cancel_ends_with_what_was_recorded() {
    let fixture = fixture();
    let server = fixture
        .start(&["--allow-serial"], &[("FAKE_RECORD_SECONDS", "30")])
        .await;
    let started = server
        .call(
            "qnx_serial_record",
            json!({"devices": ["/dev/cu.usbserial-0001"], "output": "bench.pcapng",
                   "duration_seconds": 60, "labels": ["A0"], "wait_seconds": 1}),
        )
        .await;
    let reply = content(&started);
    assert_eq!(
        (reply["kind"].clone(), reply["state"].clone()),
        (json!("serial_record"), json!("running")),
        "{reply}"
    );
    let output = fixture.root.join("bench.pcapng").display().to_string();
    assert_eq!(
        fixture.calls().last().unwrap(),
        &[
            "serial",
            "record",
            "--json",
            "--output",
            &output,
            "--duration",
            "60",
            "--label",
            "A0",
            "/dev/cu.usbserial-0001"
        ]
    );
    let cancelled = server
        .call("qnx_job_cancel", json!({"job": reply["job"]}))
        .await;
    let reply = content(&cancelled);
    assert_eq!(reply["result"]["stopped_by"], "signal", "{reply}");
    assert!(fixture.fake_dir.join("record-got-term").exists());
    let too_long = server
        .call(
            "qnx_serial_record",
            json!({"devices": ["/dev/cu.usbserial-0001"], "output": "b.pcapng", "duration_seconds": 7200}),
        )
        .await;
    assert!(is_error(&too_long) && text(&too_long).contains("duration_seconds"));
    server.close().await;
}

// ------------------------------------------------------------------------------- debugging

#[tokio::test(flavor = "multi_thread")]
async fn a_debug_session_from_main_to_the_end() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture
        .start(&[], &[("FAKE_DEBUG_CONTINUE", "stop,exit")])
        .await;
    let started = server
        .call(
            "qnx_debug_start",
            json!({"program": "prog", "args": ["x"], "breakpoints": ["threads.cpp:22"]}),
        )
        .await;
    let state = content(&started);
    assert_eq!(state["state"], "stopped", "{state}");
    assert_eq!(state["stop"]["frame"]["function"], "main");
    let lines: Vec<u64> = state["stop"]["source"]
        .as_array()
        .unwrap()
        .iter()
        .map(|l| l["line"].as_u64().unwrap())
        .collect();
    assert_eq!(lines, [37, 38, 39, 40, 41, 42, 43]);
    assert_eq!(state["stop"]["source"][3]["text"], "source line 40");
    let id = session(&started);
    assert!(
        fixture.debug_log().contains("guard"),
        "the $_shell guard went first"
    );
    let debug_call = fixture
        .calls()
        .into_iter()
        .find(|call| call[0] == "debug")
        .unwrap();
    assert_eq!(
        debug_call,
        [
            "debug",
            "--interpreter",
            "mi2",
            &fixture.root.join("prog").display().to_string(),
            "x"
        ]
    );

    let list = server
        .call(
            "qnx_debug_breakpoint",
            json!({"session": id, "action": "list"}),
        )
        .await;
    assert_eq!(
        content(&list)["breakpoints"][0]["location"],
        "threads.cpp:22"
    );
    let resumed = server
        .call(
            "qnx_debug_resume",
            json!({"session": id, "action": "continue"}),
        )
        .await;
    let state = content(&resumed);
    assert_eq!(state["stop"]["reason"], "breakpoint-hit", "{state}");
    assert_eq!(state["stop"]["frame"]["line"], 22);
    assert_eq!(state["program_output"], "started\n");
    let stack = server
        .call(
            "qnx_debug_stack",
            json!({"session": id, "threads": "all", "max_frames": 2}),
        )
        .await;
    let stack = content(&stack);
    assert_eq!(stack["threads"].as_array().unwrap().len(), 2);
    assert_eq!(stack["omitted_frames"], 2, "{stack}");
    let variables = server
        .call("qnx_debug_variables", json!({"session": id}))
        .await;
    let variables = content(&variables);
    assert_eq!(
        variables["arguments"][0],
        json!({"name": "id", "type": "int", "value": "1", "truncated": false})
    );
    assert_eq!(variables["locals"][0]["name"], "value");
    let value = server
        .call(
            "qnx_debug_evaluate",
            json!({"session": id, "expression": "value * 3"}),
        )
        .await;
    assert_eq!(content(&value)["value"], "300");
    let hex = server
        .call(
            "qnx_debug_evaluate",
            json!({"session": id, "expression": "value", "format": "hex"}),
        )
        .await;
    assert_eq!(content(&hex)["value"], "0xc8");
    let long = server
        .call(
            "qnx_debug_evaluate",
            json!({"session": id, "expression": "long"}),
        )
        .await;
    assert_eq!(content(&long)["truncated"], true);
    let memory = server
        .call(
            "qnx_debug_memory",
            json!({"session": id, "address": "&grand_total", "bytes": 4}),
        )
        .await;
    assert_eq!(content(&memory)["memory"]["hex"], "c8000000");
    // Text starting with "-" reaches GDB after "--", not as an option.
    let minus = server
        .call(
            "qnx_debug_memory",
            json!({"session": id, "address": "-8+8+(char*)&grand_total", "bytes": 4}),
        )
        .await;
    assert!(!is_error(&minus), "{}", text(&minus));
    let watch = server
        .call(
            "qnx_debug_breakpoint",
            json!({"session": id, "action": "insert", "kind": "watchpoint", "location": "-grand_total"}),
        )
        .await;
    assert!(!is_error(&watch), "{}", text(&watch));
    let shell = server
        .call(
            "qnx_debug_evaluate",
            json!({"session": id, "expression": "$_shell(\"id\")"}),
        )
        .await;
    assert!(
        is_error(&shell) && text(&shell).contains("$_shell"),
        "{}",
        text(&shell)
    );
    let newline = server
        .call(
            "qnx_debug_evaluate",
            json!({"session": id, "expression": "1\n-gdb-exit"}),
        )
        .await;
    assert!(
        is_error(&newline) && text(&newline).contains("control character"),
        "{}",
        text(&newline)
    );
    let stepped = server
        .call("qnx_debug_resume", json!({"session": id, "action": "next"}))
        .await;
    assert_eq!(content(&stepped)["stop"]["frame"]["line"], 23);
    let finished = server
        .call(
            "qnx_debug_resume",
            json!({"session": id, "action": "finish"}),
        )
        .await;
    assert_eq!(content(&finished)["stop"]["return_value"], "200");
    let ended = server
        .call(
            "qnx_debug_resume",
            json!({"session": id, "action": "continue"}),
        )
        .await;
    let state = content(&ended);
    assert_eq!(state["state"], "exited", "{state}");
    assert_eq!(state["stop"]["exit_code"], 0);
    assert_eq!(state["program_output"], "grand_total=600\n");
    let again = server
        .call("qnx_debug_resume", json!({"session": id, "action": "next"}))
        .await;
    assert!(
        is_error(&again) && text(&again).contains("has exited"),
        "{}",
        text(&again)
    );
    let stopped = server.call("qnx_debug_stop", json!({"session": id})).await;
    assert_eq!(content(&stopped)["program"], "none");
    assert_eq!(content(&stopped)["cleanup"], "clean");
    assert!(fixture.debug_log().contains("gdb-exit"));
    let status = server.call("qnx_status", json!({})).await;
    assert_eq!(content(&status)["sessions"][0]["state"], "ended");
    let late = server.call("qnx_debug_stack", json!({"session": id})).await;
    assert!(
        is_error(&late) && text(&late).contains("has ended"),
        "{}",
        text(&late)
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn source_lines_come_only_from_the_roots() {
    let fixture = fixture();
    fixture.vm_up();
    let outside = fixture.home.join("secret.cpp");
    std::fs::write(&outside, "line\n".repeat(50)).unwrap();
    let server = fixture
        .start(&[], &[("FAKE_SOURCE", outside.to_str().unwrap())])
        .await;
    let started = server
        .call("qnx_debug_start", json!({"program": "prog"}))
        .await;
    let state = content(&started);
    assert_eq!(
        state["stop"]["frame"]["fullname"],
        outside.display().to_string(),
        "{state}"
    );
    assert_eq!(
        state["stop"]["source"],
        json!([]),
        "a file outside the roots isn't shown"
    );
    server
        .call("qnx_debug_stop", json!({"session": session(&started)}))
        .await;
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_running_program_is_paused_with_sigint() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture.start(&[], &[("FAKE_DEBUG_CONTINUE", "run")]).await;
    let id = session(
        &server
            .call("qnx_debug_start", json!({"program": "prog"}))
            .await,
    );
    let running = server
        .call(
            "qnx_debug_resume",
            json!({"session": id, "action": "continue", "wait_seconds": 1}),
        )
        .await;
    assert_eq!(content(&running)["state"], "running");
    let refused = server.call("qnx_debug_stack", json!({"session": id})).await;
    assert!(
        is_error(&refused) && text(&refused).contains("qnx_debug_interrupt"),
        "{}",
        text(&refused)
    );
    let paused = server
        .call("qnx_debug_interrupt", json!({"session": id}))
        .await;
    let state = content(&paused);
    assert_eq!(state["state"], "stopped", "{state}");
    assert_eq!(state["stop"]["signal"]["name"], "SIGINT");
    let stopped = server.call("qnx_debug_stop", json!({"session": id})).await;
    assert_eq!(content(&stopped)["program"], "killed");
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_program_that_never_stops_is_reported_and_its_session_still_ends_in_time() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture
        .start(
            &[],
            &[
                ("FAKE_DEBUG_CONTINUE", "run"),
                ("FAKE_DEBUG_INTERRUPT", "ignore"),
            ],
        )
        .await;
    let id = session(
        &server
            .call("qnx_debug_start", json!({"program": "prog"}))
            .await,
    );
    server
        .call(
            "qnx_debug_resume",
            json!({"session": id, "action": "continue", "wait_seconds": 1}),
        )
        .await;
    let interrupted = server
        .call(
            "qnx_debug_interrupt",
            json!({"session": id, "wait_seconds": 1}),
        )
        .await;
    let state = content(&interrupted);
    assert!(is_error(&interrupted), "a failed operation: {state}");
    assert_eq!(state["state"], "running", "{state}");
    let note = state["note"].as_str().unwrap_or_default();
    assert!(
        note.contains("didn't stop within 1 seconds") && note.contains("qnx_debug_stop"),
        "{state}"
    );
    let started = Instant::now();
    let stopped = server.call("qnx_debug_stop", json!({"session": id})).await;
    assert!(
        started.elapsed() < Duration::from_secs(25),
        "the stop budget holds"
    );
    assert!(!is_error(&stopped), "{}", text(&stopped));
    assert_eq!(content(&stopped)["program"], "killed", "{}", text(&stopped));
    assert!(
        fixture.debug_log().contains("gdb-exit"),
        "GDB was asked to exit"
    );
    let status = server.call("qnx_status", json!({})).await;
    assert_eq!(content(&status)["sessions"][0]["state"], "ended");
    server.close().await;
}

/// What GDB wrote on real QNX when the VM's QEMU was killed under a running program: the session
/// ends, saying why, without the interrupt that crashed GDB there, and no longer counts toward
/// `--max-sessions`.
#[tokio::test(flavor = "multi_thread")]
async fn a_program_lost_with_the_vm_ends_its_session() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture
        .start(&["--max-sessions", "1"], &[("FAKE_DEBUG_CONTINUE", "lost")])
        .await;
    let id = session(
        &server
            .call("qnx_debug_start", json!({"program": "prog"}))
            .await,
    );
    let resumed = server
        .call(
            "qnx_debug_resume",
            json!({"session": id, "action": "continue", "wait_seconds": 10}),
        )
        .await;
    let state = content(&resumed);
    assert_eq!(state["state"], "ended", "{state}");
    assert_eq!(state["ended"]["reason"], "vm_gone", "{state}");
    let stack = server.call("qnx_debug_stack", json!({"session": id})).await;
    assert!(is_error(&stack));
    assert!(
        text(&stack).contains("the persistent VM went away"),
        "{}",
        text(&stack)
    );
    let log = fixture.debug_log();
    assert!(
        log.contains("gdb-exit") && !log.contains("interrupt"),
        "{log}"
    );
    let again = server
        .call("qnx_debug_start", json!({"program": "prog"}))
        .await;
    assert!(!is_error(&again), "{}", text(&again));
    server.close().await;
}

/// GDB on QNX says nothing about a stopped program until it is asked something, so the session
/// watches QEMU's pid itself.
#[tokio::test(flavor = "multi_thread")]
async fn a_stopped_session_ends_when_the_vm_s_qemu_goes() {
    let fixture = fixture();
    #[expect(
        clippy::disallowed_methods,
        reason = "a process the test kills, standing in for QEMU"
    )]
    let mut qemu = std::process::Command::new("sleep")
        .arg("600")
        .spawn()
        .unwrap();
    fixture.vm_up_with(qemu.id());
    let server = fixture.start(&["--max-sessions", "1"], &[]).await;
    let started = server
        .call("qnx_debug_start", json!({"program": "prog"}))
        .await;
    assert_eq!(content(&started)["state"], "stopped", "{}", text(&started));
    let id = session(&started);
    qemu.kill().unwrap();
    qemu.wait().unwrap();
    let gone = Instant::now();
    let mut state = json!(null);
    while gone.elapsed() < Duration::from_secs(10) {
        let status = server.call("qnx_status", json!({})).await;
        state = content(&status)["sessions"][0].clone();
        if state["state"] == "ended" {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert_eq!(state["state"], "ended", "{state}");
    assert!(
        gone.elapsed() < Duration::from_secs(5),
        "ended {:?} after QEMU",
        gone.elapsed()
    );
    let waited = server
        .call("qnx_debug_wait", json!({"session": id, "wait_seconds": 1}))
        .await;
    assert_eq!(
        content(&waited)["ended"]["reason"],
        "vm_gone",
        "{}",
        text(&waited)
    );
    assert!(fixture.debug_log().contains("gdb-exit"));
    fixture.vm_up();
    let again = server
        .call("qnx_debug_start", json!({"program": "prog"}))
        .await;
    assert!(!is_error(&again), "{}", text(&again));
    server.close().await;
}

/// An attach to a pid with no process failed on QNX with "Failed to attach" and no threads; so
/// does one to a process another debugger holds, which the server refuses first for its own.
#[tokio::test(flavor = "multi_thread")]
async fn an_attach_that_finds_no_process_fails_and_a_held_one_is_refused() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture.start(&[], &[]).await;
    let missing = server
        .call(
            "qnx_debug_start",
            json!({"mode": "attach", "program": "prog", "pid": 999_999}),
        )
        .await;
    let state = content(&missing);
    assert!(is_error(&missing), "{state}");
    assert_eq!(state["state"], "ended", "{state}");
    assert_eq!(state["ended"]["reason"], "start_failed", "{state}");
    assert!(
        state["ended"]["gdb_message"]
            .as_str()
            .is_some_and(|message| message.contains("Failed to attach")),
        "{state}"
    );
    assert!(!fixture.debug_log().contains("detach"), "nothing to detach");
    let held = session(
        &server
            .call(
                "qnx_debug_start",
                json!({"mode": "attach", "program": "prog", "pid": 245_782}),
            )
            .await,
    );
    let again = server
        .call(
            "qnx_debug_start",
            json!({"mode": "attach", "program": "prog", "pid": 245_782}),
        )
        .await;
    assert!(is_error(&again));
    assert!(
        text(&again).contains(&format!("already being debugged by session {held}")),
        "{}",
        text(&again)
    );
    server
        .call("qnx_debug_stop", json!({"session": held}))
        .await;
    let after = server
        .call(
            "qnx_debug_start",
            json!({"mode": "attach", "program": "prog", "pid": 245_782}),
        )
        .await;
    assert!(
        !is_error(&after),
        "free again once stopped: {}",
        text(&after)
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn attach_detaches_and_a_core_cannot_be_resumed() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture.start(&["--allow-gdb-console"], &[]).await;
    let attached = server
        .call(
            "qnx_debug_start",
            json!({"mode": "attach", "program": "prog", "pid": 245782}),
        )
        .await;
    let state = content(&attached);
    assert_eq!(state["stop"]["reason"], "attached", "{state}");
    assert_eq!(state["stop"]["frame"]["function"], "nanosleep");
    let id = session(&attached);
    let console = server
        .call(
            "qnx_debug_console",
            json!({"session": id, "command": "info sharedlibrary"}),
        )
        .await;
    assert!(
        content(&console)["output"]
            .as_str()
            .unwrap()
            .contains("libc.so.6")
    );
    let stopped = server.call("qnx_debug_stop", json!({"session": id})).await;
    assert_eq!(content(&stopped)["program"], "detached");
    assert!(fixture.debug_log().contains("detach"));
    let core = server
        .call(
            "qnx_debug_start",
            json!({"mode": "core", "program": "prog", "core": "app.core"}),
        )
        .await;
    assert_eq!(content(&core)["stop"]["reason"], "core");
    let id = session(&core);
    let refused = server
        .call(
            "qnx_debug_resume",
            json!({"session": id, "action": "continue"}),
        )
        .await;
    assert!(
        is_error(&refused) && text(&refused).contains("core file can't be resumed"),
        "{}",
        text(&refused)
    );
    let call = fixture
        .calls()
        .into_iter()
        .rfind(|call| call[0] == "debug")
        .unwrap();
    assert!(
        call.windows(2).any(|pair| pair[0] == "--core"
            && pair[1] == fixture.root.join("app.core").display().to_string()),
        "{call:?}"
    );
    server.call("qnx_debug_stop", json!({"session": id})).await;
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn kept_cores_are_listed_shown_deleted_and_opened_by_id() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    let list = server.call("qnx_core_list", json!({})).await;
    assert!(!is_error(&list), "{}", text(&list));
    let cores = content(&list)["cores"].as_array().unwrap().clone();
    assert_eq!(cores.len(), 1);
    let id = cores[0]["id"].as_str().unwrap().to_owned();
    assert_eq!(cores[0]["has_binary"], true);

    let shown = server
        .call("qnx_core_show", json!({"id": "latest", "max_frames": 20}))
        .await;
    assert!(!is_error(&shown), "{}", text(&shown));
    let shown = content(&shown);
    assert_eq!(shown["signal"], "SIGSEGV");
    assert_eq!(shown["threads"][0]["frames"][1]["function"], "main");
    let call = fixture
        .calls()
        .into_iter()
        .rfind(|call| call[0] == "core")
        .unwrap();
    assert_eq!(
        call,
        [
            "core",
            "show",
            "--json",
            "--max-frames",
            "20",
            "--",
            "latest"
        ]
    );
    let unknown = server.call("qnx_core_show", json!({"id": "nosuch"})).await;
    assert!(
        is_error(&unknown) && text(&unknown).contains("no kept core file has the id nosuch"),
        "{}",
        text(&unknown)
    );
    for id in ["--all", "", "a\nb"] {
        let refused = server.call("qnx_core_show", json!({"id": id})).await;
        assert!(is_error(&refused), "{id:?} was taken");
    }
    let out_of_range = server
        .call("qnx_core_show", json!({"id": "x", "max_frames": 0}))
        .await;
    assert!(is_error(&out_of_range));

    // core_id: the kept core with the kept binary, no program needed, no VM.
    let opened = server
        .call(
            "qnx_debug_start",
            json!({"mode": "core", "core_id": id.get(..8).unwrap()}),
        )
        .await;
    assert!(!is_error(&opened), "{}", text(&opened));
    assert_eq!(content(&opened)["stop"]["reason"], "core");
    let call = fixture
        .calls()
        .into_iter()
        .rfind(|call| call[0] == "debug")
        .unwrap();
    let kept_core = cores[0]["core"].as_str().unwrap();
    let kept_binary = cores[0]["binary"].as_str().unwrap();
    assert_eq!(
        call[call.len() - 3..],
        [
            "--core".to_owned(),
            kept_core.to_owned(),
            kept_binary.to_owned()
        ],
        "{call:?}"
    );
    server
        .call("qnx_debug_stop", json!({"session": session(&opened)}))
        .await;
    for (params, why) in [
        (json!({"mode": "core", "core_id": "nosuch"}), "No kept core"),
        (
            json!({"mode": "launch", "core_id": id}),
            "core_id is for mode core",
        ),
        (
            json!({"mode": "core", "core_id": id, "core": "app.core"}),
            "not both",
        ),
        (json!({"mode": "launch"}), "program is needed"),
    ] {
        let refused = server.call("qnx_debug_start", params.clone()).await;
        assert!(
            is_error(&refused) && text(&refused).contains(why),
            "{params}: {}",
            text(&refused)
        );
    }

    let deleted = server
        .call("qnx_core_delete", json!({"ids": [id.clone()]}))
        .await;
    assert!(!is_error(&deleted), "{}", text(&deleted));
    let call = fixture
        .calls()
        .into_iter()
        .rfind(|call| call[0] == "core")
        .unwrap();
    assert_eq!(call, ["core", "rm", "--json", id.as_str()]);
    for ids in [json!([]), json!(["--all"]), json!(["latest"])] {
        let refused = server.call("qnx_core_delete", json!({"ids": ids})).await;
        assert!(is_error(&refused), "{ids} was taken");
    }
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn sessions_that_cannot_start_say_why() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;
    let no_vm = server
        .call("qnx_debug_start", json!({"program": "prog"}))
        .await;
    assert!(
        is_error(&no_vm) && text(&no_vm).contains("qnx_vm_start"),
        "{}",
        text(&no_vm)
    );
    assert!(
        fixture.calls().iter().all(|call| call[0] != "debug"),
        "refused before anything started"
    );
    server.close().await;

    fixture.vm_up();
    let server = fixture.start(&[], &[("FAKE_DEBUG_FAIL", "1")]).await;
    let failed = server
        .call("qnx_debug_start", json!({"program": "prog"}))
        .await;
    assert!(is_error(&failed));
    let state = content(&failed);
    assert_eq!(state["state"], "ended");
    assert_eq!(state["ended"]["reason"], "start_failed");
    assert_eq!(state["ended"]["exit_status"], 126);
    assert!(
        state["ended"]["stderr_tail"]
            .as_str()
            .unwrap()
            .contains("no persistent VM"),
        "{state}"
    );
    server.close().await;

    let server = fixture.start(&[], &[("FAKE_DEBUG_GUARD", "fail")]).await;
    let refused = server
        .call("qnx_debug_start", json!({"program": "prog"}))
        .await;
    let state = content(&refused);
    assert_eq!(state["ended"]["reason"], "setup_failed", "{state}");
    assert!(
        state["ended"]["gdb_message"]
            .as_str()
            .unwrap()
            .contains("Python")
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn gdb_dying_ends_the_session() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture.start(&[], &[]).await;
    let id = session(
        &server
            .call("qnx_debug_start", json!({"program": "prog"}))
            .await,
    );
    let died = server
        .call(
            "qnx_debug_evaluate",
            json!({"session": id, "expression": "die"}),
        )
        .await;
    assert!(is_error(&died), "{}", text(&died));
    let waited = server
        .call("qnx_debug_wait", json!({"session": id, "wait_seconds": 5}))
        .await;
    let state = content(&waited);
    assert_eq!(state["state"], "ended", "{state}");
    assert_eq!(state["ended"]["reason"], "gdb_exited");
    assert!(
        state["ended"]["stderr_tail"]
            .as_str()
            .unwrap()
            .contains("Segmentation fault")
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn the_session_limit_and_the_idle_timeout_are_settings() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture
        .start(
            &["--max-sessions", "1", "--session-idle-timeout", "2s"],
            &[],
        )
        .await;
    let id = session(
        &server
            .call("qnx_debug_start", json!({"program": "prog"}))
            .await,
    );
    let second = server
        .call("qnx_debug_start", json!({"program": "prog"}))
        .await;
    assert!(
        is_error(&second) && text(&second).contains("1 debug sessions are already open"),
        "{}",
        text(&second)
    );
    tokio::time::sleep(Duration::from_secs(3)).await;
    let status = server.call("qnx_status", json!({})).await;
    assert_eq!(
        content(&status)["sessions"][0]["state"],
        "ended",
        "{}",
        content(&status)
    );
    let late = server.call("qnx_debug_stack", json!({"session": id})).await;
    assert!(text(&late).contains("no tool used it"), "{}", text(&late));
    let third = server
        .call("qnx_debug_start", json!({"program": "prog"}))
        .await;
    assert!(
        !is_error(&third),
        "an ended session doesn't count: {}",
        text(&third)
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn cancelling_a_debug_start_stops_the_session_and_a_cancelled_resume_does_not() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture
        .start(
            &[],
            &[
                ("FAKE_DEBUG_PROMPT_SECONDS", "3"),
                ("FAKE_DEBUG_CONTINUE", "run"),
            ],
        )
        .await;
    let call = server
        .start_call("qnx_debug_start", json!({"program": "prog"}))
        .await;
    assert!(
        eventually(Duration::from_secs(5), || fixture
            .debug_log()
            .contains("start"))
        .await
    );
    call.cancel(None).await.unwrap();
    assert!(
        eventually(Duration::from_secs(10), || fixture
            .debug_log()
            .contains("term"))
        .await,
        "{}",
        fixture.debug_log()
    );
    let status = server.call("qnx_status", json!({})).await;
    let sessions = content(&status)["sessions"].clone();
    assert_eq!(sessions.as_array().unwrap().len(), 1);
    server.close().await;

    let server = fixture.start(&[], &[("FAKE_DEBUG_CONTINUE", "run")]).await;
    let id = session(
        &server
            .call("qnx_debug_start", json!({"program": "prog"}))
            .await,
    );
    let resume = server
        .start_call(
            "qnx_debug_resume",
            json!({"session": id, "action": "continue", "wait_seconds": 30}),
        )
        .await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    resume.cancel(None).await.unwrap();
    let still = server
        .call("qnx_debug_wait", json!({"session": id, "wait_seconds": 1}))
        .await;
    assert_eq!(
        content(&still)["state"],
        "running",
        "the program keeps running"
    );
    server.call("qnx_debug_stop", json!({"session": id})).await;
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn stopping_the_vm_stops_sessions_first() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture.start(&[], &[]).await;
    let id = session(
        &server
            .call("qnx_debug_start", json!({"program": "prog"}))
            .await,
    );
    let stopped = server.call("qnx_vm_stop", json!({})).await;
    assert_eq!(content(&stopped)["stopped_sessions"], json!([id]));
    assert!(fixture.debug_log().contains("gdb-exit"));
    let late = server.call("qnx_debug_stack", json!({"session": id})).await;
    assert!(
        text(&late).contains("qnx_vm_stop shut the VM down"),
        "{}",
        text(&late)
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn cancelled_calls_that_stop_things_finish_and_a_cancelled_inspection_leaves_the_session() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture
        .start(&["--allow-vm-shell"], &[("FAKE_RUN", "sleep:30")])
        .await;
    // An inspection: the reply is dropped, and the session answers the next call.
    let id = session(
        &server
            .call("qnx_debug_start", json!({"program": "prog"}))
            .await,
    );
    let slow = server
        .start_call(
            "qnx_debug_evaluate",
            json!({"session": id, "expression": "slow"}),
        )
        .await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    slow.cancel(None).await.unwrap();
    let next = server
        .call(
            "qnx_debug_evaluate",
            json!({"session": id, "expression": "value * 3"}),
        )
        .await;
    assert_eq!(content(&next)["value"], "300", "{}", text(&next));
    // A stop finishes although its call was cancelled.
    let stop = server
        .start_call("qnx_debug_stop", json!({"session": id}))
        .await;
    stop.cancel(None).await.unwrap();
    assert!(
        eventually(Duration::from_secs(10), || fixture
            .debug_log()
            .contains("gdb-exit"))
        .await,
        "{}",
        fixture.debug_log()
    );
    // So does a job cancel.
    let job = content(
        &server
            .call("qnx_run", json!({"program": "prog", "wait_seconds": 0}))
            .await,
    )["job"]
        .as_str()
        .unwrap()
        .to_owned();
    // Once qnx-mac is running: a SIGTERM before its traps are set would end it without a result.
    assert!(
        eventually(Duration::from_secs(5), || fixture
            .fake_dir
            .join("run-pid")
            .exists())
        .await
    );
    let cancel = server
        .start_call("qnx_job_cancel", json!({"job": job}))
        .await;
    cancel.cancel(None).await.unwrap();
    assert!(
        eventually(Duration::from_secs(10), || fixture
            .fake_dir
            .join("run-got-term")
            .exists())
        .await,
        "{}",
        server.stderr.lock().unwrap()
    );
    // A cancelled shell command stops the local command, as its timeout does.
    let shell = server
        .start_call("qnx_vm_shell", json!({"argv": ["sleep", "30"]}))
        .await;
    assert!(
        eventually(Duration::from_secs(5), || fixture
            .fake_dir
            .join("shell-pid")
            .exists())
        .await
    );
    shell.cancel(None).await.unwrap();
    assert!(
        eventually(Duration::from_secs(10), || fixture
            .fake_dir
            .join("shell-got-term")
            .exists())
        .await,
        "the local command was stopped"
    );
    server.close().await;
}

// ------------------------------------------------------------------------------- shutdown

async fn busy_server(fixture: &Fixture) -> Server {
    fixture.vm_up();
    let server = fixture
        .start(
            &[],
            &[("FAKE_RUN", "sleep:60"), ("FAKE_DEBUG_CONTINUE", "run")],
        )
        .await;
    let id = session(
        &server
            .call("qnx_debug_start", json!({"program": "prog"}))
            .await,
    );
    let running = server
        .call(
            "qnx_debug_resume",
            json!({"session": id, "action": "continue", "wait_seconds": 0}),
        )
        .await;
    assert_eq!(content(&running)["state"], "running");
    let run = server
        .call("qnx_run", json!({"program": "prog", "wait_seconds": 0}))
        .await;
    assert_eq!(content(&run)["state"], "running");
    assert!(
        eventually(Duration::from_secs(5), || fixture
            .fake_dir
            .join("run-pid")
            .exists())
        .await
    );
    server
}

fn run_pid(fixture: &Fixture) -> i32 {
    read(&fixture.fake_dir.join("run-pid"))
        .trim()
        .parse()
        .unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn closing_the_input_stops_sessions_and_runs_within_the_budget() {
    let fixture = fixture();
    let server = busy_server(&fixture).await;
    let (status, took, log) = server.close().await;
    assert!(status.success(), "{log}");
    assert!(took < Duration::from_secs(11), "{took:?}");
    assert!(
        fixture.fake_dir.join("run-got-term").exists(),
        "the run's qnx-mac got SIGTERM"
    );
    assert!(
        fixture.debug_log().contains("gdb-exit"),
        "the session was stopped: {}",
        fixture.debug_log()
    );
    assert!(!alive(run_pid(&fixture)));
}

#[tokio::test(flavor = "multi_thread")]
async fn sigterm_shuts_down_the_same_way() {
    let fixture = fixture();
    let server = busy_server(&fixture).await;
    server.signal(rustix::process::Signal::TERM);
    let (status, took, log) = server.wait_exit().await;
    assert!(status.success(), "{log}");
    assert!(took < Duration::from_secs(11), "{took:?}");
    assert!(log.contains("SIGTERM"), "{log}");
    assert!(fixture.fake_dir.join("run-got-term").exists());
    assert!(
        fixture.debug_log().contains("gdb-exit"),
        "{}",
        fixture.debug_log()
    );
}

/// Codex sends SIGKILL two seconds after SIGTERM: once its cleanup is done, the server must exit
/// at once, not after the runtime's wait for the thread blocked reading standard input.
#[tokio::test(flavor = "multi_thread")]
async fn sigterm_exits_as_soon_as_the_cleanup_is_done() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture.start(&[], &[]).await;
    let started = server
        .call("qnx_debug_start", json!({"program": "prog"}))
        .await;
    assert_eq!(content(&started)["state"], "stopped", "{}", text(&started));
    server.signal(rustix::process::Signal::TERM);
    let (status, took, log) = server.wait_exit().await;
    assert!(status.success(), "{log}");
    assert!(fixture.debug_log().contains("gdb-exit"));
    eprintln!("exited {took:?} after SIGTERM");
    assert!(
        took < Duration::from_millis(800),
        "{took:?} after SIGTERM: {log}"
    );
}

/// The most a call may take: the server's 44-second deadline and a second for the round trip.
const CALL_LIMIT: Duration = Duration::from_secs(45);

/// A stack of every thread is one GDB command per thread, each with up to 25 seconds: here two of
/// 19 seconds after a -thread-info of 19. The call returns within its deadline, saying GDB is still
/// working, and the session answers again once GDB is done.
#[tokio::test(flavor = "multi_thread")]
async fn an_inspection_longer_than_a_call_returns_in_time() {
    let fixture = fixture();
    fixture.vm_up();
    let server = fixture.start(&[], &[("FAKE_DEBUG_SLOW", "19")]).await;
    let id = session(
        &server
            .call("qnx_debug_start", json!({"program": "prog"}))
            .await,
    );
    let started = Instant::now();
    let stack = server
        .call("qnx_debug_stack", json!({"session": id, "threads": "all"}))
        .await;
    let took = started.elapsed();
    eprintln!("qnx_debug_stack returned after {took:?}");
    assert!(took < CALL_LIMIT, "{took:?}");
    assert!(is_error(&stack));
    assert!(
        text(&stack).contains("GDB hasn't answered"),
        "{}",
        text(&stack)
    );
    // GDB finishes the stack meanwhile; the session takes calls again.
    tokio::time::sleep(Duration::from_secs(16)).await;
    let list = server
        .call(
            "qnx_debug_breakpoint",
            json!({"session": id, "action": "list"}),
        )
        .await;
    assert!(!is_error(&list), "{}", text(&list));
    server.close().await;
}

/// `qnx_vm_stop` stops sessions, then runs vm stop, which can take 40 seconds: the call returns
/// within its deadline, and vm stop goes on to its end rather than being killed with the call.
#[tokio::test(flavor = "multi_thread")]
async fn a_vm_stop_longer_than_a_call_returns_in_time_and_finishes() {
    let fixture = fixture();
    fixture.vm_up();
    // A session whose qnx-mac must be killed (about 20 seconds), then a vm stop of 30.
    let server = fixture
        .start(
            &[],
            &[
                ("FAKE_VM_STOP_SECONDS", "30"),
                ("FAKE_DEBUG_HANG_EXIT", "1"),
                ("FAKE_DEBUG_IGNORE_TERM", "1"),
            ],
        )
        .await;
    let started = server
        .call("qnx_debug_start", json!({"program": "prog"}))
        .await;
    assert_eq!(content(&started)["state"], "stopped", "{}", text(&started));
    let started = Instant::now();
    let stopped = server.call("qnx_vm_stop", json!({})).await;
    let took = started.elapsed();
    eprintln!("qnx_vm_stop returned after {took:?}");
    assert!(took < CALL_LIMIT, "{took:?}");
    assert!(is_error(&stopped));
    assert!(
        text(&stopped).contains("qnx_vm_stop is still working"),
        "{}",
        text(&stopped)
    );
    let done = fixture.fake_dir.join("vm-stop-done");
    assert!(!done.exists());
    assert!(
        eventually(Duration::from_secs(20), || done.exists()).await,
        "vm stop went on to its end"
    );
    server.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn killing_the_server_s_group_leaves_the_children_to_clean_up() {
    let fixture = fixture();
    let server = busy_server(&fixture).await;
    let group = rustix::process::Pid::from_raw(server.pid()).unwrap();
    // What Codex does two seconds after SIGTERM: SIGKILL to the server's process group.
    rustix::process::kill_process_group(group, rustix::process::Signal::KILL).unwrap();
    let (status, _, _) = server.wait_exit().await;
    assert!(!status.success());
    // The debug session sees its input close, as debug-input.pl turns into GDB's exit.
    assert!(
        eventually(Duration::from_secs(5), || fixture
            .debug_log()
            .contains("eof"))
        .await,
        "{}",
        fixture.debug_log()
    );
    // The run, in its own group, survived and goes on to its own timeout.
    let run = run_pid(&fixture);
    assert!(alive(run), "the run's qnx-mac is in its own process group");
    rustix::process::kill_process(
        rustix::process::Pid::from_raw(run).unwrap(),
        rustix::process::Signal::TERM,
    )
    .unwrap();
}

// ------------------------------------------------------------------------------- Claude Desktop

/// What Claude Desktop 5.1231.2 gives a server it starts from the Dock, read from the app (its MCP
/// SDK's stdio transport): `HOME`, `LOGNAME`, `PATH`, `SHELL`, `TERM` and `USER` from its own
/// environment, which launchd set up (so `PATH` is launchd's, and an app has no `TERM`), and nothing
/// else, so no `TMPDIR` or `LANG`; the entry's `env` comes on top.
fn launchd_env(fixture: &Fixture) -> Vec<(String, String)> {
    vec![
        ("HOME".into(), fixture.home.display().to_string()),
        ("LOGNAME".into(), "user".into()),
        ("PATH".into(), "/usr/bin:/bin:/usr/sbin:/sbin".into()),
        ("SHELL".into(), "/bin/zsh".into()),
        ("USER".into(), "user".into()),
    ]
}

#[tokio::test(flavor = "multi_thread")]
async fn claude_desktop_starts_what_install_writes() {
    let fixture = fixture();
    // The checkout's skill, which the server finds from the qnx-mac it runs, not its directory (/).
    add_skill(&fixture);
    #[expect(
        clippy::disallowed_methods,
        reason = "the test runs install as qnx-mac mcp install does"
    )]
    let mut install = tokio::process::Command::new(SERVER);
    let output = install
        .args(["install", "--client", "claude-desktop", "--qnx-mac"])
        .arg(&fixture.qnx_mac)
        .args(["--root"])
        .arg(&fixture.root)
        .env_clear()
        .env("HOME", &fixture.home)
        .env("PATH", std::env::var_os("PATH").unwrap_or_default())
        .env("QNX_MAC_HOME", &fixture.qnx_mac_home)
        .env("QNX_MAC_MCP_BINARY", SERVER)
        .current_dir(&fixture.base)
        .output()
        .await
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("Quit Claude"));
    let config: Value = serde_json::from_str(&read(
        &fixture
            .home
            .join("Library/Application Support/Claude/claude_desktop_config.json"),
    ))
    .unwrap();
    let entry = &config["mcpServers"]["qnx-mac"];
    let args: Vec<String> = entry["args"]
        .as_array()
        .unwrap()
        .iter()
        .map(|a| a.as_str().unwrap().to_owned())
        .collect();
    let entry_env: Vec<(String, String)> = entry["env"]
        .as_object()
        .unwrap()
        .iter()
        .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_owned()))
        .collect();
    assert!(
        entry_env.iter().any(|(k, _)| k == "QNX_MAC_HOME"),
        "QNX_MAC_ settings are carried: {entry_env:?}"
    );

    for with_path in [true, false] {
        let mut env = launchd_env(&fixture);
        for (name, value) in &entry_env {
            if name == "PATH" && !with_path {
                continue;
            }
            env.retain(|(existing, _)| existing != name);
            env.push((name.clone(), value.clone()));
        }
        let launch = Launch {
            program: PathBuf::from(entry["command"].as_str().unwrap()),
            args: args.clone(),
            cwd: PathBuf::from("/"),
            env,
            era: Era::Initialize,
        };
        let started = Instant::now();
        let server = Server::start(launch).await;
        assert!(
            started.elapsed() < Duration::from_secs(5),
            "start-up is fast"
        );
        assert_eq!(server.client.list_all_tools().await.unwrap().len(), 33);
        let skills = server.client.list_skills(None).await.unwrap();
        assert_eq!(
            skills
                .skills
                .iter()
                .map(|skill| skill.uri.as_str())
                .collect::<Vec<_>>(),
            [SKILL_URI]
        );
        let doctor = server.call("qnx_doctor", json!({})).await;
        let checks = content(&doctor)["checks"].clone();
        let roots = checks
            .as_array()
            .unwrap()
            .iter()
            .find(|c| c["name"] == "mcp-roots")
            .unwrap()
            .clone();
        assert_eq!(roots["detail"], fixture.root.display().to_string());
        let status = server.call("qnx_status", json!({})).await;
        assert!(!is_error(&status), "{}", text(&status));
        assert_eq!(
            content(&status)["server"]["roots"],
            json!([fixture.root.display().to_string()])
        );
        let (_, _, log) = server.close().await;
        assert!(log.contains("qnx-mac MCP server starting"), "{log}");
        if !with_path {
            // Without the entry's PATH the server adds the usual directories itself, if this Mac
            // has them.
            let has_any = ["/opt/homebrew/bin", "/usr/local/bin"]
                .iter()
                .any(|dir| Path::new(dir).is_dir());
            assert!(!has_any || log.contains("added to PATH"), "{log}");
        }
    }
}

// ------------------------------------------------------------------------------------- projects

#[tokio::test(flavor = "multi_thread")]
async fn projects_start_from_a_template_in_a_new_directory_inside_a_root() {
    let fixture = fixture();
    let server = fixture.start(&[], &[]).await;

    let list = server.call("qnx_project_templates", json!({})).await;
    assert!(!is_error(&list), "{}", text(&list));
    assert_eq!(content(&list)["templates"][0]["name"], "resmgr");
    assert_eq!(content(&list)["templates"][3]["name"], "sensor");
    assert_eq!(
        fixture.calls().last().unwrap(),
        &["new", "--list", "--json"]
    );

    // The default directory is the name, in the first root.
    let created = server
        .call(
            "qnx_project_new",
            json!({"template": "sensor", "name": "probe"}),
        )
        .await;
    assert!(!is_error(&created), "{}", text(&created));
    let directory = fixture.root.join("probe").display().to_string();
    assert_eq!(content(&created)["ok"], true);
    assert_eq!(content(&created)["template"], "sensor");
    assert_eq!(content(&created)["directory"], directory.as_str());
    assert_eq!(
        fixture.calls().last().unwrap(),
        &["new", "--json", "--", "sensor", "probe", &directory]
    );

    // Nothing of the user's is touched: a directory with files is refused before qnx-mac runs.
    let calls = fixture.calls().len();
    let again = server
        .call(
            "qnx_project_new",
            json!({"template": "sensor", "name": "probe"}),
        )
        .await;
    assert!(
        is_error(&again) && text(&again).contains("isn't an empty directory"),
        "{}",
        text(&again)
    );
    // An empty directory is fine, and so is a new one below it.
    std::fs::create_dir(fixture.root.join("empty")).unwrap();
    let empty = server
        .call(
            "qnx_project_new",
            json!({"template": "c", "name": "probe", "directory": "empty"}),
        )
        .await;
    assert!(!is_error(&empty), "{}", text(&empty));
    // A directory whose parents don't exist yet: qnx-mac makes them.
    let nested = server
        .call(
            "qnx_project_new",
            json!({"template": "c", "name": "probe", "directory": "nested/deeper/probe"}),
        )
        .await;
    assert!(!is_error(&nested), "{}", text(&nested));
    assert!(
        fixture
            .root
            .join("nested/deeper/probe/CMakeLists.txt")
            .is_file()
    );

    for (arguments, refused) in [
        (
            json!({"template": "c", "name": "probe", "directory": "/tmp/elsewhere"}),
            "outside the server's root",
        ),
        (
            json!({"template": "c", "name": "probe", "directory": ".hidden/probe"}),
            "dot",
        ),
        (
            json!({"template": "c", "name": "Probe"}),
            "lowercase letter first",
        ),
        (
            json!({"template": "nope", "name": "probe"}),
            "resmgr, msg, timer, sensor, c, cpp",
        ),
    ] {
        let result = server.call("qnx_project_new", arguments.clone()).await;
        assert!(is_error(&result), "{arguments}: {}", text(&result));
        assert!(
            text(&result).contains(refused),
            "{arguments}: {}",
            text(&result)
        );
    }
    // Refusals run nothing but the listing.
    let ran: Vec<Vec<String>> = fixture.calls()[calls..]
        .iter()
        .filter(|call| !call.iter().any(|word| word == "--list"))
        .cloned()
        .collect();
    assert_eq!(ran.len(), 2, "{ran:?}");
    server.close().await;
}

// ------------------------------------------------------------------------------------- the skill

/// The URI of the skill's `SKILL.md`.
const SKILL_URI: &str = "skill://qnx-mac/SKILL.md";

/// Copies the repository's skill into the fixture's checkout, beside its `bin/qnx-mac`, where the
/// server looks for it. Returns the copy's folder.
fn add_skill(fixture: &Fixture) -> PathBuf {
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("../skills/qnx-mac");
    let checkout = fixture.qnx_mac.parent().unwrap().parent().unwrap();
    let skill = checkout.join("skills/qnx-mac");
    copy_tree(&source, &skill);
    skill
}

fn copy_tree(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        if entry.file_type().unwrap().is_dir() {
            copy_tree(&entry.path(), &to.join(entry.file_name()));
        } else {
            std::fs::copy(entry.path(), to.join(entry.file_name())).unwrap();
        }
    }
}

/// Every file below `dir`, as `/`-separated paths relative to it, sorted.
fn files_below(dir: &Path) -> Vec<String> {
    fn walk(dir: &Path, prefix: &str, files: &mut Vec<String>) {
        for entry in std::fs::read_dir(dir).unwrap() {
            let entry = entry.unwrap();
            let name = format!("{prefix}{}", entry.file_name().to_str().unwrap());
            if entry.file_type().unwrap().is_dir() {
                walk(&entry.path(), &format!("{name}/"), files);
            } else {
                files.push(name);
            }
        }
    }
    let mut files = Vec::new();
    walk(dir, "", &mut files);
    files.sort();
    files
}

/// A file's SHA-256 in hexadecimal, from macOS's `shasum`: the server's digests are checked
/// against a tool that isn't the code that made them.
fn sha256(path: &Path) -> String {
    #[expect(
        clippy::disallowed_methods,
        reason = "the test checks the server's digests with a tool of the system's"
    )]
    let output = std::process::Command::new("/usr/bin/shasum")
        .args(["-a", "256"])
        .arg(path)
        .output()
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    String::from_utf8(output.stdout)
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .to_owned()
}

/// `SKILL.md`'s frontmatter as JSON, read by the test itself: one `key: value` line per field, the
/// only form the skill uses (a field in any other YAML form fails here, to be read some other way).
fn frontmatter(skill_md: &str) -> Value {
    let mut lines = skill_md.lines();
    assert_eq!(lines.next(), Some("---"));
    let mut fields = serde_json::Map::new();
    for line in lines {
        if line == "---" {
            return Value::Object(fields);
        }
        let (key, value) = line
            .split_once(": ")
            .unwrap_or_else(|| panic!("not a key: value line: {line}"));
        assert!(
            key.bytes().all(|b| b.is_ascii_lowercase() || b == b'-')
                && !value.starts_with(['"', '\'', '|', '>', '[', '{', '&', '*', '!'])
                && !value.contains(" #"),
            "a YAML form this test doesn't read: {line}"
        );
        fields.insert(key.to_owned(), Value::String(value.to_owned()));
    }
    panic!("SKILL.md's frontmatter has no closing ---");
}

/// The JSON-RPC error code of a failed request.
fn error_code(error: rmcp::service::ServiceError) -> i32 {
    match error {
        rmcp::service::ServiceError::McpError(error) => error.code.0,
        other => panic!("not an MCP error: {other}"),
    }
}

/// Where each relative Markdown link in `text` leads, resolved against `base` (a `skill://` URI of
/// a folder) as a client resolves it.
fn relative_links(text: &str, base: &str) -> Vec<String> {
    text.split("](")
        .skip(1)
        .filter_map(|rest| rest.split(')').next())
        .filter(|link| !link.contains("://") && !link.starts_with('#'))
        .map(|link| {
            let path = link.split('#').next().unwrap();
            let mut parts: Vec<&str> = base.split('/').collect();
            for part in path.split('/') {
                match part {
                    ".." => {
                        parts.pop();
                    }
                    "." => {}
                    part => parts.push(part),
                }
            }
            parts.join("/")
        })
        .collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn the_skill_is_served_whole_with_digests_sizes_and_its_frontmatter() {
    use rmcp::model::{
        GetSkillRequestParams, ReadResourceDirectoryRequestParams, ReadResourceRequestParams,
    };
    let fixture = fixture();
    let skill = add_skill(&fixture);
    let files = files_below(&skill);
    assert!(
        files.len() > 10 && files.contains(&"references/mcp.md".to_owned()),
        "{files:?}"
    );
    let skill_md = read_file(&skill.join("SKILL.md"));
    let mut expected: Vec<Value> = files
        .iter()
        .map(|file| {
            let path = skill.join(file);
            json!({
                "uri": format!("skill://qnx-mac/{file}"),
                "digest": format!("sha256:{}", sha256(&path)),
                "size": std::fs::metadata(&path).unwrap().len(),
            })
        })
        .collect();
    expected.sort_by_key(|resource| resource["uri"].as_str().unwrap().to_owned());

    for era in [Era::Initialize, Era::Discover] {
        let mut launch = fixture.launch(&[], &[]);
        launch.era = era;
        let server = Server::start(launch).await;
        let info = server.client.peer_info().unwrap();
        let capabilities = serde_json::to_value(&info.capabilities).unwrap();
        assert!(
            capabilities["resources"].is_object(),
            "{era:?}: {capabilities}"
        );
        assert_eq!(
            capabilities["extensions"]["io.modelcontextprotocol/skills"],
            json!({"directoryRead": true}),
            "{era:?}: {capabilities}"
        );
        assert!(
            info.instructions.as_deref().unwrap().contains(SKILL_URI),
            "{era:?}: {:?}",
            info.instructions
        );
        // The tools are those of a server without the skill.
        assert_eq!(
            server.client.list_all_tools().await.unwrap().len(),
            33,
            "{era:?}"
        );

        // skills/list: the one skill, its frontmatter as written, every file with its digest and size.
        let listed = serde_json::to_value(server.client.list_skills(None).await.unwrap()).unwrap();
        let skills = listed["skills"].as_array().unwrap();
        assert_eq!(skills.len(), 1, "{era:?}: {listed}");
        let entry = &skills[0];
        assert_eq!(entry["uri"], SKILL_URI);
        assert_eq!(entry["frontmatter"], frontmatter(&skill_md), "{era:?}");
        assert_eq!(entry["frontmatter"]["name"], "qnx-mac");
        let mut resources = entry["resources"].as_array().unwrap().clone();
        resources.sort_by_key(|resource| resource["uri"].as_str().unwrap().to_owned());
        assert_eq!(resources, expected, "{era:?}");

        // skills/get: the same entry; -32602 for a URI that isn't a skill's SKILL.md.
        let got = server
            .client
            .get_skill(GetSkillRequestParams::new(SKILL_URI))
            .await
            .unwrap();
        assert_eq!(serde_json::to_value(got).unwrap()["skill"], *entry);
        for uri in [
            "skill://nope/SKILL.md",
            "skill://qnx-mac/references/mcp.md",
            "skill://qnx-mac",
        ] {
            let error = server
                .client
                .get_skill(GetSkillRequestParams::new(uri))
                .await
                .unwrap_err();
            assert_eq!(error_code(error), -32602, "{uri}");
        }

        // resources/read: the bytes the digests describe, as Markdown text.
        for file in ["SKILL.md", "references/mcp.md"] {
            let uri = format!("skill://qnx-mac/{file}");
            let read = server
                .client
                .read_resource(ReadResourceRequestParams::new(&uri))
                .await
                .unwrap();
            let read = serde_json::to_value(read).unwrap();
            assert_eq!(read["contents"].as_array().unwrap().len(), 1, "{read}");
            assert_eq!(read["contents"][0]["uri"], uri);
            assert_eq!(read["contents"][0]["mimeType"], "text/markdown");
            assert_eq!(
                read["contents"][0]["text"].as_str().unwrap(),
                read_file(&skill.join(file))
            );
        }
        for uri in [
            "skill://qnx-mac/nope.md",
            "skill://qnx-mac/../qnx-mac/SKILL.md",
            "file:///etc/passwd",
        ] {
            let error = server
                .client
                .read_resource(ReadResourceRequestParams::new(uri))
                .await
                .unwrap_err();
            assert_eq!(error_code(error), -32602, "{uri}");
        }

        // resources/list: the skill's SKILL.md, named and described from its frontmatter.
        let listed =
            serde_json::to_value(server.client.list_resources(None).await.unwrap()).unwrap();
        let listed = listed["resources"].as_array().unwrap();
        assert_eq!(listed.len(), 1, "{listed:?}");
        assert_eq!(listed[0]["uri"], SKILL_URI);
        assert_eq!(listed[0]["name"], "qnx-mac");
        assert_eq!(listed[0]["mimeType"], "text/markdown");
        assert_eq!(
            listed[0]["description"],
            frontmatter(&skill_md)["description"]
        );

        // resources/directory/read: the skill's folder and its references, one level at a time.
        let root = server
            .client
            .read_resource_directory(ReadResourceDirectoryRequestParams::new("skill://qnx-mac"))
            .await
            .unwrap();
        let root = serde_json::to_value(root).unwrap();
        let children: Vec<(String, String)> = root["resources"]
            .as_array()
            .unwrap()
            .iter()
            .map(|child| {
                (
                    child["uri"].as_str().unwrap().to_owned(),
                    child["mimeType"].as_str().unwrap().to_owned(),
                )
            })
            .collect();
        assert_eq!(
            children,
            [
                (SKILL_URI.to_owned(), "text/markdown".to_owned()),
                (
                    "skill://qnx-mac/references".to_owned(),
                    "inode/directory".to_owned()
                ),
            ],
            "{root}"
        );
        let references = server
            .client
            .read_resource_directory(ReadResourceDirectoryRequestParams::new(
                "skill://qnx-mac/references",
            ))
            .await
            .unwrap();
        let mut references: Vec<String> = serde_json::to_value(references).unwrap()["resources"]
            .as_array()
            .unwrap()
            .iter()
            .map(|child| child["uri"].as_str().unwrap().to_owned())
            .collect();
        references.sort();
        let on_disk: Vec<String> = files
            .iter()
            .filter(|file| file.starts_with("references/"))
            .map(|file| format!("skill://qnx-mac/{file}"))
            .collect();
        assert_eq!(references, on_disk);
        for uri in [
            "skill://qnx-mac/SKILL.md",
            "skill://nope",
            "skill://qnx-mac/",
        ] {
            let error = server
                .client
                .read_resource_directory(ReadResourceDirectoryRequestParams::new(uri))
                .await
                .unwrap_err();
            assert_eq!(error_code(error), -32602, "{uri}");
        }

        let (status, _, log) = server.close().await;
        assert!(status.success(), "{log}");
        assert!(
            log.contains("serving the qnx-mac skill") && log.contains(SKILL_URI),
            "{log}"
        );
    }

    // Each relative link in the skill leads to a file it serves, resolved against the folder of
    // the file that holds it, as a client resolves it against skill://qnx-mac.
    let uris: Vec<&str> = expected
        .iter()
        .map(|resource| resource["uri"].as_str().unwrap())
        .collect();
    let mut links = 0;
    for file in &files {
        let uri = format!("skill://qnx-mac/{file}");
        let folder = uri.rsplit_once('/').unwrap().0;
        for link in relative_links(&read_file(&skill.join(file)), folder) {
            assert!(uris.contains(&link.as_str()), "{file}: {link}");
            links += 1;
        }
    }
    assert!(links > 10, "{links}");
}

#[tokio::test(flavor = "multi_thread")]
async fn without_the_skill_folder_the_tools_are_served_alone() {
    let fixture = fixture();
    // The fixture's checkout has bin/qnx-mac and no skills/ folder.
    let server = fixture.start(&[], &[]).await;
    let info = server.client.peer_info().unwrap();
    let capabilities = serde_json::to_value(&info.capabilities).unwrap();
    assert!(capabilities.get("resources").is_none(), "{capabilities}");
    assert!(capabilities.get("extensions").is_none(), "{capabilities}");
    assert!(
        !info.instructions.as_deref().unwrap().contains("skill://"),
        "{:?}",
        info.instructions
    );
    assert_eq!(server.client.list_all_tools().await.unwrap().len(), 33);
    let status = server.call("qnx_status", json!({})).await;
    assert!(!is_error(&status), "{}", text(&status));
    // The client sends no skills/list to a server that didn't declare the extension, and the
    // server answers a resources/list it didn't declare with -32601.
    let error = server.client.list_resources(None).await.unwrap_err();
    assert_eq!(error_code(error), -32601);
    let (status, _, log) = server.close().await;
    assert!(status.success(), "{log}");
    assert!(
        log.contains("the qnx-mac skill isn't served") && log.contains("the tools work without it"),
        "{log}"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn a_skill_the_extension_cannot_serve_leaves_the_tools_alone() {
    let fixture = fixture();
    let skill = add_skill(&fixture);
    // A symbolic link inside the skill: the catalog refuses the whole skill, and says why.
    std::os::unix::fs::symlink("/etc/hosts", skill.join("references/hosts.md")).unwrap();
    let server = fixture.start(&[], &[]).await;
    let capabilities =
        serde_json::to_value(&server.client.peer_info().unwrap().capabilities).unwrap();
    assert!(capabilities.get("extensions").is_none(), "{capabilities}");
    assert_eq!(server.client.list_all_tools().await.unwrap().len(), 33);
    let (status, _, log) = server.close().await;
    assert!(status.success(), "{log}");
    assert!(
        log.contains("references/hosts.md") && log.contains("the qnx-mac skill isn't served"),
        "{log}"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn a_skill_edited_while_the_server_runs_is_listed_and_read_as_it_is_now() {
    use rmcp::model::{GetSkillRequestParams, ReadResourceRequestParams};
    let fixture = fixture();
    let skill = add_skill(&fixture);
    let server = fixture.start(&[], &[]).await;
    let digest_of = |entry: &Value, uri: &str| {
        entry["resources"]
            .as_array()
            .unwrap()
            .iter()
            .find(|resource| resource["uri"] == uri)
            .map(|resource| resource["digest"].as_str().unwrap().to_owned())
    };
    let uri = "skill://qnx-mac/references/mcp.md";
    let before = serde_json::to_value(server.client.list_skills(None).await.unwrap()).unwrap();
    let path = skill.join("references/mcp.md");
    let edited = format!("{}\nOne more line.\n", read_file(&path));
    std::fs::write(&path, &edited).unwrap();
    std::fs::write(skill.join("references/new.md"), "# New\n").unwrap();
    // Until the next listing, a read gets the bytes the last one described.
    let read = server
        .client
        .read_resource(ReadResourceRequestParams::new(uri))
        .await
        .unwrap();
    assert_ne!(
        serde_json::to_value(read).unwrap()["contents"][0]["text"],
        edited.as_str()
    );
    let got = server
        .client
        .get_skill(GetSkillRequestParams::new(SKILL_URI))
        .await
        .unwrap();
    let after = serde_json::to_value(got).unwrap()["skill"].clone();
    assert_ne!(digest_of(&before["skills"][0], uri), digest_of(&after, uri));
    assert_eq!(
        digest_of(&after, uri),
        Some(format!("sha256:{}", sha256(&path)))
    );
    assert!(digest_of(&after, "skill://qnx-mac/references/new.md").is_some());
    let read = server
        .client
        .read_resource(ReadResourceRequestParams::new(uri))
        .await
        .unwrap();
    assert_eq!(
        serde_json::to_value(read).unwrap()["contents"][0]["text"],
        edited.as_str()
    );
    server.close().await;
}

/// A failed request's JSON-RPC error code and message.
fn error_of(error: rmcp::service::ServiceError) -> (i32, String) {
    match error {
        rmcp::service::ServiceError::McpError(error) => (error.code.0, error.message.into_owned()),
        other => panic!("not an MCP error: {other}"),
    }
}

/// Sends a request as written, for parameters rmcp's own client wouldn't send.
async fn raw_request(
    server: &Server,
    method: &str,
    params: Option<Value>,
) -> Result<rmcp::model::ServerResult, rmcp::service::ServiceError> {
    server
        .client
        .send_request(rmcp::model::ClientRequest::CustomRequest(
            rmcp::model::CustomRequest::new(method, params),
        ))
        .await
}

/// The skill's listing, as JSON.
async fn skills_listed(server: &Server) -> Value {
    serde_json::to_value(server.client.list_skills(None).await.unwrap()).unwrap()
}

/// The text `resources/read` gives for `uri`.
async fn resource_text(server: &Server, uri: &str) -> String {
    let read = server
        .client
        .read_resource(rmcp::model::ReadResourceRequestParams::new(uri))
        .await
        .unwrap_or_else(|error| panic!("{uri}: {error}"));
    serde_json::to_value(read).unwrap()["contents"][0]["text"]
        .as_str()
        .unwrap()
        .to_owned()
}

/// How many times `text` is in the server's log so far.
fn logged(server: &Server, text: &str) -> usize {
    server.stderr.lock().unwrap().matches(text).count()
}

/// A step of a test: what breaks a skill, or what fixes it.
type Step<'a> = Box<dyn Fn() + 'a>;

#[tokio::test(flavor = "multi_thread")]
async fn a_skill_broken_while_the_server_runs_keeps_its_last_good_copy() {
    use rmcp::model::{GetSkillRequestParams, ReadResourceDirectoryRequestParams};
    use std::os::unix::fs::PermissionsExt as _;
    let fixture = fixture();
    let skill = add_skill(&fixture);
    let skills = skill.parent().unwrap().to_path_buf();
    let checkout = skills.parent().unwrap().to_path_buf();
    let skill_md = read_file(&skill.join("SKILL.md"));
    let mcp_md = skill.join("references/mcp.md");
    let set_mode = |path: &Path, mode: u32| {
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    };
    // Each way a skill can break while the server runs: what breaks it, what fixes it, and what the
    // log names as the reason.
    let cases: Vec<(&str, Step<'_>, Step<'_>, &str)> = vec![
        (
            "frontmatter broken",
            Box::new(|| {
                let broken = skill_md.replacen("license: ", "license: [unclosed ", 1);
                assert_ne!(broken, skill_md);
                std::fs::write(skill.join("SKILL.md"), broken).unwrap();
            }),
            Box::new(|| std::fs::write(skill.join("SKILL.md"), &skill_md).unwrap()),
            "SKILL.md",
        ),
        (
            "a link planted",
            Box::new(|| {
                std::os::unix::fs::symlink("/etc/hosts", skill.join("references/hosts.md"))
                    .unwrap();
            }),
            Box::new(|| std::fs::remove_file(skill.join("references/hosts.md")).unwrap()),
            "qnx-mac/references/hosts.md",
        ),
        (
            "a file made unreadable",
            Box::new(|| set_mode(&mcp_md, 0o000)),
            Box::new(|| set_mode(&mcp_md, 0o644)),
            "qnx-mac/references/mcp.md",
        ),
        (
            "the skill's folder removed",
            Box::new(|| std::fs::rename(&skill, checkout.join("skill.away")).unwrap()),
            Box::new(|| std::fs::rename(checkout.join("skill.away"), &skill).unwrap()),
            "qnx-mac is missing",
        ),
        (
            "skills/ removed",
            Box::new(|| std::fs::rename(&skills, checkout.join("skills.away")).unwrap()),
            Box::new(|| std::fs::rename(checkout.join("skills.away"), &skills).unwrap()),
            "cannot read",
        ),
    ];
    let server = fixture.start(&[], &[]).await;
    let refused = "the qnx-mac skill on disk can't be served now";
    let again = "the qnx-mac skill can be served again";
    for (round, (case, break_it, fix_it, why)) in cases.iter().enumerate() {
        let good = skills_listed(&server).await;
        let entry = good["skills"][0].clone();
        let files: Vec<String> = entry["resources"]
            .as_array()
            .unwrap()
            .iter()
            .map(|file| file["uri"].as_str().unwrap().to_owned())
            .collect();
        assert!(files.len() > 10, "{case}: {good}");
        let mut texts = Vec::new();
        for uri in &files {
            texts.push(resource_text(&server, uri).await);
        }

        break_it();
        // Listed twice: the same listing, from the last load that served the skill, and its bytes.
        for _ in 0..2 {
            assert_eq!(skills_listed(&server).await, good, "{case}");
        }
        let got = server
            .client
            .get_skill(GetSkillRequestParams::new(SKILL_URI))
            .await
            .unwrap_or_else(|error| panic!("{case}: {error}"));
        assert_eq!(serde_json::to_value(got).unwrap()["skill"], entry, "{case}");
        for (uri, text) in files.iter().zip(&texts) {
            assert_eq!(&resource_text(&server, uri).await, text, "{case}: {uri}");
        }
        let root = server
            .client
            .read_resource_directory(ReadResourceDirectoryRequestParams::new("skill://qnx-mac"))
            .await
            .unwrap_or_else(|error| panic!("{case}: {error}"));
        assert_eq!(
            serde_json::to_value(root).unwrap()["resources"]
                .as_array()
                .unwrap()
                .len(),
            2,
            "{case}"
        );
        // The reason is logged once, though three loads were dropped.
        assert!(
            eventually(Duration::from_secs(5), || logged(&server, refused)
                == round + 1)
            .await,
            "{case}: {}",
            server.stderr.lock().unwrap()
        );
        let log = server.stderr.lock().unwrap().clone();
        let line = log.lines().rfind(|line| line.contains(refused)).unwrap();
        assert!(line.contains(why), "{case}: {line}");

        // Fixed, and changed: the next listing serves the skill as it is now.
        fix_it();
        let edited = format!("{}\n{case}\n", read_file(&mcp_md));
        std::fs::write(&mcp_md, &edited).unwrap();
        let fixed = skills_listed(&server).await;
        let digest = fixed["skills"][0]["resources"]
            .as_array()
            .unwrap()
            .iter()
            .find(|file| file["uri"] == "skill://qnx-mac/references/mcp.md")
            .map(|file| file["digest"].clone());
        assert_eq!(
            digest,
            Some(json!(format!("sha256:{}", sha256(&mcp_md)))),
            "{case}"
        );
        assert_eq!(
            resource_text(&server, "skill://qnx-mac/references/mcp.md").await,
            edited,
            "{case}"
        );
        assert!(
            eventually(Duration::from_secs(5), || logged(&server, again)
                == round + 1)
            .await,
            "{case}: {}",
            server.stderr.lock().unwrap()
        );
    }
    let (status, _, log) = server.close().await;
    assert!(status.success(), "{log}");
    assert_eq!(log.matches(refused).count(), cases.len(), "{log}");
    // rmcp's own warnings went into the reasons, not the log.
    assert!(!log.contains("skipping skill"), "{log}");
}

#[tokio::test(flavor = "multi_thread")]
async fn a_change_on_disk_is_logged_once_not_at_every_reload() {
    let fixture = fixture();
    let skill = add_skill(&fixture);
    let mcp_md = skill.join("references/mcp.md");
    let server = fixture.start(&[], &[]).await;
    let changed = "the qnx-mac skill changed on disk";
    // Every listing loads the folder again; unchanged, none of them is a change.
    for _ in 0..3 {
        skills_listed(&server).await;
    }
    // Two changes, each listed three times: two lines.
    for edit in ["first", "second"] {
        let edited = format!("{}\n{edit}\n", read_file(&mcp_md));
        std::fs::write(&mcp_md, &edited).unwrap();
        for _ in 0..3 {
            skills_listed(&server).await;
        }
        assert_eq!(
            resource_text(&server, "skill://qnx-mac/references/mcp.md").await,
            edited
        );
    }
    let (status, _, log) = server.close().await;
    assert!(status.success(), "{log}");
    assert_eq!(log.matches(changed).count(), 2, "{log}");
}

#[tokio::test(flavor = "multi_thread")]
async fn only_the_skill_s_own_files_are_served() {
    use rmcp::model::{
        GetSkillRequestParams, ReadResourceDirectoryRequestParams, ReadResourceRequestParams,
    };
    let fixture = fixture();
    let skill = add_skill(&fixture);
    let own: Vec<String> = files_below(&skill)
        .iter()
        .map(|file| format!("skill://qnx-mac/{file}"))
        .collect();
    let skill_md = read_file(&skill.join("SKILL.md"));
    // Another skill beside it, and what editors and people leave in a skill's folder.
    let other = skill.parent().unwrap().join("other");
    std::fs::create_dir(&other).unwrap();
    std::fs::write(
        other.join("SKILL.md"),
        "---\nname: other\ndescription: Another skill.\n---\n# Other\n",
    )
    .unwrap();
    let strays = [
        "SKILL.md~",
        "#SKILL.md#",
        ".SKILL.md.swp",
        "4913",
        "notes.md",
        "notes.txt",
        "references/run.md~",
        "references/#run.md#",
        "references/run.md.swp",
        "references/.run.md.swp",
        "references/.hidden.md",
        "references/notes.txt",
        "references/sub/x.md",
        "extra/x.md",
    ];
    for stray in strays {
        let path = skill.join(stray);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, &skill_md).unwrap();
    }

    let server = fixture.start(&[], &[]).await;
    let listed = skills_listed(&server).await;
    let skills = listed["skills"].as_array().unwrap();
    assert_eq!(skills.len(), 1, "{listed}");
    let mut files: Vec<String> = skills[0]["resources"]
        .as_array()
        .unwrap()
        .iter()
        .map(|file| file["uri"].as_str().unwrap().to_owned())
        .collect();
    files.sort();
    assert_eq!(files, own);
    let got = server
        .client
        .get_skill(GetSkillRequestParams::new(SKILL_URI))
        .await
        .unwrap();
    assert_eq!(serde_json::to_value(got).unwrap()["skill"], skills[0]);
    let error = server
        .client
        .get_skill(GetSkillRequestParams::new("skill://other/SKILL.md"))
        .await
        .unwrap_err();
    assert_eq!(error_code(error), -32602);

    for stray in strays {
        for uri in [
            format!("skill://qnx-mac/{stray}"),
            format!("skill://qnx-mac/{}", stray.replace('#', "%23")),
        ] {
            let error = server
                .client
                .read_resource(ReadResourceRequestParams::new(&uri))
                .await
                .unwrap_err();
            assert_eq!(error_code(error), -32602, "{uri}");
        }
    }
    let error = server
        .client
        .read_resource(ReadResourceRequestParams::new("skill://other/SKILL.md"))
        .await
        .unwrap_err();
    assert_eq!(error_code(error), -32602);

    let resources =
        serde_json::to_value(server.client.list_resources(None).await.unwrap()).unwrap();
    assert_eq!(
        resources["resources"]
            .as_array()
            .unwrap()
            .iter()
            .map(|resource| resource["uri"].as_str().unwrap())
            .collect::<Vec<_>>(),
        [SKILL_URI]
    );
    let mut shown = Vec::new();
    for folder in ["skill://qnx-mac", "skill://qnx-mac/references"] {
        let listed = server
            .client
            .read_resource_directory(ReadResourceDirectoryRequestParams::new(folder))
            .await
            .unwrap();
        for child in serde_json::to_value(listed).unwrap()["resources"]
            .as_array()
            .unwrap()
        {
            shown.push(child["uri"].as_str().unwrap().to_owned());
        }
    }
    shown.sort();
    let mut expected = own.clone();
    expected.push("skill://qnx-mac/references".to_owned());
    expected.sort();
    assert_eq!(shown, expected);
    for folder in [
        "skill://qnx-mac/references/sub",
        "skill://qnx-mac/extra",
        "skill://other",
    ] {
        let error = server
            .client
            .read_resource_directory(ReadResourceDirectoryRequestParams::new(folder))
            .await
            .unwrap_err();
        assert_eq!(error_code(error), -32602, "{folder}");
    }
    let (status, _, log) = server.close().await;
    assert!(status.success(), "{log}");
}

#[tokio::test(flavor = "multi_thread")]
async fn every_list_refuses_a_cursor_the_server_never_issued() {
    use rmcp::model::{PaginatedRequestParams, ReadResourceDirectoryRequestParams};
    let fixture = fixture();
    add_skill(&fixture);
    for era in [Era::Initialize, Era::Discover] {
        let mut launch = fixture.launch(&[], &[]);
        launch.era = era;
        let server = Server::start(launch).await;
        let cursor = || Some(PaginatedRequestParams::default().with_cursor(Some("x".to_owned())));
        let tools = error_of(server.client.list_tools(cursor()).await.unwrap_err());
        assert_eq!(tools.0, -32602, "{era:?}");
        let skills = error_of(server.client.list_skills(cursor()).await.unwrap_err());
        let resources = error_of(server.client.list_resources(cursor()).await.unwrap_err());
        let mut request = ReadResourceDirectoryRequestParams::new("skill://qnx-mac");
        request.cursor = Some("x".to_owned());
        let directory = error_of(
            server
                .client
                .read_resource_directory(request)
                .await
                .unwrap_err(),
        );
        assert_eq!(
            [skills, resources, directory],
            [tools.clone(), tools.clone(), tools],
            "{era:?}"
        );
        // Without a cursor, the first and only page.
        assert_eq!(
            server.client.list_skills(None).await.unwrap().skills.len(),
            1
        );
        server.close().await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn requests_with_unreadable_parameters_get_invalid_params() {
    let fixture = fixture();
    add_skill(&fixture);
    for era in [Era::Initialize, Era::Discover] {
        let mut launch = fixture.launch(&[], &[]);
        launch.era = era;
        let server = Server::start(launch).await;
        // `arguments` is an object when present (the schema's type, not nullable): rmcp 3.13.0
        // refuses null, where 3.9.0 ran the tool with none.
        let error = raw_request(
            &server,
            "tools/call",
            Some(json!({"name": "qnx_status", "arguments": null})),
        )
        .await
        .unwrap_err();
        assert_eq!(error_code(error), -32602, "{era:?}");
        let ran = raw_request(&server, "tools/call", Some(json!({"name": "qnx_status"}))).await;
        assert!(ran.is_ok(), "{era:?}: {ran:?}");
        // The skill's methods without their parameters, or with ones of the wrong type.
        for (method, params) in [
            ("skills/get", None),
            ("skills/get", Some(json!({}))),
            ("skills/get", Some(json!({"uri": 5}))),
            ("resources/read", None),
            ("resources/read", Some(json!({"uri": null}))),
            ("resources/directory/read", None),
        ] {
            let (code, message) = error_of(
                raw_request(&server, method, params.clone())
                    .await
                    .unwrap_err(),
            );
            assert_eq!(code, -32602, "{era:?}: {method} {params:?}: {message}");
            assert!(message.contains(method), "{message}");
        }
        // A method the server doesn't have is still -32601.
        let error = raw_request(&server, "skills/nope", None).await.unwrap_err();
        assert_eq!(error_code(error), -32601, "{era:?}");
        server.close().await;
    }
    // Without the skill, its methods are ones the server doesn't have.
    let fixture = self::fixture();
    let server = fixture.start(&[], &[]).await;
    let error = raw_request(&server, "skills/get", None).await.unwrap_err();
    assert_eq!(error_code(error), -32601);
    server.close().await;
}

/// A file's text.
fn read_file(path: &Path) -> String {
    std::fs::read_to_string(path).unwrap()
}
