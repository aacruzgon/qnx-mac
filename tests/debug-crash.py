#!/usr/bin/env python3
"""Sets off the SDP's GDB's internal error in a `qnx-mac debug --interpreter mi2` session, as an editor
that sends nothing more would see it: a conditional breakpoint that is never true on a function that
two threads call in a loop (tests/debug/race.c), then -exec-run, with standard input left open. The
session must then end by itself (README, "When GDB crashes").

Usage: debug-crash.py <qnx-mac> <program> [seconds to wait for the crash (60)]
Prints one JSON object:
  crashed   whether GDB wrote its fatal error ("Fatal signal" or an internal error) on standard output
  status    qnx-mac's exit status, or null if it didn't end within 30 seconds of the crash
  seconds   from GDB's fatal error to qnx-mac's end
  console   the console record (~) qnx-mac wrote about the crash, if any
  stderr    the lines qnx-mac wrote to standard error about the crash
  stray     lines on standard output that aren't MI
"""
import json
import re
import subprocess
import sys
import threading
import time

qnx_mac, program = sys.argv[1:3]
wait_crash = float(sys.argv[3]) if len(sys.argv) > 3 else 60
MI_LINE = re.compile(r"^(\d*[\^*=+~@&])|^\(gdb\) ?$")
FATAL = re.compile(r'^&"(Fatal signal: "|.*internal-error: )')

proc = subprocess.Popen([qnx_mac, "debug", "--interpreter", "mi2", program],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
lines, stderr = [], []
fatal_at = threading.Event()
moment = {}


def read_stdout():
    for raw in proc.stdout:
        text = raw.decode("utf-8", "replace").rstrip("\r\n")
        lines.append(text)
        if FATAL.match(text) and not fatal_at.is_set():
            moment["fatal"] = time.monotonic()
            fatal_at.set()


def read_stderr():
    for raw in proc.stderr:
        stderr.append(raw.decode("utf-8", "replace").rstrip("\n"))


threading.Thread(target=read_stdout, daemon=True).start()
threading.Thread(target=read_stderr, daemon=True).start()


def until(pattern, timeout):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if any(pattern in line for line in list(lines)):
            return True
        if proc.poll() is not None:
            return False
        time.sleep(0.05)
    return False


def send(text):
    try:
        proc.stdin.write(text.encode() + b"\n")
        proc.stdin.flush()
    except OSError:
        pass


def finish(status):
    """Ends qnx-mac if it is still there: the end of its input, then SIGTERM, then SIGKILL."""
    if status is None:
        try:
            proc.stdin.close()
        except OSError:
            pass
        try:
            proc.wait(timeout=30)
        except subprocess.TimeoutExpired:
            proc.terminate()
            try:
                proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


result = {"crashed": False, "status": None, "seconds": None}
until("(gdb)", 120)
send('1-break-insert -c "id == 99" tick')
until("1^done", 60)
send("2-exec-run")
if fatal_at.wait(wait_crash):
    result["crashed"] = True
    try:
        result["status"] = proc.wait(timeout=30)
        result["seconds"] = round(time.monotonic() - moment["fatal"], 1)
    except subprocess.TimeoutExpired:
        pass
finish(result["status"])
time.sleep(0.2)
result["console"] = [line for line in lines if line.startswith('~"qnx-mac: GDB')]
result["stderr"] = [line for line in stderr if "crashed" in line or "internal-error" in line][:6]
result["stray"] = [line[:200] for line in lines if line and not MI_LINE.match(line)]
print(json.dumps(result, indent=2))
