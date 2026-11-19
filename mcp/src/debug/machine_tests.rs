//! The session state machine, driven with records and times and no processes.

use std::time::{Duration, Instant};

use super::*;
use crate::debug::mi::parse_line;

struct Harness {
    machine: Machine,
    now: Instant,
    next_id: u64,
}

fn record(line: &str) -> Record {
    parse_line(line.as_bytes()).unwrap_or_else(|error| panic!("{line}: {error}"))
}

fn writes(actions: &[Action]) -> Vec<String> {
    actions
        .iter()
        .filter_map(|action| match action {
            Action::Write(line) => Some(line.trim_end().to_owned()),
            _ => None,
        })
        .collect()
}

fn replies(actions: &[Action]) -> Vec<(RequestId, Result<Outcome, Refusal>)> {
    actions
        .iter()
        .filter_map(|action| match action {
            Action::Reply(id, result) => Some((*id, result.clone())),
            _ => None,
        })
        .collect()
}

#[track_caller]
fn none<T: std::fmt::Debug>(items: &[T]) {
    assert_eq!(items.len(), 0, "expected nothing: {items:?}");
}

fn reply(actions: &[Action]) -> Result<Outcome, Refusal> {
    let all = replies(actions);
    assert_eq!(all.len(), 1, "expected one reply in {actions:?}");
    all.into_iter().next().unwrap().1
}

/// `-thread-info`'s answer for a process with one thread, after `^`.
const ONE_THREAD: &str = r#"done,threads=[{id="1",target-id="Thread 1",frame={level="0",addr="0x1",func="__nanosleep"},state="stopped"}],current-thread-id="1""#;

const MAIN_STOP: &str = r#"*stopped,reason="breakpoint-hit",disp="del",bkptno="1",frame={addr="0x401000",func="main",args=[],file="threads.cpp",fullname="/Users/user/threads.cpp",line="40"},thread-id="1",stopped-threads="all""#;

impl Harness {
    fn new(mode: Mode) -> Self {
        let now = Instant::now();
        Self {
            machine: Machine::new(mode, now, Duration::from_secs(600)),
            now,
            next_id: 1,
        }
    }

    fn launch() -> Self {
        Self::new(Mode::Launch {
            breakpoints: Vec::new(),
            stop_at: StopAt::Main,
        })
    }

    fn feed(&mut self, line: &str) -> Vec<Action> {
        self.machine.on_record(&record(line), self.now)
    }

    fn submit(&mut self, request: Request) -> (RequestId, Vec<Action>) {
        let id = RequestId::new(self.next_id);
        self.next_id += 1;
        let actions = self.machine.submit(id, request, self.now);
        (id, actions)
    }

    fn advance(&mut self, by: Duration) -> Vec<Action> {
        self.now += by;
        self.machine.on_tick(self.now)
    }

    /// Answers the setup commands with ^done until the last expected one, checking each line.
    fn answer_setup(&mut self, expected: &[&str]) -> Vec<Action> {
        let mut actions = self.feed("(gdb) ");
        let mut last = Vec::new();
        for (i, want) in expected.iter().enumerate() {
            let sent = writes(&actions);
            assert_eq!(sent.len(), 1, "step {i}: {actions:?}");
            let line = &sent[0];
            let (token, command) = line.split_once('-').unwrap();
            assert!(
                command.starts_with(want),
                "step {i}: sent {line}, wanted {want}"
            );
            let answer = if command.starts_with("exec-run") {
                "running"
            } else if command.starts_with("thread-info") {
                ONE_THREAD
            } else {
                "done"
            };
            actions = self.feed(&format!("{token}^{answer}"));
            last.clone_from(&actions);
        }
        last
    }

    fn stopped_at_main() -> Self {
        let mut harness = Self::launch();
        harness.answer_setup(&[
            "interpreter-exec console",
            "gdb-set print elements",
            "gdb-set print repeats",
            "gdb-set max-value-size",
            "break-insert -t -f -- \"main\"",
            "exec-run",
        ]);
        assert_eq!(harness.machine.phase(), Phase::Running);
        harness.feed(MAIN_STOP);
        assert_eq!(harness.machine.phase(), Phase::Stopped);
        harness
    }

    fn token_of(line: &str) -> &str {
        line.split_once('-').unwrap().0
    }
}

// ---------------------------------------------------------------------------------------- start

