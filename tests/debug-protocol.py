#!/usr/bin/env python3
"""Talks to `qnx-mac debug --interpreter mi2|dap` the way an editor does: breakpoint, run, stack, variables,
step, disconnect, or pause. Standard output must be nothing but the protocol. Prints one JSON object with
what it saw and exits 0 if every step behaved.

Usage: debug-protocol.py <mi2|dap> <qnx-mac> <program> <source file> <line> [qnx-mac debug option...]
"""
import json
import os
import queue
import re
import signal
import subprocess
import sys
import threading
import time

mode, qnx_mac, program, source, line = sys.argv[1:6]
line = int(line)
extra = sys.argv[6:]
# Set to a command line word, QNX_MAC_TEST_PAUSE tests a program left running instead: it runs the program
# with that argument, waits a moment, and with mi2 pauses it and quits; with dap it just disconnects.
pause_arg = os.environ.get("QNX_MAC_TEST_PAUSE")
TIMEOUT = 120
result = {"mode": mode, "clean": True, "stray_output": []}
failures = []


def fail(what):
    failures.append(what)


# If qnx-mac exits early, writing to it fails: report what it said instead of a traceback.
sys.excepthook = lambda *exc: (
    print(json.dumps({"mode": mode, "fatal": repr(exc[1]), "stderr": "".join(stderr_lines)[-2000:], "qnx_mac_status": proc.poll()}, indent=2)),
    sys.exit(1),
)
stderr_lines = []
proc = subprocess.Popen(
    [qnx_mac, "debug", "--interpreter", mode, *extra, program, *([pause_arg] if pause_arg else [])],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    bufsize=0,
)
threading.Thread(target=lambda: [stderr_lines.append(l.decode("utf-8", "replace")) for l in proc.stderr], daemon=True).start()


def wait_exit():
    try:
        return proc.wait(timeout=60)
    except subprocess.TimeoutExpired:
        proc.kill()
        return None


if mode == "mi2":
    # GDB's own -x session, its messages and the program's output are stream records; each line of the
    # MI protocol starts with one of these, optionally after a token.
    MI_LINE = re.compile(r"^(\d*[\^*=+~@&])|^\(gdb\) ?$")
    lines = queue.Queue()

    def reader():
        for raw in proc.stdout:
            text = raw.decode("utf-8", "replace").rstrip("\r\n")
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
        if reply != f"{token}^done":
            fail(f"{name}: -exec-interrupt got {reply}")

    # The prompt appears once GDB has read the session file.
    until(r"^\(gdb\)")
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
        status = wait_exit()
        result["qnx_mac_status"] = status
        result["failures"] = failures
        print(json.dumps(result, indent=2))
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
                continue
            size = int(match.group(1))
            body = b""
            while len(body) < size:
                body += proc.stdout.read(size - len(body))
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
    if pause_arg:
        launch = send("launch", {"program": "/opt/qnx-mac-debug/program", "cwd": "/tmp"})
        if not wait(lambda m: m.get("type") == "event" and m.get("event") == "initialized"):
            fail("no initialized event")
        request("configurationDone")
        response(launch)
        # GDB's DAP can't pause this target, but ending a session whose program is still running must work.
        time.sleep(6)
        request("disconnect", {"terminateDebuggee": True})
        status = wait_exit()
        result["qnx_mac_status"] = status
        result["failures"] = failures
        print(json.dumps(result, indent=2))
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

status = wait_exit()
result["qnx_mac_status"] = status
result["stderr"] = "".join(stderr_lines)[-2000:]
if status is None:
    fail("qnx-mac debug did not exit after the editor disconnected")
result["failures"] = failures
print(json.dumps(result, indent=2))
sys.exit(1 if failures or not result["clean"] else 0)
