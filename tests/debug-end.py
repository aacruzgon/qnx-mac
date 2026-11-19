#!/usr/bin/env python3
"""Ends a `qnx-mac debug --interpreter mi2` session the way an editor may, and says what GDB did with the
program, for tests/debug-tests.sh's checks of the kill that qnx-mac sends GDB before the end of a session
(the SDP's GDB detaches from a program it started, rather than kill it).

Usage: debug-end.py <qnx-mac> <program> <how> [<pid>]
  how: exit-running, exit-stopped, eof-running or eof-stopped: the program started with -exec-run, with
       the argument "wait", left running or paused with -exec-interrupt, then -gdb-exit or the end of
       the session's input; attach: -target-attach <pid> in a session that started nothing, then -gdb-exit.
Prints one JSON object: fate ("killed" or "detached", from GDB's "[Inferior 1 (pid N) killed]", or ""),
pid, qnx-mac's exit status, the seconds the end took, and failures; exits 0 if there are none.
"""
import json
import queue
import re
import subprocess
import sys
import threading
import time

qnx_mac, program, how = sys.argv[1:4]
attach_pid = sys.argv[4] if len(sys.argv) > 4 else None
TIMEOUT = 90
result = {"how": how, "fate": "", "pid": None, "status": None, "seconds": None, "failures": [], "last_lines": []}
args = [qnx_mac, "debug", "--interpreter", "mi2", program] + ([] if how == "attach" else ["wait"])
proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
lines = queue.Queue()


def read():
    for raw in proc.stdout:
        lines.put(raw.decode("utf-8", "replace").rstrip("\n"))
    lines.put(None)


threading.Thread(target=read, daemon=True).start()
seen = []


def until(pattern, timeout=TIMEOUT):
    end = time.time() + timeout
    while time.time() < end:
        try:
            line = lines.get(timeout=0.5)
        except queue.Empty:
            continue
        if line is None:
            return None
        seen.append(line)
        match = re.search(pattern, line)
        if match:
            return match
    return None


def send(text):
    proc.stdin.write((text + "\n").encode())
    proc.stdin.flush()


def fail(what):
    result["failures"].append(what)


def finish():
    result["last_lines"] = seen[-12:]
    print(json.dumps(result, indent=1))
    sys.exit(1 if result["failures"] else 0)


if how == "attach":
    if not until(r"^\(gdb\)"):
        fail("no prompt")
        finish()
    send(f"1-target-attach {attach_pid}")
    if not until(r"^1\^done"):
        fail("no attach")
    result["pid"] = int(attach_pid)
else:
    send("1-exec-run")
    started = until(r'^=thread-group-started,id="i1",pid="(\d+)"')
    if not started:
        fail("not started")
        finish()
    result["pid"] = int(started.group(1))
    if not until(r'^@"waiting pid='):
        fail("the program didn't run")
    if how.endswith("-stopped"):
        send("2-exec-interrupt")
        if not until(r"^\*stopped"):
            fail("no stop after -exec-interrupt")
start = time.time()
if how.startswith("eof-"):
    proc.stdin.close()
else:
    send("9-gdb-exit")
fate = until(r"^~\"\[Inferior 1 \(pid \d+\) (killed|detached)\]")
if fate:
    result["fate"] = fate.group(1)
until(r"^\^exit", 10)
try:
    result["status"] = proc.wait(timeout=TIMEOUT)
except subprocess.TimeoutExpired:
    fail("the session didn't end")
    proc.kill()
    result["status"] = proc.wait()
result["seconds"] = round(time.time() - start, 2)
finish()