#[test]
fn nothing_is_sent_before_the_prompt_and_the_guard_goes_first() {
    let mut harness = Harness::launch();
    none(&writes(
        &harness.feed(r#"~"Reading symbols from threads...\n""#),
    ));
    none(&writes(&harness.feed(r#"&"set confirm off\n""#)));
    let sent = writes(&harness.feed("(gdb) "));
    assert_eq!(
        sent,
        [format!(
            "1{}",
            shell_guard_command()
                .line(MiToken::new(1))
                .unwrap()
                .trim_end()
                .trim_start_matches('1')
        )]
    );
    assert!(
        sent[0].starts_with("1-interpreter-exec console \"python exec("),
        "{sent:?}"
    );
    // A second prompt doesn't start the setup again.
    none(&writes(&harness.feed("(gdb) ")));
}

#[test]
fn the_guard_command_is_the_one_tested_on_qnx() {
    let line = shell_guard_command().line(MiToken::new(5)).unwrap();
    // One line, with the Python's newlines as escapes for Python, which MI's quoting escapes again.
    assert_eq!(line.matches('\n').count(), 1);
    assert!(line.starts_with(r#"5-interpreter-exec console "python exec(\"class QnxMacRefused(gdb.Function):\\n    def __init__(self, name):\\n"#), "{line}");
    assert!(line.contains(r#"raise gdb.GdbError(\\\"$\\\" + self.refused + \\\" is turned off by qnx-mac's MCP server\\\")\\nQnxMacRefused(\\\"_shell\\\")\\n\")""#), "{line}");
    // Decoded back from MI it is exactly `python exec("...")` with SHELL_GUARD_PYTHON as a literal.
    let Ok(Record::Stream { text, .. }) =
        parse_line(format!("~{}", line.trim_end().split_once(" console ").unwrap().1).as_bytes())
    else {
        panic!("not a c-string");
    };
    let literal = text
        .strip_prefix("python exec(")
        .unwrap()
        .strip_suffix(')')
        .unwrap();
    let decoded = literal
        .trim_matches('"')
        .replace("\\n", "\n")
        .replace("\\\"", "\"");
    assert_eq!(decoded, SHELL_GUARD_PYTHON);
}

#[test]
fn a_launch_inserts_breakpoints_stops_at_main_and_reports_the_stop() {
    let mut harness = Harness::new(Mode::Launch {
        breakpoints: vec!["threads.cpp:22".into(), "worker".into()],
        stop_at: StopAt::Main,
    });
    harness.answer_setup(&[
        "interpreter-exec",
        "gdb-set print elements 200",
        "gdb-set print repeats 10",
        "gdb-set max-value-size 1048576",
        "break-insert -f -- \"threads.cpp:22\"",
        "break-insert -f -- \"worker\"",
        "break-insert -t -f -- \"main\"",
        "exec-run",
    ]);
    let snapshot = harness.machine.snapshot();
    assert_eq!(
        (snapshot.phase, snapshot.generation),
        (Phase::Running, Generation(1))
    );
    harness.feed(r#"*running,thread-id="all""#);
    harness.feed(MAIN_STOP);
    let snapshot = harness.machine.snapshot();
    assert_eq!(snapshot.phase, Phase::Stopped);
    let stop = snapshot.stop.unwrap();
    assert_eq!(stop.reason, Some(StopReason::BreakpointHit));
    assert_eq!(stop.frame.unwrap().function.as_deref(), Some("main"));
}

#[test]
fn first_breakpoint_skips_the_main_breakpoint() {
    let mut harness = Harness::new(Mode::Launch {
        breakpoints: vec!["compute".into()],
        stop_at: StopAt::FirstBreakpoint,
    });
    harness.answer_setup(&[
        "interpreter-exec",
        "gdb-set",
        "gdb-set",
        "gdb-set",
        "break-insert -f -- \"compute\"",
        "exec-run",
    ]);
    assert_eq!(harness.machine.phase(), Phase::Running);
}

#[test]
fn an_attach_reports_where_the_process_is() {
    let mut harness = Harness::new(Mode::Attach);
    // GDB's attach in the session file may report a stop before the prompt; it is not the state yet.
    harness.feed(r#"*stopped,frame={addr="0x1",func="__nanosleep"},thread-id="1""#);
    assert_eq!(harness.machine.phase(), Phase::Starting);
    let actions = harness.answer_setup(&[
        "interpreter-exec",
        "gdb-set",
        "gdb-set",
        "gdb-set",
        "thread-info",
    ]);
    none(&writes(&actions));
    let snapshot = harness.machine.snapshot();
    assert_eq!(snapshot.phase, Phase::Stopped);
    assert_eq!(snapshot.stop.unwrap().reason, Some(StopReason::Attached));
}

/// What GDB on QNX said for a pid with no process, and for one another GDB was attached to.
#[test]
fn an_attach_that_finds_no_process_is_a_failed_start() {
    for mode in [Mode::Attach, Mode::Core] {
        let mut harness = Harness::new(mode.clone());
        harness.feed(r#"~"Remote target is little-endian\n""#);
        harness.feed(r#"&"/tmp/tmp.zxdyW9xr7v:9: Error in sourced command file:\n""#);
        harness.feed(r#"&"Failed to attach\n""#);
        let mut actions = harness.feed("(gdb) ");
        for _ in 0..4 {
            let token = Harness::token_of(&writes(&actions)[0]).to_owned();
            actions = harness.feed(&format!("{token}^done"));
        }
        assert_eq!(writes(&actions), ["5-thread-info"]);
        harness.feed(r#"&"No inferior.\n""#);
        let actions = harness.feed("5^done,threads=[]");
        assert!(
            writes(&actions)
                .last()
                .is_some_and(|line| line.ends_with("-gdb-exit")),
            "{actions:?}"
        );
        harness.machine.on_exit(
            ChildStatus {
                code: Some(0),
                signal: None,
            },
            String::new(),
            harness.now,
        );
        let ended = harness.machine.snapshot().ended.unwrap();
        assert_eq!(ended.reason, EndReason::StartFailed, "{mode:?}");
        let message = ended.gdb_message.unwrap();
        assert!(
            message.ends_with(": Failed to attach") && !message.contains("sourced"),
            "{message}"
        );
    }
}

#[test]
fn an_attach_takes_the_current_thread_s_frame() {
    let mut harness = Harness::new(Mode::Attach);
    let mut actions = harness.feed("(gdb) ");
    for _ in 0..4 {
        let token = Harness::token_of(&writes(&actions)[0]).to_owned();
        actions = harness.feed(&format!("{token}^done"));
    }
    assert_eq!(writes(&actions), ["5-thread-info"]);
    harness.feed(r#"5^done,threads=[{id="1",target-id="Thread 1",frame={level="0",addr="0x2",func="sleep",file="unistd.c",line="12"},state="stopped"}],current-thread-id="1""#);
    let stop = harness.machine.snapshot().stop.unwrap();
    assert_eq!(
        (stop.reason, stop.thread),
        (Some(StopReason::Attached), Some(1))
    );
    assert_eq!(stop.frame.unwrap().function.as_deref(), Some("sleep"));
}

#[test]
fn a_core_file_is_stopped_and_cannot_be_resumed() {
    let mut harness = Harness::new(Mode::Core);
    harness.answer_setup(&[
        "interpreter-exec",
        "gdb-set",
        "gdb-set",
        "gdb-set",
        "thread-info",
    ]);
    assert_eq!(
        harness.machine.snapshot().stop.unwrap().reason,
        Some(StopReason::Core)
    );
    let (_, actions) = harness.submit(Request::Resume {
        action: ResumeAction::Continue,
        thread: None,
    });
    assert_eq!(reply(&actions), Err(Refusal::CoreFile));
    // Inspection works.
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    assert_eq!(writes(&actions), ["6-break-list"]);
}

#[test]
fn tools_are_refused_while_starting() {
    let mut harness = Harness::launch();
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    assert_eq!(reply(&actions), Err(Refusal::Starting));
    let (_, actions) = harness.submit(Request::Interrupt);
    assert_eq!(reply(&actions), Err(Refusal::Starting));
}

#[test]
fn a_refused_guard_ends_the_session() {
    let mut harness = Harness::launch();
    harness.feed("(gdb) ");
    let actions =
        harness.feed(r#"1^error,msg="Python scripting is not supported in this copy of GDB.""#);
    assert!(actions.contains(&Action::CloseInput));
    assert!(
        writes(&actions)
            .iter()
            .any(|line| line.ends_with("-gdb-exit")),
        "{actions:?}"
    );
    harness.machine.on_output_closed(harness.now);
    let actions = harness.machine.on_exit(
        ChildStatus {
            code: Some(0),
            signal: None,
        },
        String::new(),
        harness.now,
    );
    none(&actions);
    let ended = harness.machine.snapshot().ended.unwrap();
    assert_eq!(ended.reason, EndReason::SetupFailed);
    assert_eq!(
        ended.gdb_message.as_deref(),
        Some("Python scripting is not supported in this copy of GDB.")
    );
}

#[test]
fn qnx_mac_failing_before_gdb_starts_is_a_failed_start() {
    let mut harness = Harness::launch();
    harness.machine.on_output_closed(harness.now);
    harness.machine.on_exit(
        ChildStatus {
            code: Some(126),
            signal: None,
        },
        "qnx-mac: no persistent VM is running\n".into(),
        harness.now,
    );
    let ended = harness.machine.snapshot().ended.unwrap();
    assert_eq!(
        (ended.reason, ended.exit_status),
        (EndReason::StartFailed, Some(126))
    );
    assert!(ended.stderr_tail.contains("no persistent VM"));
}

#[test]
fn a_start_that_takes_too_long_is_given_up() {
    let mut harness = Harness::launch();
    none(&harness.advance(limits::SESSION_START.saturating_sub(Duration::from_secs(1))));
    let actions = harness.advance(Duration::from_secs(2));
    assert_eq!(actions, [Action::CloseInput, Action::Terminate]);
    harness.machine.on_exit(
        ChildStatus {
            code: None,
            signal: Some(15),
        },
        String::new(),
        harness.now,
    );
    assert_eq!(
        harness.machine.snapshot().ended.unwrap().reason,
        EndReason::StartTimedOut
    );
}

// ---------------------------------------------------------------------------------------- stops

#[test]
fn stops_for_each_reason() {
    for (line, reason, phase) in [
        (
            r#"*stopped,reason="end-stepping-range",frame={func="compute",line="23"},thread-id="2""#,
            StopReason::EndSteppingRange,
            Phase::Stopped,
        ),
        (
            r#"*stopped,reason="signal-received",signal-name="SIGSEGV",signal-meaning="Segmentation fault",frame={func="raise"},thread-id="1""#,
            StopReason::SignalReceived,
            Phase::Stopped,
        ),
        (
            r#"*stopped,reason="watchpoint-trigger",wpt={number="3",exp="grand_total"},value={old="0",new="200"},frame={func="worker"},thread-id="2""#,
            StopReason::WatchpointTrigger,
            Phase::Stopped,
        ),
        (
            r#"*stopped,reason="exited-normally""#,
            StopReason::ExitedNormally,
            Phase::Exited,
        ),
        (
            r#"*stopped,reason="exited",exit-code="03""#,
            StopReason::Exited,
            Phase::Exited,
        ),
        (
            r#"*stopped,reason="exited-signalled",signal-name="SIGKILL",signal-meaning="Killed""#,
            StopReason::ExitedSignalled,
            Phase::Exited,
        ),
    ] {
        let mut harness = Harness::stopped_at_main();
        let (_, actions) = harness.submit(Request::Resume {
            action: ResumeAction::Continue,
            thread: None,
        });
        let token = Harness::token_of(&writes(&actions)[0]).to_owned();
        let actions = harness.feed(&format!("{token}^running"));
        assert_eq!(reply(&actions), Ok(Outcome::Resumed(Generation(2))));
        harness.feed(line);
        let snapshot = harness.machine.snapshot();
        assert_eq!(snapshot.phase, phase, "{line}");
        assert_eq!(snapshot.stop.unwrap().reason, Some(reason), "{line}");
        assert_eq!(snapshot.generation, Generation(2));
    }
}

#[test]
fn an_exited_program_can_list_breakpoints_but_not_resume() {
    let mut harness = Harness::stopped_at_main();
    let (_, actions) = harness.submit(Request::Resume {
        action: ResumeAction::Continue,
        thread: None,
    });
    let token = Harness::token_of(&writes(&actions)[0]).to_owned();
    harness.feed(&format!("{token}^running"));
    harness.feed(r#"*stopped,reason="exited",exit-code="07""#);
    assert_eq!(harness.machine.snapshot().stop.unwrap().exit_code, Some(7));
    let (_, actions) = harness.submit(Request::Resume {
        action: ResumeAction::Next,
        thread: None,
    });
    assert_eq!(reply(&actions), Err(Refusal::Exited));
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Stack {
        threads: ThreadSelection::All,
        max_frames: 8,
    }));
    assert_eq!(reply(&actions), Err(Refusal::Exited));
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    assert_eq!(writes(&actions).len(), 1);
}

#[test]
fn commands_are_refused_while_the_program_runs_but_an_interrupt_goes_through() {
    let mut harness = Harness::stopped_at_main();
    let (_, actions) = harness.submit(Request::Resume {
        action: ResumeAction::Continue,
        thread: None,
    });
    let token = Harness::token_of(&writes(&actions)[0]).to_owned();
    harness.feed(&format!("{token}^running"));
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Variables {
        thread: None,
        frame: FrameLevel::INNERMOST,
        max_value_bytes: 100,
    }));
    assert_eq!(reply(&actions), Err(Refusal::Running));
    none(&writes(&actions));

    let (_, actions) = harness.submit(Request::Interrupt);
    assert_eq!(reply(&actions), Ok(Outcome::InterruptSent(Generation(2))));
    let sent = writes(&actions);
    assert_eq!(sent.len(), 1);
    assert!(sent[0].ends_with("-exec-interrupt"));
    let interrupt_token = Harness::token_of(&sent[0]).to_owned();
    // debug-input.pl rewrites the stop to SIGINT, and answers the interrupt's token with ^done.
    harness.feed(r#"*stopped,reason="signal-received",signal-name="SIGINT",signal-meaning="Interrupt",frame={func="sleep"},thread-id="1""#);
    assert_eq!(harness.machine.phase(), Phase::Stopped);
    // The interrupt's ^done ends nothing else.
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    let list_token = Harness::token_of(&writes(&actions)[0]).to_owned();
    none(&replies(&harness.feed(&format!("{interrupt_token}^done"))));
    let actions = harness.feed(&format!(
        "{list_token}^done,BreakpointTable={{nr_rows=\"0\",body=[]}}"
    ));
    assert_eq!(reply(&actions), Ok(Outcome::Breakpoints(Vec::new())));
    // An interrupt when stopped changes nothing.
    let (_, actions) = harness.submit(Request::Interrupt);
    assert_eq!(reply(&actions), Ok(Outcome::NotRunning));
    none(&writes(&actions));
}

#[test]
fn a_thread_lost_as_gdb_resumes_is_relayed_and_the_run_goes_on() {
    // What qnx-mac relays when GDB resumes from a thread that has just ended and qnx-mac resumes the
    // program from a live one: GDB's message, qnx-mac's note, extra prompts, a second *running.
    let mut harness = Harness::stopped_at_main();
    let (_, actions) = harness.submit(Request::Resume {
        action: ResumeAction::Continue,
        thread: None,
    });
    let token = Harness::token_of(&writes(&actions)[0]).to_owned();
    harness.feed(&format!("{token}^running"));
    for line in [
        r#"*running,thread-id="all""#,
        "(gdb) ",
        r#"&"PC register is not available\n""#,
        r#"&"qnx-mac: a thread ended as GDB resumed the program, and GDB left it stopped; resuming it\n""#,
        "(gdb) ",
        "(gdb) ",
        r#"*running,thread-id="all""#,
    ] {
        none(&writes(&harness.feed(line)));
        assert_eq!(harness.machine.phase(), Phase::Running, "after {line}");
    }
    harness.feed(r#"*stopped,reason="exited-normally""#);
    let snapshot = harness.machine.snapshot();
    assert_eq!(snapshot.phase, Phase::Exited);
    assert_eq!(snapshot.generation, Generation(2), "one run, one stop");
    // GDB's message went with no command, so the next one's answer doesn't carry it.
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    let list = Harness::token_of(&writes(&actions)[0]).to_owned();
    let actions = harness.feed(&format!("{list}^error,msg=\"No breakpoints.\""));
    assert_eq!(
        reply(&actions),
        Err(Refusal::Gdb {
            message: "No breakpoints.".into(),
            log: String::new()
        })
    );
}

#[test]
fn a_look_in_a_frame_names_the_stop_s_thread_or_no_frame_at_all() {
    // GDB refuses --frame without --thread, as real QNX showed.
    let mut harness = Harness::stopped_at_main();
    let variables = || {
        Request::Inspect(Inspect::Variables {
            thread: None,
            frame: FrameLevel::INNERMOST,
            max_value_bytes: 100,
        })
    };
    let outcome = run_op(
        &mut harness,
        variables(),
        &[
            (
                "stack-list-variables --thread 1 --frame 0 --simple-values",
                "^done,variables=[]",
            ),
            (
                "stack-list-variables --thread 1 --frame 0 --all-values",
                "^done,variables=[]",
            ),
        ],
    );
    assert!(outcome.is_ok(), "{outcome:?}");
    // A stop that names no thread: the innermost frame is the selected one.
    let (_, actions) = harness.submit(Request::Resume {
        action: ResumeAction::Continue,
        thread: None,
    });
    let token = Harness::token_of(&writes(&actions)[0]).to_owned();
    harness.feed(&format!("{token}^running"));
    harness.feed(r#"*stopped,reason="signal-received",signal-name="SIGSEGV",signal-meaning="Segmentation fault",frame={func="f"}"#);
    let outcome = run_op(
        &mut harness,
        variables(),
        &[
            ("stack-list-variables --simple-values", "^done,variables=[]"),
            ("stack-list-variables --all-values", "^done,variables=[]"),
        ],
    );
    assert!(outcome.is_ok(), "{outcome:?}");
}

#[test]
fn commands_queue_while_stopped_and_run_in_order() {
    let mut harness = Harness::stopped_at_main();
    let (first, actions) = harness.submit(Request::Inspect(Inspect::Evaluate {
        expression: "grand_total".into(),
        thread: Some(ThreadId::new(2)),
        frame: FrameLevel::new(1),
        format: ValueFormat::Natural,
    }));
    let sent = writes(&actions);
    assert_eq!(sent.len(), 1);
    assert!(
        sent[0].ends_with("-data-evaluate-expression --thread 2 --frame 1 \"grand_total\""),
        "{sent:?}"
    );
    let (second, actions) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    none(&actions);
    let token = Harness::token_of(&sent[0]).to_owned();
    let actions = harness.feed(&format!("{token}^done,value=\"42\""));
    let all = replies(&actions);
    assert_eq!(
        all,
        [(
            first,
            Ok(Outcome::Evaluated {
                value: "42".into(),
                truncated: false
            })
        )]
    );
    let sent = writes(&actions);
    assert_eq!(sent.len(), 1);
    assert!(sent[0].ends_with("-break-list"));
    let actions = harness.feed(&format!(
        "{}^done,BreakpointTable={{body=[]}}",
        Harness::token_of(&sent[0])
    ));
    assert_eq!(
        replies(&actions),
        [(second, Ok(Outcome::Breakpoints(Vec::new())))]
    );
}

#[test]
fn the_queue_has_a_limit() {
    let mut harness = Harness::stopped_at_main();
    let list = || Request::Inspect(Inspect::Breakpoint(BreakpointAction::List));
    harness.submit(list());
    for _ in 0..limits::SESSION_QUEUE {
        let (_, actions) = harness.submit(list());
        none(&actions);
    }
    let (_, actions) = harness.submit(list());
    assert_eq!(
        reply(&actions),
        Err(Refusal::QueueFull(limits::SESSION_QUEUE))
    );
}

#[test]
fn a_queued_command_behind_a_resume_is_refused_when_its_turn_comes() {
    let mut harness = Harness::stopped_at_main();
    let (_, actions) = harness.submit(Request::Resume {
        action: ResumeAction::Next,
        thread: Some(ThreadId::new(1)),
    });
    let sent = writes(&actions);
    assert!(sent[0].ends_with("-exec-next --thread 1"), "{sent:?}");
    let (queued, actions) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    none(&actions);
    let actions = harness.feed(&format!("{}^running", Harness::token_of(&sent[0])));
    let all = replies(&actions);
    assert!(all.contains(&(queued, Err(Refusal::Running))), "{all:?}");
    none(&writes(&actions));
}

#[test]
fn a_late_stop_does_not_end_the_next_command_and_an_evaluation_s_stop_is_published() {
    let mut harness = Harness::stopped_at_main();
    assert_eq!(harness.machine.snapshot().generation, Generation(1));
    // An evaluation calls a function that hits a breakpoint: GDB reports a stop and an error.
    let (id, actions) = harness.submit(Request::Inspect(Inspect::Evaluate {
        expression: "compute(1, 2)".into(),
        thread: None,
        frame: FrameLevel::INNERMOST,
        format: ValueFormat::Natural,
    }));
    let token = Harness::token_of(&writes(&actions)[0]).to_owned();
    let actions = harness.feed(r#"*stopped,reason="breakpoint-hit",bkptno="2",frame={func="compute",line="22"},thread-id="1""#);
    assert!(
        replies(&actions).is_empty(),
        "the stop ends no command: {actions:?}"
    );
    let snapshot = harness.machine.snapshot();
    assert_eq!(
        snapshot.generation,
        Generation(2),
        "a stop nobody resumed for is a new generation"
    );
    assert_eq!(snapshot.stop.unwrap().breakpoint, Some(2));
    let actions = harness.feed(&format!("{token}^error,msg=\"The program being debugged stopped while in a function called from GDB.\""));
    assert_eq!(
        replies(&actions),
        [(
            id,
            Err(Refusal::Gdb {
                message: "The program being debugged stopped while in a function called from GDB."
                    .into(),
                log: String::new()
            })
        )]
    );
    // A result with a token that isn't in flight is ignored.
    none(&harness.feed("999^done"));
}

#[test]
fn errors_carry_gdb_s_own_messages() {
    let mut harness = Harness::stopped_at_main();
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Memory {
        address: "0".into(),
        bytes: 16,
        thread: None,
        frame: FrameLevel::INNERMOST,
    }));
    let token = Harness::token_of(&writes(&actions)[0]).to_owned();
    harness.feed(r#"&"warning: something\n""#);
    let actions = harness.feed(&format!("{token}^error,msg=\"Unable to read memory.\""));
    assert_eq!(
        reply(&actions),
        Err(Refusal::Gdb {
            message: "Unable to read memory.".into(),
            log: "warning: something".into()
        })
    );
}

#[test]
fn a_command_that_times_out_is_interrupted_then_the_session_is_broken() {
    let mut harness = Harness::stopped_at_main();
    let (id, actions) = harness.submit(Request::Inspect(Inspect::Evaluate {
        expression: "spin()".into(),
        thread: None,
        frame: FrameLevel::INNERMOST,
        format: ValueFormat::Natural,
    }));
    assert_eq!(writes(&actions).len(), 1);
    let (queued, _) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    none(&harness.advance(limits::MI_COMMAND.saturating_sub(Duration::from_millis(1))));
    let actions = harness.advance(Duration::from_millis(1));
    let sent = writes(&actions);
    assert_eq!(sent.len(), 1);
    assert!(sent[0].ends_with("-exec-interrupt"));
    let actions = harness.advance(limits::MI_INTERRUPT_GRACE);
    let all = replies(&actions);
    assert!(all.contains(&(id, Err(Refusal::NoAnswer))), "{all:?}");
    assert!(all.contains(&(queued, Err(Refusal::Stopping))), "{all:?}");
    assert!(actions.contains(&Action::CloseInput));
    // Still nothing: SIGTERM after the exit wait, SIGKILL after the term wait.
    assert_eq!(harness.advance(limits::STOP_EXIT_WAIT), [Action::Terminate]);
    assert_eq!(harness.advance(limits::STOP_TERM_WAIT), [Action::Kill]);
    harness.machine.on_exit(
        ChildStatus {
            code: None,
            signal: Some(9),
        },
        String::new(),
        harness.now,
    );
    let ended = harness.machine.snapshot().ended.unwrap();
    assert_eq!(ended.reason, EndReason::GdbStoppedAnswering);
}

#[test]
fn a_command_answered_after_the_interrupt_completes() {
    let mut harness = Harness::stopped_at_main();
    let (id, actions) = harness.submit(Request::Inspect(Inspect::Evaluate {
        expression: "slow()".into(),
        thread: None,
        frame: FrameLevel::INNERMOST,
        format: ValueFormat::Natural,
    }));
    let token = Harness::token_of(&writes(&actions)[0]).to_owned();
    harness.advance(limits::MI_COMMAND);
    let actions = harness.feed(&format!("{token}^done,value=\"1\""));
    assert_eq!(
        replies(&actions),
        [(
            id,
            Ok(Outcome::Evaluated {
                value: "1".into(),
                truncated: false
            })
        )]
    );
    none(&harness.advance(limits::MI_INTERRUPT_GRACE));
    assert_eq!(harness.machine.phase(), Phase::Stopped);
}

#[test]
fn gdb_dying_answers_the_command_in_flight_and_three_queued() {
    let mut harness = Harness::stopped_at_main();
    let list = || Request::Inspect(Inspect::Breakpoint(BreakpointAction::List));
    let ids: Vec<_> = (0..4).map(|_| harness.submit(list()).0).collect();
    let actions = harness.machine.on_output_closed(harness.now);
    let refused: Vec<_> = replies(&actions).into_iter().map(|(id, _)| id).collect();
    assert_eq!(refused, ids);
    let actions = harness.machine.on_exit(
        ChildStatus {
            code: Some(1),
            signal: None,
        },
        "Segmentation fault\n".into(),
        harness.now,
    );
    none(&actions);
    let snapshot = harness.machine.snapshot();
    assert_eq!(snapshot.phase, Phase::Ended);
    let ended = snapshot.ended.unwrap();
    assert_eq!(
        (ended.reason, ended.exit_status),
        (EndReason::GdbExited, Some(1))
    );
    // Later calls get the end, and a stop reports it.
    let (_, actions) = harness.submit(list());
    assert!(
        matches!(reply(&actions), Err(Refusal::Ended(ended)) if ended.reason == EndReason::GdbExited)
    );
    let (_, actions) = harness.submit(Request::Stop(EndReason::Stopped));
    assert!(matches!(
        reply(&actions),
        Ok(Outcome::Stopped(StopReport {
            exit_status: Some(1),
            ..
        }))
    ));
    assert_eq!(harness.machine.next_deadline(), None);
}

#[test]
fn an_idle_session_is_stopped() {
    let mut harness = Harness::stopped_at_main();
    let idle = Duration::from_secs(600);
    none(&harness.advance(idle.saturating_sub(Duration::from_secs(1))));
    harness.machine.touch(harness.now);
    assert!(
        harness
            .advance(idle.saturating_sub(Duration::from_secs(1)))
            .is_empty(),
        "a tool call resets the timer"
    );
    let actions = harness.advance(Duration::from_secs(1));
    assert!(
        writes(&actions)
            .iter()
            .any(|line| line.ends_with("-gdb-exit")),
        "{actions:?}"
    );
    harness.machine.on_exit(
        ChildStatus {
            code: Some(0),
            signal: None,
        },
        String::new(),
        harness.now,
    );
    assert_eq!(
        harness.machine.snapshot().ended.unwrap().reason,
        EndReason::IdleTimeout
    );
}

// ---------------------------------------------------------------------------------------- stopping

#[test]
fn stopping_a_stopped_launch_exits_gdb_which_kills_the_program() {
    let mut harness = Harness::stopped_at_main();
    let (id, actions) = harness.submit(Request::Stop(EndReason::Stopped));
    let sent = writes(&actions);
    assert_eq!(sent.len(), 1);
    assert!(sent[0].ends_with("-gdb-exit"));
    assert!(actions.contains(&Action::CloseInput));
    none(&replies(&actions));
    none(&harness.feed(&format!("{}^exit", Harness::token_of(&sent[0]))));
    harness.machine.on_output_closed(harness.now);
    let actions = harness.machine.on_exit(
        ChildStatus {
            code: Some(0),
            signal: None,
        },
        String::new(),
        harness.now,
    );
    assert_eq!(
        replies(&actions),
        [(
            id,
            Ok(Outcome::Stopped(StopReport {
                program: ProgramFate::Killed,
                cleanup: Cleanup::Clean,
                exit_status: Some(0)
            }))
        )]
    );
    assert_eq!(
        harness.machine.snapshot().ended.unwrap().reason,
        EndReason::Stopped
    );
}

#[test]
fn stopping_reports_what_gdb_did_with_the_program() {
    for (line, fate) in [
        (r#"~"[Inferior 1 (pid 77) killed]\n""#, ProgramFate::Killed),
        // The kill before -gdb-exit failed ("Process 77 has no active threads!"): GDB detached,
        // and qnx-mac's teardown ends the program.
        (
            r#"~"[Inferior 1 (pid 77) detached]\n""#,
            ProgramFate::Detached,
        ),
        // Something else on the console changes nothing.
        (
            r#"~"[Inferior 1 (pid 77) went away]\n""#,
            ProgramFate::Killed,
        ),
        (
            r#"@"[Inferior 1 (pid 77) detached]\n""#,
            ProgramFate::Killed,
        ),
    ] {
        let mut harness = Harness::stopped_at_main();
        let (id, actions) = harness.submit(Request::Stop(EndReason::Stopped));
        let sent = writes(&actions);
        assert!(sent[0].ends_with("-gdb-exit"));
        none(&harness.feed(line));
        none(&harness.feed(&format!("{}^exit", Harness::token_of(&sent[0]))));
        harness.machine.on_output_closed(harness.now);
        let actions = harness.machine.on_exit(
            ChildStatus {
                code: Some(0),
                signal: None,
            },
            String::new(),
            harness.now,
        );
        assert_eq!(
            replies(&actions),
            [(
                id,
                Ok(Outcome::Stopped(StopReport {
                    program: fate,
                    cleanup: Cleanup::Clean,
                    exit_status: Some(0)
                }))
            )],
            "{line}"
        );
    }
}

#[test]
fn a_console_line_before_the_stop_changes_nothing() {
    let mut harness = Harness::stopped_at_main();
    none(&harness.feed(r#"~"[Inferior 1 (pid 77) detached]\n""#));
    let (_, actions) = harness.submit(Request::Stop(EndReason::Stopped));
    let sent = writes(&actions);
    none(&harness.feed(&format!("{}^exit", Harness::token_of(&sent[0]))));
    let actions = harness.machine.on_exit(
        ChildStatus {
            code: Some(0),
            signal: None,
        },
        String::new(),
        harness.now,
    );
    assert!(matches!(
        reply(&actions),
        Ok(Outcome::Stopped(StopReport {
            program: ProgramFate::Killed,
            ..
        }))
    ));
}

#[test]
fn stopping_a_running_program_interrupts_it_first() {
    let mut harness = Harness::stopped_at_main();
    let (_, actions) = harness.submit(Request::Resume {
        action: ResumeAction::Continue,
        thread: None,
    });
    harness.feed(&format!(
        "{}^running",
        Harness::token_of(&writes(&actions)[0])
    ));
    let (id, actions) = harness.submit(Request::Stop(EndReason::Stopped));
    let sent = writes(&actions);
    assert_eq!(sent.len(), 1);
    assert!(sent[0].ends_with("-exec-interrupt"));
    let actions = harness.feed(r#"*stopped,reason="signal-received",signal-name="SIGINT""#);
    assert!(writes(&actions)[0].ends_with("-gdb-exit"));
    let actions = harness.machine.on_exit(
        ChildStatus {
            code: Some(0),
            signal: None,
        },
        String::new(),
        harness.now,
    );
    assert!(matches!(
        reply(&actions),
        Ok(Outcome::Stopped(StopReport {
            program: ProgramFate::Killed,
            ..
        }))
    ));
    let _ = id;
}

#[test]
fn stopping_goes_on_when_the_interrupt_gets_no_stop() {
    let mut harness = Harness::stopped_at_main();
    let (_, actions) = harness.submit(Request::Resume {
        action: ResumeAction::Continue,
        thread: None,
    });
    harness.feed(&format!(
        "{}^running",
        Harness::token_of(&writes(&actions)[0])
    ));
    harness.submit(Request::Stop(EndReason::Stopped));
    let actions = harness.advance(limits::STOP_INTERRUPT_WAIT);
    assert!(writes(&actions)[0].ends_with("-gdb-exit"));
}

/// Ends a session whose GDB lost the program and checks what the end says.
#[track_caller]
fn ends_as_vm_gone(harness: &mut Harness, actions: &[Action]) {
    let sent = writes(actions);
    assert!(
        sent.iter()
            .all(|line| !line.contains("exec-interrupt") && !line.contains("target-detach")),
        "GDB can't interrupt or detach a program it lost: {sent:?}"
    );
    assert!(
        sent.last().is_some_and(|line| line.ends_with("-gdb-exit")),
        "{sent:?}"
    );
    assert!(actions.contains(&Action::CloseInput));
    harness.machine.on_output_closed(harness.now);
    let _ = harness.machine.on_exit(
        ChildStatus {
            code: Some(0),
            signal: None,
        },
        String::new(),
        harness.now,
    );
    let snapshot = harness.machine.snapshot();
    assert_eq!(snapshot.phase, Phase::Ended);
    assert_eq!(snapshot.ended.unwrap().reason, EndReason::VmGone);
}

/// What GDB wrote on real QNX when the VM's QEMU was killed under a running program: no stop, a
/// closed connection, and a prompt. The interrupt that would have followed crashed GDB.
#[test]
fn a_running_program_lost_with_the_vm_ends_the_session_without_an_interrupt() {
    let mut harness = Harness::stopped_at_main();
    let (_, actions) = harness.submit(Request::Resume {
        action: ResumeAction::Continue,
        thread: None,
    });
    harness.feed(&format!(
        "{}^running",
        Harness::token_of(&writes(&actions)[0])
    ));
    let mut actions = Vec::new();
    for line in [
        r#"&"Connection to host.docker.internal closed by remote host.\r\n""#,
        r#"=thread-exited,id="1",group-id="i1""#,
        r#"=thread-group-exited,id="i1""#,
        r#"&"Remote connection closed\n""#,
        "(gdb) ",
    ] {
        actions.extend(harness.feed(line));
    }
    ends_as_vm_gone(&mut harness, &actions);
}

/// On real QNX a stopped program's GDB noticed only at the next command.
#[test]
fn a_command_that_finds_the_vm_gone_is_refused_saying_so_and_the_session_ends() {
    let mut harness = Harness::stopped_at_main();
    let (id, actions) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    let (queued, _) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    let token = Harness::token_of(&writes(&actions)[0]).to_owned();
    let actions = harness.feed(&format!(
        r#"{token}^error,msg="putpkt: write failed: Broken pipe.""#
    ));
    assert_eq!(
        replies(&actions),
        [(id, Err(Refusal::VmGone)), (queued, Err(Refusal::VmGone))]
    );
    ends_as_vm_gone(&mut harness, &actions);
}

/// The actor saw QEMU's pid gone before GDB said anything: an attached process isn't detached.
#[test]
fn the_vm_s_qemu_gone_ends_the_session() {
    let mut harness = Harness::new(Mode::Attach);
    harness.answer_setup(&[
        "interpreter-exec",
        "gdb-set",
        "gdb-set",
        "gdb-set",
        "thread-info",
    ]);
    let actions = harness.machine.on_vm_gone(harness.now);
    ends_as_vm_gone(&mut harness, &actions);
    none(&harness.machine.on_vm_gone(harness.now));
}

/// A stop already under way when the VM goes: it skips the interrupt it was waiting on.
#[test]
fn a_stop_waiting_on_an_interrupt_goes_on_when_the_vm_goes() {
    let mut harness = Harness::stopped_at_main();
    let (_, actions) = harness.submit(Request::Resume {
        action: ResumeAction::Continue,
        thread: None,
    });
    harness.feed(&format!(
        "{}^running",
        Harness::token_of(&writes(&actions)[0])
    ));
    let (id, actions) = harness.submit(Request::Stop(EndReason::Stopped));
    assert!(writes(&actions)[0].ends_with("-exec-interrupt"));
    let actions = harness.feed(r#"&"Remote connection closed\n""#);
    assert!(writes(&actions)[0].ends_with("-gdb-exit"), "{actions:?}");
    let actions = harness.machine.on_exit(
        ChildStatus {
            code: Some(0),
            signal: None,
        },
        String::new(),
        harness.now,
    );
    assert_eq!(
        replies(&actions),
        [(
            id,
            Ok(Outcome::Stopped(StopReport {
                program: ProgramFate::None,
                cleanup: Cleanup::Clean,
                exit_status: Some(0)
            }))
        )]
    );
}

#[test]
fn stopping_an_attached_process_detaches_it() {
    let mut harness = Harness::new(Mode::Attach);
    harness.answer_setup(&[
        "interpreter-exec",
        "gdb-set",
        "gdb-set",
        "gdb-set",
        "thread-info",
    ]);
    let (id, actions) = harness.submit(Request::Stop(EndReason::Stopped));
    let sent = writes(&actions);
    assert_eq!(sent.len(), 1);
    assert!(sent[0].ends_with("-target-detach"), "{sent:?}");
    let actions = harness.feed(&format!("{}^done", Harness::token_of(&sent[0])));
    assert!(writes(&actions)[0].ends_with("-gdb-exit"));
    let actions = harness.machine.on_exit(
        ChildStatus {
            code: Some(0),
            signal: None,
        },
        String::new(),
        harness.now,
    );
    assert_eq!(
        replies(&actions),
        [(
            id,
            Ok(Outcome::Stopped(StopReport {
                program: ProgramFate::Detached,
                cleanup: Cleanup::Clean,
                exit_status: Some(0)
            }))
        )]
    );
}

#[test]
fn stopping_an_exited_program_reports_none() {
    let mut harness = Harness::stopped_at_main();
    let (_, actions) = harness.submit(Request::Resume {
        action: ResumeAction::Continue,
        thread: None,
    });
    harness.feed(&format!(
        "{}^running",
        Harness::token_of(&writes(&actions)[0])
    ));
    harness.feed(r#"*stopped,reason="exited-normally""#);
    harness.submit(Request::Stop(EndReason::Stopped));
    let actions = harness.machine.on_exit(
        ChildStatus {
            code: Some(0),
            signal: None,
        },
        String::new(),
        harness.now,
    );
    assert!(matches!(
        reply(&actions),
        Ok(Outcome::Stopped(StopReport {
            program: ProgramFate::None,
            ..
        }))
    ));
}

#[test]
fn stopping_before_the_prompt_terminates_qnx_mac() {
    let mut harness = Harness::launch();
    let (id, actions) = harness.submit(Request::Stop(EndReason::ServerShutdown));
    assert_eq!(actions, [Action::CloseInput, Action::Terminate]);
    // A prompt that arrives now starts nothing.
    none(&writes(&harness.feed("(gdb) ")));
    let actions = harness.machine.on_exit(
        ChildStatus {
            code: None,
            signal: Some(15),
        },
        String::new(),
        harness.now,
    );
    assert_eq!(
        replies(&actions),
        [(
            id,
            Ok(Outcome::Stopped(StopReport {
                program: ProgramFate::None,
                cleanup: Cleanup::Clean,
                exit_status: None
            }))
        )]
    );
}

#[test]
fn a_child_that_ignores_everything_is_killed_and_the_cleanup_is_forced() {
    let mut harness = Harness::stopped_at_main();
    let (id, _) = harness.submit(Request::Stop(EndReason::Stopped));
    let (second, actions) = harness.submit(Request::Stop(EndReason::Stopped));
    none(&actions);
    assert_eq!(harness.advance(limits::STOP_EXIT_WAIT), [Action::Terminate]);
    assert_eq!(harness.advance(limits::STOP_TERM_WAIT), [Action::Kill]);
    none(&harness.advance(Duration::from_secs(60)));
    let actions = harness.machine.on_exit(
        ChildStatus {
            code: None,
            signal: Some(9),
        },
        String::new(),
        harness.now,
    );
    let report = Outcome::Stopped(StopReport {
        program: ProgramFate::Killed,
        cleanup: Cleanup::Forced,
        exit_status: None,
    });
    assert_eq!(
        replies(&actions),
        [(id, Ok(report.clone())), (second, Ok(report))]
    );
}

#[test]
fn stopping_refuses_what_waits_and_discards_the_answer_in_flight() {
    let mut harness = Harness::stopped_at_main();
    let (busy, actions) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    let token = Harness::token_of(&writes(&actions)[0]).to_owned();
    let (waiting, _) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    let (_, actions) = harness.submit(Request::Stop(EndReason::VmStopped));
    assert_eq!(
        replies(&actions),
        [
            (busy, Err(Refusal::Stopping)),
            (waiting, Err(Refusal::Stopping))
        ]
    );
    none(&harness.feed(&format!("{token}^done,BreakpointTable={{body=[]}}")));
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    assert_eq!(reply(&actions), Err(Refusal::Stopping));
}

// ---------------------------------------------------------------------------------------- operations

#[test]
fn shell_is_refused_in_every_text_the_model_gives() {
    let mut harness = Harness::stopped_at_main();
    let requests = [
        Request::Inspect(Inspect::Evaluate {
            expression: "$_shell(\"id\")".into(),
            thread: None,
            frame: FrameLevel::INNERMOST,
            format: ValueFormat::Natural,
        }),
        Request::Inspect(Inspect::Memory {
            address: "$_shell(\"id\")".into(),
            bytes: 1,
            thread: None,
            frame: FrameLevel::INNERMOST,
        }),
        Request::Inspect(Inspect::Breakpoint(BreakpointAction::Insert(
            BreakpointSpec::Location {
                location: "main".into(),
                lifetime: Lifetime::Permanent,
                condition: Some("$_shell(\"id\") == 0".into()),
                ignore_count: None,
                thread: None,
            },
        ))),
        Request::Inspect(Inspect::Breakpoint(BreakpointAction::Insert(
            BreakpointSpec::Watch {
                expression: "$_shell(\"id\")".into(),
                access: WatchAccess::Write,
                condition: None,
                ignore_count: None,
            },
        ))),
        Request::Resume {
            action: ResumeAction::Until(Some("*$_shell(\"id\")".into())),
            thread: None,
        },
    ];
    for request in requests {
        let (_, actions) = harness.submit(request);
        assert!(matches!(reply(&actions), Err(Refusal::ShellFunction(_))));
        none(&writes(&actions));
    }
    // The same text without it goes to GDB.
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Evaluate {
        expression: "shell".into(),
        thread: None,
        frame: FrameLevel::INNERMOST,
        format: ValueFormat::Natural,
    }));
    assert_eq!(writes(&actions).len(), 1);
}

#[test]
fn a_newline_in_an_expression_is_refused_without_sending_anything() {
    let mut harness = Harness::stopped_at_main();
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Evaluate {
        expression: "1\n-gdb-exit".into(),
        thread: None,
        frame: FrameLevel::INNERMOST,
        format: ValueFormat::Natural,
    }));
    assert!(matches!(
        reply(&actions),
        Err(Refusal::Command(CommandError::ControlCharacter { .. }))
    ));
    none(&writes(&actions));
    // The session goes on.
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Breakpoint(
        BreakpointAction::List,
    )));
    assert_eq!(writes(&actions).len(), 1);
}

fn run_op(
    harness: &mut Harness,
    request: Request,
    answers: &[(&str, &str)],
) -> Result<Outcome, Refusal> {
    let (_, mut actions) = harness.submit(request);
    for (want, answer) in answers {
        let sent = writes(&actions);
        assert_eq!(sent.len(), 1, "wanted {want}: {actions:?}");
        let (token, command) = sent[0].split_once('-').unwrap();
        assert!(command.starts_with(want), "sent {}, wanted {want}", sent[0]);
        actions = harness.feed(&format!("{token}{answer}"));
    }
    reply(&actions)
}

#[test]
fn an_evaluation_in_hex_uses_a_variable_object_and_deletes_it() {
    let mut harness = Harness::stopped_at_main();
    let request = |expression: &str| {
        Request::Inspect(Inspect::Evaluate {
            expression: expression.into(),
            thread: None,
            frame: FrameLevel::INNERMOST,
            format: ValueFormat::Hex,
        })
    };
    let outcome = run_op(
        &mut harness,
        request("value"),
        &[
            (
                "var-create --thread 1 --frame 0 - * \"value\"",
                r#"^done,name="var1",numchild="0",value="200",type="long""#,
            ),
            (
                "var-set-format \"var1\" hexadecimal",
                r#"^done,format="hexadecimal",value="0xc8""#,
            ),
            ("var-delete \"var1\"", "^done,ndeleted=\"1\""),
        ],
    );
    assert_eq!(
        outcome,
        Ok(Outcome::Evaluated {
            value: "0xc8".into(),
            truncated: false
        })
    );
    let outcome = run_op(
        &mut harness,
        request("value"),
        &[
            ("var-create", r#"^done,name="var2""#),
            ("var-set-format", r#"^error,msg="Unknown display format""#),
            ("var-delete \"var2\"", "^done"),
        ],
    );
    assert_eq!(
        outcome,
        Err(Refusal::Gdb {
            message: "Unknown display format".into(),
            log: String::new()
        })
    );
}

#[test]
fn a_stack_of_every_thread_counts_the_frames_left_out() {
    let mut harness = Harness::stopped_at_main();
    let outcome = run_op(
        &mut harness,
        Request::Inspect(Inspect::Stack {
            threads: ThreadSelection::All,
            max_frames: 2,
        }),
        &[
            (
                "thread-info",
                r#"^done,threads=[{id="1",target-id="Thread 1",frame={level="0",func="main"},state="stopped"},{id="2",target-id="Thread 2",frame={level="0",func="compute"},state="stopped"}],current-thread-id="2""#,
            ),
            (
                "stack-list-frames --thread 1 0 1",
                r#"^done,stack=[frame={level="0",func="main"}]"#,
            ),
            (
                "stack-list-frames --thread 2 0 1",
                r#"^done,stack=[frame={level="0",func="compute"},frame={level="1",func="worker"}]"#,
            ),
            ("stack-info-depth --thread 2", r#"^done,depth="5""#),
        ],
    );
    let Ok(Outcome::Stack(report)) = outcome else {
        panic!("{outcome:?}")
    };
    assert_eq!(report.current_thread, Some(2));
    assert_eq!(report.threads.len(), 2);
    assert_eq!(report.threads[1].frames.len(), 2);
    assert_eq!(report.omitted_frames, 3);
    let outcome = run_op(
        &mut harness,
        Request::Inspect(Inspect::Stack {
            threads: ThreadSelection::One(ThreadId::new(7)),
            max_frames: 2,
        }),
        &[(
            "thread-info",
            r#"^done,threads=[{id="1",frame={level="0"},state="stopped"}],current-thread-id="1""#,
        )],
    );
    assert!(matches!(outcome, Err(Refusal::Gdb { .. })));
}

#[test]
fn variables_are_read_with_types() {
    let mut harness = Harness::stopped_at_main();
    let outcome = run_op(
        &mut harness,
        Request::Inspect(Inspect::Variables {
            thread: Some(ThreadId::new(2)),
            frame: FrameLevel::new(0),
            max_value_bytes: 64,
        }),
        &[
            (
                "stack-list-variables --thread 2 --frame 0 --simple-values",
                r#"^done,variables=[{name="id",arg="1",type="int",value="1"},{name="value",type="long",value="100"}]"#,
            ),
            (
                "stack-list-variables --thread 2 --frame 0 --all-values",
                r#"^done,variables=[{name="id",arg="1",value="1"},{name="value",value="100"}]"#,
            ),
        ],
    );
    let Ok(Outcome::Variables {
        thread,
        frame,
        variables,
    }) = outcome
    else {
        panic!("{outcome:?}")
    };
    assert_eq!((thread, frame), (Some(2), 0));
    assert_eq!(variables.arguments[0].type_name.as_deref(), Some("int"));
    assert_eq!(variables.locals[0].value, "100");
}

#[test]
fn breakpoints_are_inserted_with_their_options_then_listed() {
    let mut harness = Harness::stopped_at_main();
    let insert = Request::Inspect(Inspect::Breakpoint(BreakpointAction::Insert(
        BreakpointSpec::Location {
            location: "threads.cpp:22".into(),
            lifetime: Lifetime::Temporary,
            condition: Some("step == 1".into()),
            ignore_count: Some(2),
            thread: Some(ThreadId::new(3)),
        },
    )));
    let outcome = run_op(
        &mut harness,
        insert,
        &[
            (
                "break-insert -t -f -c \"step == 1\" -i 2 -p 3 -- \"threads.cpp:22\"",
                r#"^done,bkpt={number="2"}"#,
            ),
            (
                "break-list",
                r#"^done,BreakpointTable={body=[bkpt={number="2",type="breakpoint",disp="del",enabled="y",addr="0x1",times="0",original-location="threads.cpp:22"}]}"#,
            ),
        ],
    );
    let Ok(Outcome::Breakpoints(list)) = outcome else {
        panic!("{outcome:?}")
    };
    assert!(list[0].temporary);
    for (action, command) in [
        (
            BreakpointAction::Delete(BreakpointNumber::new(2)),
            "break-delete 2",
        ),
        (
            BreakpointAction::Enable(BreakpointNumber::new(2)),
            "break-enable 2",
        ),
        (
            BreakpointAction::Disable(BreakpointNumber::new(2)),
            "break-disable 2",
        ),
    ] {
        let outcome = run_op(
            &mut harness,
            Request::Inspect(Inspect::Breakpoint(action)),
            &[
                (
                    "break-list",
                    r#"^done,BreakpointTable={body=[bkpt={number="2"}]}"#,
                ),
                (command, "^done"),
                ("break-list", "^done,BreakpointTable={body=[]}"),
            ],
        );
        assert_eq!(outcome, Ok(Outcome::Breakpoints(Vec::new())));
    }
    // GDB on QNX answered ^done to -break-delete 99, -break-enable 99 and -break-disable 99.
    for action in [
        BreakpointAction::Delete(BreakpointNumber::new(99)),
        BreakpointAction::Enable(BreakpointNumber::new(99)),
        BreakpointAction::Disable(BreakpointNumber::new(99)),
    ] {
        let outcome = run_op(
            &mut harness,
            Request::Inspect(Inspect::Breakpoint(action)),
            &[(
                "break-list",
                r#"^done,BreakpointTable={body=[bkpt={number="2"}]}"#,
            )],
        );
        assert_eq!(outcome, Err(Refusal::NoSuchBreakpoint(99)));
    }
}

#[test]
fn a_watchpoint_whose_condition_is_refused_is_deleted_again() {
    let mut harness = Harness::stopped_at_main();
    let watch = |condition: Option<&str>, ignore_count| {
        Request::Inspect(Inspect::Breakpoint(BreakpointAction::Insert(
            BreakpointSpec::Watch {
                expression: "grand_total".into(),
                access: WatchAccess::Access,
                condition: condition.map(str::to_owned),
                ignore_count,
            },
        )))
    };
    let outcome = run_op(
        &mut harness,
        watch(Some("bogus +"), None),
        &[
            (
                "break-watch -a -- \"grand_total\"",
                r#"^done,hw-awpt={number="4",exp="grand_total"}"#,
            ),
            (
                "break-condition 4 \"bogus +\"",
                r#"^error,msg="A syntax error in expression""#,
            ),
            ("break-delete 4", "^done"),
        ],
    );
    assert!(
        matches!(outcome, Err(Refusal::Gdb { message, .. }) if message == "A syntax error in expression")
    );
    let outcome = run_op(
        &mut harness,
        watch(Some("grand_total > 0"), Some(1)),
        &[
            ("break-watch -a", r#"^done,hw-awpt={number="5"}"#),
            ("break-condition 5", "^done"),
            ("break-after 5 1", "^done"),
            ("break-list", "^done,BreakpointTable={body=[]}"),
        ],
    );
    assert_eq!(outcome, Ok(Outcome::Breakpoints(Vec::new())));
}

#[test]
fn memory_and_the_console() {
    let mut harness = Harness::stopped_at_main();
    let outcome = run_op(
        &mut harness,
        Request::Inspect(Inspect::Memory {
            address: "&grand_total".into(),
            bytes: 4,
            thread: None,
            frame: FrameLevel::INNERMOST,
        }),
        &[(
            "data-read-memory-bytes --thread 1 --frame 0 -- \"&grand_total\" 4",
            r#"^done,memory=[{begin="0x10",offset="0x0",end="0x14",contents="c8000000"}]"#,
        )],
    );
    let Ok(Outcome::Memory(memory)) = outcome else {
        panic!("{outcome:?}")
    };
    assert_eq!(memory.hex, "c8000000");
    let (_, actions) = harness.submit(Request::Inspect(Inspect::Console {
        command: "info sharedlibrary".into(),
    }));
    let sent = writes(&actions);
    assert!(sent[0].ends_with("-interpreter-exec console \"info sharedlibrary\""));
    let token = Harness::token_of(&sent[0]).to_owned();
    harness.feed(r#"~"From To Syms Read Shared Object Library\n""#);
    harness.feed(r#"~"0x1 0x2 Yes /usr/lib/libc.so.6\n""#);
    let actions = harness.feed(&format!("{token}^done"));
    assert_eq!(
        reply(&actions),
        Ok(Outcome::Console {
            output: "From To Syms Read Shared Object Library\n0x1 0x2 Yes /usr/lib/libc.so.6\n"
                .into(),
            error: None
        })
    );
    let outcome = run_op(
        &mut harness,
        Request::Inspect(Inspect::Console {
            command: "bogus".into(),
        }),
        &[(
            "interpreter-exec",
            r#"^error,msg="Undefined command: \"bogus\".""#,
        )],
    );
    assert_eq!(
        outcome,
        Ok(Outcome::Console {
            output: String::new(),
            error: Some("Undefined command: \"bogus\".".into())
        })
    );
}

#[test]
fn finish_reports_the_return_value_and_until_takes_a_location() {
    let mut harness = Harness::stopped_at_main();
    let outcome = run_op(
        &mut harness,
        Request::Resume {
            action: ResumeAction::Finish,
            thread: None,
        },
        &[("exec-finish", "^running")],
    );
    assert_eq!(outcome, Ok(Outcome::Resumed(Generation(2))));
    harness.feed(r#"*stopped,reason="function-finished",frame={func="worker"},gdb-result-var="$1",return-value="200""#);
    assert_eq!(
        harness
            .machine
            .snapshot()
            .stop
            .unwrap()
            .return_value
            .as_deref(),
        Some("200")
    );
    let outcome = run_op(
        &mut harness,
        Request::Resume {
            action: ResumeAction::Until(Some("threads.cpp:31".into())),
            thread: None,
        },
        &[("exec-until \"threads.cpp:31\"", "^running")],
    );
    assert_eq!(outcome, Ok(Outcome::Resumed(Generation(3))));
    harness.feed(r#"*stopped,reason="location-reached",frame={func="worker",line="31"}"#);
    let outcome = run_op(
        &mut harness,
        Request::Resume {
            action: ResumeAction::Finish,
            thread: None,
        },
        &[(
            "exec-finish",
            r#"^error,msg="\"finish\" not meaningful in the outermost frame.""#,
        )],
    );
    assert!(matches!(outcome, Err(Refusal::Gdb { .. })));
    assert_eq!(harness.machine.phase(), Phase::Stopped);
}
