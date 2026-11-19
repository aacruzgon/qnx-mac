#!/usr/bin/env python3
"""Talks to `qnx-mac debug --interpreter mi2|dap` the way an editor does: breakpoint, run, stack, variables,
step, disconnect, or pause. Standard output must be nothing but the protocol. Prints one JSON object with
what it saw and exits 0 if every step behaved.

Usage: debug-protocol.py <mi2|dap> <qnx-mac> <program> <source file> <line> [qnx-mac debug option...]
       debug-protocol.py vscode <launch.json> <program> <source file> <line>

vscode replays what VS Code's C/C++ extension sends with the configuration in launch.json, as
qnx-mac editor --vscode writes it: it starts the miDebuggerPath (bin/qnx-gdb) with the arguments MIEngine
gives it and sends MIEngine's launch commands, which depend on that configuration. They are taken from
MIEngine's source, github.com/microsoft/MIEngine at commit d8bfd113 (2026-09-22), the one built into
version 18.10.10922.1, which C/C++ extension 1.35.6 ships: LocalTransport.cs and LaunchOptions.cs (the
command line and the architecture), DebuggedProcess.cs GetInitializeCommands and ResumeFromLaunch (the
launch steps), Debugger.cs SetTargetArch, CmdBreakInternal and CmdTerminate (the architecture, pause and
stop), DebuggedThread.cs (thread ids) and MICommandFactory.cs (the commands after a stop). The program is
${workspaceFolder}/${input:qnxProgram}.
"""
import collections
import json
import os
import queue
import re
import signal
import subprocess
import sys
import threading
import time

mode, target, program, source, line = sys.argv[1:6]
qnx_mac = target
line = int(line)
extra = sys.argv[6:]
# Set to a command line word, QNX_MAC_TEST_PAUSE tests a program left running instead: it runs the program
# with that argument, waits a moment, and with mi2 pauses it and quits; with dap it just disconnects.
pause_arg = os.environ.get("QNX_MAC_TEST_PAUSE")
# Set to a file name, QNX_MAC_TEST_LOG keeps every line qnx-mac printed there (vscode), for a failure.
log_file = os.environ.get("QNX_MAC_TEST_LOG")
# Set to a JSON list, QNX_MAC_TEST_ARGS gives the program arguments after it on the command line (dap).
extra_args = json.loads(os.environ.get("QNX_MAC_TEST_ARGS", "[]"))
TIMEOUT = int(os.environ.get("QNX_MAC_TEST_TIMEOUT", "120"))
# Set to MI commands, one per line, QNX_MAC_TEST_SETUP sends them before the breakpoint (mi2), as an
# editor's setup commands: tests/debug-stress.sh tries GDB settings with it.
setup_commands = [c for c in os.environ.get("QNX_MAC_TEST_SETUP", "").splitlines() if c.strip()]
result = {"mode": mode, "clean": True, "stray_output": []}
failures = []
# The last lines (MI) or messages (DAP) qnx-mac printed, and every line of a GDB crash, on its standard
# output or error, kept in the result so that a failure that happens now and then shows its cause.
last_lines = collections.deque(maxlen=40)
CRASH = re.compile(r"internal-error|Fatal signal|terminate called|A fatal error internal to GDB|qnx-mac: GDB crashed")
crash_lines = []


def keep(text):
    last_lines.append(text[:500])
    if CRASH.search(text) and len(crash_lines) < 20:
        crash_lines.append(text[:500])


def report(values):
    """Prints the result, with the evidence above, as one JSON object."""
    values["last_lines"] = list(last_lines)
    values["gdb_crash"] = crash_lines
    print(json.dumps(values, indent=2))


def fail(what):
    failures.append(what)


