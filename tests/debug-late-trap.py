#!/usr/bin/env python3
"""A breakpoint trap that QNX reports late, through `qnx-mac debug --interpreter mi2`, on real QNX.

tests/debug/together.c lets two threads reach one line at the same moment, each on its own CPU. With a
breakpoint there, both trap; GDB reports one stop, and QNX keeps the other thread's trap until the
program is resumed. The session deletes the breakpoint and continues: GDB then stops the program with a
SIGTRAP at a breakpoint it no longer has, unless qnx-mac's relay (libexec/qnx-mac/debug-input.pl)
recognises the trap and resumes the program. Each session must run to the end. It happens in most
sessions, not all, so up to <sessions> are run until <wanted> have shown it; the result says how many did.
Then the program's own SIGTRAPs, from raise and from a trap instruction, must still be reported.

Prints one JSON object and exits 0 if every session behaved.
Usage: debug-late-trap.py <qnx-mac> <together> <line> [<sessions> [<wanted>]]"""
import json
import queue
import subprocess
import sys
import threading
import time

qnx_mac, program, line = sys.argv[1:4]
sessions = int(sys.argv[4]) if len(sys.argv) > 4 else 6
wanted = int(sys.argv[5]) if len(sys.argv) > 5 else 2
NOTE = "qnx-mac: thread "
result = {"sessions": [], "own_traps": {}, "failures": []}


class Session:
    def __init__(self, *args):
        self.process = subprocess.Popen(
            [qnx_mac, "debug", "--interpreter", "mi2", program, *args],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.lines = queue.Queue()
        self.seen = []
        self.token = 0
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for raw in self.process.stdout:
            self.lines.put(raw.decode("utf-8", "replace"))
        self.lines.put(None)

    def send(self, command):
        self.token += 1
        self.process.stdin.write(f"{self.token}{command}\n".encode())
        self.process.stdin.flush()
        return str(self.token)

    def until(self, test, timeout=120):
        end = time.time() + timeout
        while time.time() < end:
            try:
                line = self.lines.get(timeout=max(0.1, end - time.time()))
            except queue.Empty:
                break
            if line is None:
                break
            self.seen.append(line)
            if test(line):
                return line
        return None

    def reply(self, token):
        return self.until(lambda l: l.startswith(token + "^"))

    def stop(self):
        return self.until(lambda l: l.startswith("*stopped"))

    def end(self):
        try:
            self.send("-gdb-exit")
            self.process.stdin.close()
            self.process.wait(timeout=60)
        except (OSError, subprocess.TimeoutExpired):
            self.process.kill()
            self.process.wait()
        return self.process.returncode


def short(line):
    return (line or "<none>").strip()[:200]


late = 0
for n in range(sessions):
    session = Session()
    entry = {}
    session.until(lambda l: l.startswith("(gdb)"))
    session.reply(session.send(f'-break-insert -f "together.c:{line}"'))
    session.send("-exec-run")
    first = session.stop()
    entry["first"] = short(first)
    if first and f'line="{line}"' in first:
        session.reply(session.send("-break-delete 1"))
        session.send("-exec-continue")
        last = session.stop()
        entry["last"] = short(last)
        entry["late_trap"] = any(l.startswith("&\"" + NOTE) for l in session.seen)
        late += entry["late_trap"]
        if not last or 'reason="exited-normally"' not in last:
            result["failures"].append(f"session {n + 1}: after the delete, the program didn't run to the end: {short(last)}")
        if not any(l.startswith('@"total=3') for l in session.seen):
            result["failures"].append(f"session {n + 1}: the program's output is missing")
    else:
        result["failures"].append(f"session {n + 1}: no stop at line {line}: {short(first)}")
    entry["exit"] = session.end()
    result["sessions"].append(entry)
    if result["failures"] or late >= wanted:
        break
result["late_traps"] = late

# The program's own SIGTRAP is the program's: reported, not resumed.
for how in ("raise", "brk"):
    session = Session(how)
    session.until(lambda l: l.startswith("(gdb)"))
    session.send("-exec-run")
    stop = session.stop()
    result["own_traps"][how] = short(stop)
    if not stop or 'signal-name="SIGTRAP"' not in stop:
        result["failures"].append(f"{how}: the program's own SIGTRAP wasn't reported: {short(stop)}")
    if any(l.startswith("&\"" + NOTE) for l in session.seen):
        result["failures"].append(f"{how}: qnx-mac took the program's own SIGTRAP for a late breakpoint")
    session.send("-exec-continue")
    session.stop()
    session.end()

print(json.dumps(result, indent=1))
sys.exit(1 if result["failures"] else 0)