def dotnet_split(text):
    """Splits a command line as .NET's Process does on Unix (Windows rules): double quotes group, and a
    backslash escapes only a double quote or the backslashes before one."""
    words, word, in_word, quoted, i = [], "", False, False, 0
    while i < len(text):
        c = text[i]
        if c == "\\":
            n = 0
            while i < len(text) and text[i] == "\\":
                n += 1
                i += 1
            if i < len(text) and text[i] == '"':
                word += "\\" * (n // 2)
                if n % 2:
                    word += '"'
                    i += 1
            else:
                word += "\\" * n
            in_word = True
            continue
        if c == '"':
            quoted = not quoted
            in_word = True
        elif c in " \t" and not quoted:
            if in_word:
                words.append(word)
            word, in_word = "", False
        else:
            word += c
            in_word = True
        i += 1
    if in_word:
        words.append(word)
    return words


if mode == "vscode":
    with open(target) as f:
        launch_json = json.loads("".join(l for l in f if not l.lstrip().startswith("//")))
    config = launch_json["configurations"][0]
    workspace = os.path.dirname(program)

    def expand(value):
        return value.replace("${workspaceFolder}", workspace).replace("${input:qnxProgram}", os.path.basename(program))

    cwd = expand(config.get("cwd", workspace))
    debugger_args = expand(config.get("miDebuggerArgs", ""))
    if pause_arg:
        # What a user adds after the program in miDebuggerArgs.
        debugger_args += " " + pause_arg
    # LaunchOptions.GetMiDebuggerArgs, then LocalTransport.InitStreams, which adds a .gdbinit in cwd.
    command_line = [expand(config["miDebuggerPath"]), "--interpreter=mi", *dotnet_split(debugger_args)]
    if os.path.exists(os.path.join(cwd, ".gdbinit")):
        command_line += ["-x", os.path.join(cwd, ".gdbinit")]
    result["command_line"] = command_line[1:]
    # LaunchOptions.ConvertTargetArchitectureAttribute: the names targetArchitecture may have. Any other
    # fails the launch before GDB starts; none leaves the architecture unknown.
    ARCHITECTURES = {"x86": "X86", "arm": "ARM", "mips": "Mips", "x64": "X64", "x86_64": "X64", "amd64": "X64", "arm64": "ARM64"}
    architecture = config.get("targetArchitecture")
    if architecture is not None and not architecture.strip():
        architecture = None
    if architecture is not None:
        architecture = ARCHITECTURES.get(architecture.lower())
        if architecture is None:
            print(json.dumps({"mode": mode, "failures": [f"Unknown target architecture '{config['targetArchitecture']}'"]}, indent=2))
            sys.exit(1)
    result["architecture"] = architecture
else:
    command_line = [qnx_mac, "debug", "--interpreter", mode, *extra, program, *([pause_arg] if pause_arg else []), *extra_args]

# If qnx-mac exits early, writing to it fails: report what it said instead of a traceback, and keep the
# lines it printed (vscode).
def write_log():
    if log_file:
        with open(log_file, "w") as f:
            f.writelines(l + "\n" for l in globals().get("record", []) if l is not None)


sys.excepthook = lambda *exc: (
    write_log(),
    report({"mode": mode, "fatal": repr(exc[1]), "stderr": "".join(stderr_lines)[-2000:], "qnx_mac_status": proc.poll(), "failures": failures}),
    sys.exit(1),
)
stderr_lines = []
proc = subprocess.Popen(
    command_line,
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    bufsize=0,
)
def read_stderr():
    for raw in proc.stderr:
        text = raw.decode("utf-8", "replace")
        stderr_lines.append(text)
        if CRASH.search(text) and len(crash_lines) < 20:
            crash_lines.append("stderr: " + text.rstrip("\n")[:500])


threading.Thread(target=read_stderr, daemon=True).start()


def wait_exit():
    try:
        return proc.wait(timeout=60)
    except subprocess.TimeoutExpired:
        proc.kill()
        return None


# qnx-mac debug's status at the end of a session: GDB's. With MI, GDB ends with 0. With DAP, qnx-mac
# sends GDB a SIGINT for every disconnect, which it needs while the program runs (GDB's DAP reads nothing
# then, and the session never ends without it), and GDB, with no message, sometimes ends with 1 or 130
# after it instead of 0: on QNX, 2 of 13 sessions that disconnected from a running program gave 1, and 3
# of 6 that disconnected at a breakpoint gave 130, against 0 of 6 with the SIGINT left out. Anything
# else, such as a crash of GDB (134, 139), or a session that never ended (None), fails.
ENDED = {"mi2": (0,), "vscode": (0,), "dap": (0, 1, 130)}


def check_status(status, after):
    result["qnx_mac_status"] = status
    if status is None:
        fail(f"qnx-mac debug did not exit after {after}")
    elif status not in ENDED[mode]:
        fail(f"qnx-mac debug exited with {status} after {after}")


if mode in ("mi2", "vscode"):
    # GDB's own -x session, its messages and the program's output are stream records; each line of the
    # MI protocol starts with one of these, optionally after a token.
    MI_LINE = re.compile(r"^(\d*[\^*=+~@&])|^\(gdb\) ?$")
    lines = queue.Queue()

    def reader():
        for raw in proc.stdout:
            text = raw.decode("utf-8", "replace").rstrip("\r\n")
            keep(text)
            if text and not MI_LINE.match(text):
                result["clean"] = False
                result["stray_output"].append(text[:200])
            lines.put(text)
        lines.put(None)

    threading.Thread(target=reader, daemon=True).start()

    def send(command):
        proc.stdin.write(command.encode() + b"\n")
        proc.stdin.flush()

    def until(pattern, timeout=TIMEOUT):
        end = time.time() + timeout
        seen = []
        while time.time() < end:
            try:
                text = lines.get(timeout=0.5)
            except queue.Empty:
                continue
            if text is None:
                return None, seen
            seen.append(text)
            if re.search(pattern, text):
                return text, seen
        return None, seen

    def command(text, done=r"^\^(done|running|connected)", timeout=TIMEOUT):
        send(text)
        got, seen = until(r"^\^(done|running|connected|error)", timeout)
        if got is None or got.startswith("^error"):
            fail(f"{text}: {got}")
            return got
        return got

    def pause(token, name):
        # What the Pause button sends. The editor waits for the reply to its token as well as the stop,
        # and shows an error for an ^error: the reply must be ^done.
        send(f"{token}-exec-interrupt")
        stopped = reply = None
        end = time.time() + 30
        while (stopped is None or reply is None) and time.time() < end:
            got, _ = until(rf"^\*stopped|^{token}\^", max(end - time.time(), 0.5))
            if got is None:
                break
            if got.startswith("*stopped"):
                stopped = got
            else:
                reply = got
        result[name] = stopped
        result[name + "_reply"] = reply
        if not stopped or "signal-received" not in stopped:
            fail(f"{name}: the program didn't stop")
        elif 'signal-name="SIGINT"' not in stopped:
            fail(f"{name}: the stop doesn't say SIGINT")
        if reply != f"{token}^done":
            fail(f"{name}: -exec-interrupt got {reply}")

    if mode == "vscode":
        # Every line, kept so that a reply and a *stopped record are found whatever their order.
        record = []

        def take(pattern, start, timeout=TIMEOUT):
            """The first line from index start on that matches, and its index."""
            end = time.time() + timeout
            while time.time() < end:
                while True:
                    try:
                        text = lines.get(timeout=0.2)
                    except queue.Empty:
                        break
                    if text is None:
                        record.append(None)
                        break
                    record.append(text)
                    # ThreadCache.ThreadCreatedEvent asks for each new thread at once, running or not.
                    created = re.match(r'=thread-created,id="(\d+)"', text)
                    if created:
                        token[0] += 1
                        send(f"{token[0]}-thread-info {created[1]}")
                        result.setdefault("sent", []).append(f"{token[0]}-thread-info {created[1]}")
                for i in range(start, len(record)):
                    if record[i] is None:
                        return None, i
                    if re.search(pattern, record[i]):
                        return record[i], i
            return None, len(record)

        token = [1000]

        def mi(text, ignore=False, timeout=TIMEOUT):
            """Sends a command with a token, as MIEngine does, and returns its result record."""
            token[0] += 1
            mine = token[0]
            start = len(record)
            send(f"{mine}{text}")
            result.setdefault("sent", []).append(f"{mine}{text}")
            got, _ = take(rf"^{mine}\^", start, timeout)
            if got is None or (got.startswith(f"{mine}^error") and not ignore):
                fail(f"{mine}{text}: {got}")
            return got or ""

        def thread_ids(reply):
            """The thread ids VS Code gets for a -thread-info reply: DebuggedThread.cs TryGetTidFromTargetId
            reads the target-id, and makes one up, counting down from 2**32 - 1, for a form it doesn't know.
            The id VS Code shows is that number as a 32-bit signed int."""
            ids = []
            for gdb_id, target_id in re.findall(r'\{id="(\d+)",target-id="([^"]*)"', reply):
                def number(text):
                    return int(text) if re.fullmatch(r"\s*\d+\s*", text) and int(text) != 0 else None
                lower = target_id.lower()
                tid = number(target_id)
                if tid is None and lower.startswith("thread "):
                    tid = number(target_id[7:])
                    lwp = re.search(r"\(LWP (\d+)\)", target_id)
                    if tid is None and lwp and int(lwp[1]):
                        tid = int(lwp[1])
                    elif tid is None:
                        # The chain ends there: the thread keeps GDB's id.
                        tid = int(gdb_id)
                elif tid is None and (lower.startswith("process ") or lower.startswith("lwp ")):
                    tid = number(target_id.split(" ", 1)[1])
                ids.append((target_id, tid))
            return ids

        def launch_command(entry):
            # LaunchCommand: an MI command starts with "-"; anything else goes through the console.
            text = entry["text"]
            if not text.startswith("-"):
                text = '-interpreter-exec console "' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'
            return mi(text, ignore=entry.get("ignoreFailures", False))

        stops = [0]

        def stopped(timeout=TIMEOUT):
            got, i = take(r"^\*stopped", stops[0], timeout)
            stops[0] = i + 1
            return got

        def break_insert():
            # MICommandFactory.BuildBreakInsert and PreparePath: a path with a space is quoted.
            where = f"{source}:{line}"
            return mi("-break-insert -f " + (f'"{where}"' if " " in where else where))

        def interrupt(name):
            """Debugger.CmdBreakInternal on a remote target: -exec-interrupt, then the *stopped record."""
            reply = mi("-exec-interrupt", timeout=30)
            got = stopped(30)
            result[name] = got
            result[name + "_reply"] = reply
            if not got or 'reason="signal-received"' not in got:
                fail(f"{name}: the program didn't stop")
            elif 'signal-name="SIGINT"' not in got:
                # MIEngine takes any other signal for one the program received, not for its pause.
                fail(f"{name}: the stop doesn't say SIGINT")
            return got

        def finish():
            write_log()
            proc.stdin.close()
            check_status(wait_exit(), "-gdb-exit")
            result["stderr"] = "".join(stderr_lines)[-2000:]
            # qnx-mac resumed a program that GDB left stopped when a thread ended (debug-input.pl).
            result["resumed_after_lost_thread"] = sum(1 for l in record if l and l.startswith('&"qnx-mac: a thread ended'))
            result["failures"] = failures
            report(result)
            sys.exit(1 if failures or not result["clean"] else 0)

        # Debugger.WaitForConsoleDebuggerInitialize: the first prompt.
        take(r"^\(gdb\)", 0)
        # GdbMICommandFactory.EnableTargetAsyncOption.
        if "^error" in mi("-gdb-set mi-async on", ignore=True):
            mi("-gdb-set target-async on", ignore=True)
        # DebuggedProcess.GetInitializeCommands, for GDB. It makes the whole list before sending any of
        # it, and with custom launch steps it doesn't ask GDB for the architecture ("show architecture")
        # but calls Debugger.SetTargetArch with the configuration's, which throws for none: the extension
        # ends the session here, as VS Code 1.145 did with "ERROR: Unable to start debugging. Specified
        # argument was out of the range of valid values. (Parameter 'arch')".
        if config.get("customLaunchSetupCommands"):
            if architecture is None:
                fail("no targetArchitecture: MIEngine fails the launch: Specified argument was out of the range of valid values. (Parameter 'arch')")
                finish()
            if architecture != "ARM64":
                # It would read instructions and pointers with the wrong sizes.
                fail(f"targetArchitecture is {architecture}, not QNX's aarch64le (arm64)")
        for entry in config.get("setupCommands", []):
            launch_command(entry)
        mi('-interpreter-exec console "set pagination off"')
        mi('-interpreter-exec console "set debuginfod enabled off"', ignore=True)
        mi("-gdb-set auto-solib-add on")
        exe = expand(config["program"])
        mi(f"-gdb-set solib-search-path {os.path.dirname(exe)}:")
        custom = config.get("customLaunchSetupCommands")
        # LaunchOptions.cs: an empty list is the same as none (CustomLaunchSetupCommands.Any()).
        if custom:
            for entry in custom:
                launch_command(entry)
        else:
            # MIEngine's own launch steps for a remote target, which qnx-mac's session has already done.
            mi(f"-environment-cd {cwd}")
            mi(f"-file-exec-and-symbols {exe}")
            mi("-break-insert -f main", ignore=True)
            server = config.get("miDebuggerServerAddress")
            if server:
                mi(f"-target-select remote {server}")
            fail("customLaunchSetupCommands is empty: MIEngine ran its own launch steps")
        if failures:
            # MIEngine gives up on the launch at the first command that fails.
            finish()
        if not pause_arg:
            break_insert()
        # ResumeFromLaunch: the launchCompleteCommand.
        if config.get("launchCompleteCommand", "exec-run") == "exec-run":
            mi("-exec-run")
        if pause_arg:
            time.sleep(float(os.environ.get("QNX_MAC_TEST_PAUSE_WAIT", "6")))
            interrupt("paused")
            mi("-thread-info")
            mi("-exec-continue")
            time.sleep(2)
            # A breakpoint added while the program runs: an internal pause, the breakpoint, and on again.
            interrupt("internal_pause")
            break_insert()
            mi("-exec-continue")
            time.sleep(2)
            # Stop (Debugger.CmdTerminate): pause, kill, then end GDB.
            interrupt("stop_pause")
            mi("kill", ignore=True)
            send(f"{token[0] + 1}-gdb-exit")
            take(r"^\d*\^exit", 0, 30)
            finish()
        stop = stopped()
        result["stopped"] = stop
        if not stop or 'reason="breakpoint-hit"' not in stop:
            fail("no breakpoint hit")
            finish()
        thread = (re.search(r'thread-id="(\d+)"', stop) or [None, "1"])[1]
        # What MIEngine asks for at a stop (MICommandFactory): threads, frames, locals, a watch.
        threads = mi("-thread-info")
        result["thread_ids"] = [[target_id, tid] for target_id, tid in thread_ids(threads)]
        made_up = [target_id for target_id, tid in thread_ids(threads) if tid is None]
        if made_up:
            fail(f"MIEngine can't read target-id {made_up[0]!r} and makes up a thread id (-2 in VS Code)")
        frames = mi(f"-stack-list-frames --thread {thread} 0 1000")
        result["stack_function"] = (re.search(r'func="([^"]*)"', frames) or [None, None])[1]
        variables = mi(f"-stack-list-variables --thread {thread} --frame 0 --simple-values")
        result["variables"] = re.findall(r'name="(\w+)"', variables)
        if "value" not in result["variables"]:
            fail("no local variable named value")
        watch = mi(f'-var-create --thread {thread} --frame 0 - * "value"')
        if "^done" not in watch:
            fail("no watch")
        mi(f"-exec-next --thread {thread}")
        stop = stopped(60)
        result["step_stopped"] = stop
        if not stop or 'reason="end-stepping-range"' not in stop:
            fail("no step")
        mi("-break-delete")
        mi("-exec-continue")
        stop = stopped()
        result["exit_stopped"] = stop
        if not stop or 'reason="exited' not in stop:
            fail("the program didn't run to its end")
        result["program_output"] = [l for l in record if l and l.startswith("@")]
        send(f"{token[0] + 1}-gdb-exit")
        take(r"^\d*\^exit", 0, 30)
        finish()

    # The prompt appears once GDB has read the session file.
    until(r"^\(gdb\)")
    for setup in setup_commands:
        command(setup)
    if pause_arg:
        command("-exec-run")
        time.sleep(float(os.environ.get("QNX_MAC_TEST_PAUSE_WAIT", "6")))
        pause(71, "paused")
        # Go on and pause again, as a user does: each pause must reach a program that is running.
        command("-stack-list-frames")
        command("-exec-continue")
        time.sleep(2)
        pause(72, "paused_again")
        command("-stack-list-frames")
        send("-gdb-exit")
        until(r"^\^exit", 30)
        proc.stdin.close()
        check_status(wait_exit(), "-gdb-exit")
        result["failures"] = failures
        report(result)
        sys.exit(1 if failures or not result["clean"] else 0)
    command(f'-break-insert "{source}:{line}"')
    command("-exec-run")
    stop, _ = until(r"^\*stopped")
    result["stopped"] = stop
    if not stop or 'reason="breakpoint-hit"' not in stop:
        fail("no breakpoint hit")
    frames = command("-stack-list-frames")
    result["stack_function"] = (re.search(r'func="([^"]*)"', frames or "") or [None, None])[1]
    variables = command("-stack-list-variables --simple-values")
    result["variables"] = re.findall(r'name="(\w+)"', variables or "")
    if "value" not in result["variables"]:
        fail("no local variable named value")
    command("-exec-next")
    stop, _ = until(r"^\*stopped")
    result["step_stopped"] = stop
    if not stop or 'reason="end-stepping-range"' not in stop:
        fail("no step")
    send("-gdb-exit")
    until(r"^\^exit", 30)
    proc.stdin.close()
    check_status(wait_exit(), "-gdb-exit")
else:
    messages = queue.Queue()

    def reader():
        while True:
            header = b""
            while not header.endswith(b"\r\n\r\n"):
                chunk = proc.stdout.read(1)
                if not chunk:
                    messages.put(None)
                    return
                header += chunk
            match = re.match(rb"^Content-Length: (\d+)\r\n(?:[A-Za-z-]+: [^\r]*\r\n)*\r\n$", header)
            if not match:
                result["clean"] = False
                result["stray_output"].append(repr(header)[:200])
                keep(repr(header))
                continue
            size = int(match.group(1))
            body = b""
            while len(body) < size:
                body += proc.stdout.read(size - len(body))
            keep(body.decode("utf-8", "replace"))
            messages.put(json.loads(body))

    threading.Thread(target=reader, daemon=True).start()
    seq = [0]
    backlog = []

    def send(command, arguments=None):
        seq[0] += 1
        message = {"seq": seq[0], "type": "request", "command": command}
        if arguments is not None:
            message["arguments"] = arguments
        body = json.dumps(message).encode()
        proc.stdin.write(b"Content-Length: %d\r\n\r\n%s" % (len(body), body))
        proc.stdin.flush()
        return seq[0]

    def wait(predicate, timeout=TIMEOUT):
        end = time.time() + timeout
        while True:
            for message in list(backlog):
                if predicate(message):
                    backlog.remove(message)
                    return message
            if time.time() > end:
                return None
            try:
                message = messages.get(timeout=0.5)
            except queue.Empty:
                continue
            if message is None:
                return None
            if os.environ.get("DEBUG_PROTOCOL"):
                print("<-", message, file=sys.stderr)
            if message.get("type") == "event" and message.get("event") == "output":
                result.setdefault("program_output", []).append(message.get("body", {}).get("output"))
                continue
            backlog.append(message)

    def response(sequence):
        got = wait(lambda m: m.get("type") == "response" and m.get("request_seq") == sequence)
        if not got or not got.get("success"):
            fail(f"request {sequence}: {got}")
        return got or {}

    def request(command, arguments=None):
        return response(send(command, arguments))

    def stopped(timeout=TIMEOUT):
        return wait(lambda m: m.get("type") == "event" and m.get("event") == "stopped", timeout)

    request("initialize", {"adapterID": "qnx-mac", "linesStartAt1": True, "columnsStartAt1": True})
    if extra_args:
        # Arguments after the program, as Zed's gdb_args gives them, and none in the launch request:
        # the program (threads count ...) exits with their number.
        launch = send("launch", {"program": "/opt/qnx-mac-debug/program", "cwd": "/tmp"})
        if not wait(lambda m: m.get("type") == "event" and m.get("event") == "initialized"):
            fail("no initialized event")
        request("configurationDone")
        response(launch)
        exited = wait(lambda m: m.get("type") == "event" and m.get("event") == "exited", 60)
        result["exit_code"] = exited.get("body", {}).get("exitCode") if exited else None
        if result["exit_code"] != len(extra_args) - 1:
            fail(f"the program got other arguments: exit code {result['exit_code']}, not {len(extra_args) - 1}")
        request("disconnect", {"terminateDebuggee": True})
        check_status(wait_exit(), "the editor disconnected")
        result["failures"] = failures
        report(result)
        sys.exit(1 if failures or not result["clean"] else 0)
    if pause_arg:
        launch = send("launch", {"program": "/opt/qnx-mac-debug/program", "cwd": "/tmp"})
        if not wait(lambda m: m.get("type") == "event" and m.get("event") == "initialized"):
            fail("no initialized event")
        request("configurationDone")
        response(launch)
        # GDB's DAP can't pause this target, but ending a session whose program is still running must work.
        time.sleep(6)
        request("disconnect", {"terminateDebuggee": True})
        check_status(wait_exit(), "the editor disconnected")
        result["failures"] = failures
        report(result)
        sys.exit(1 if failures or not result["clean"] else 0)
    # What .zed/debug.json sends: a fixed path (GDB's DAP can't take a path with a space) and a cwd
    # that exists in the container.
    launch = send("launch", {"program": "/opt/qnx-mac-debug/program", "cwd": "/tmp"})
    if not wait(lambda m: m.get("type") == "event" and m.get("event") == "initialized"):
        fail("no initialized event")
    answer = request("setBreakpoints", {"source": {"path": source}, "breakpoints": [{"line": line}]})
    result["breakpoint_verified"] = answer.get("body", {}).get("breakpoints", [{}])[0].get("verified")
    request("configurationDone")
    response(launch)
    stop = stopped()
    result["stopped"] = stop.get("body", {}).get("reason") if stop else None
    if result["stopped"] != "breakpoint":
        fail("no breakpoint stop")
    thread_id = stop["body"]["threadId"] if stop else 1
    trace = request("stackTrace", {"threadId": thread_id})
    frames = trace.get("body", {}).get("stackFrames", [{}])
    result["stack_function"] = frames[0].get("name")
    scopes = request("scopes", {"frameId": frames[0].get("id", 0)})
    locals_scope = next((s for s in scopes.get("body", {}).get("scopes", []) if s.get("name", "").lower().startswith("local")), None)
    if not locals_scope:
        fail("no locals scope")
    else:
        variables = request("variables", {"variablesReference": locals_scope["variablesReference"]})
        result["variables"] = [v.get("name") for v in variables.get("body", {}).get("variables", [])]
        if "value" not in result["variables"]:
            fail("no local variable named value")
    request("next", {"threadId": thread_id})
    stop = stopped(60)
    result["step_stopped"] = stop.get("body", {}).get("reason") if stop else None
    if result["step_stopped"] != "step":
        fail("no step")
    seq[0] += 1
    send("disconnect", {"terminateDebuggee": True})
    check_status(wait_exit(), "the editor disconnected")

result["stderr"] = "".join(stderr_lines)[-2000:]
result["failures"] = failures
report(result)
sys.exit(1 if failures or not result["clean"] else 0)
