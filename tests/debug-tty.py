#!/usr/bin/env python3
"""Drives `qnx-mac debug <program> wait` through a real pseudo-terminal, as a person does: GDB stops at
main, a Ctrl-C while the program runs stops it, and the session ends with quit. Prints what it saw and
exits 0 if each step behaved. Usage: debug-tty.py <qnx-mac> <program>"""
import os
import pty
import re
import select
import sys
import time

qnx_mac, program = sys.argv[1:3]
pid, fd = pty.fork()
if pid == 0:
    os.execv(qnx_mac, [qnx_mac, "debug", program, "wait"])

buffer = ""


def until(pattern, timeout=120):
    global buffer
    end = time.time() + timeout
    while time.time() < end:
        match = re.search(pattern, buffer)
        if match:
            done = buffer[: match.end()]
            buffer = buffer[match.end() :]
            return done
        ready, _, _ = select.select([fd], [], [], 0.5)
        if ready:
            try:
                data = os.read(fd, 65536)
            except OSError:
                return None
            if not data:
                return None
            buffer += data.decode("utf-8", "replace")
    return None


seen = until(r"\(gdb\) ")
print("MAIN:", (seen or "<none>")[-300:])
if not seen or "main" not in seen:
    print("no stop at main")
    sys.exit(1)
os.write(fd, b"continue\n")
until(r"Continuing", 30)
time.sleep(3)
os.write(fd, b"\x03")  # Ctrl-C
seen = until(r"\(gdb\) ", 60)
print("INTERRUPT:", (seen or "<none>")[-300:])
if not seen or "Program stopped" not in seen:
    print("Ctrl-C did not stop the program")
    sys.exit(1)
os.write(fd, b"quit\n")
until(r"y or n", 30)
os.write(fd, b"y\n")
while until(r".+", 20):
    pass
_, status = os.waitpid(pid, 0)
print("EXIT:", os.waitstatus_to_exitcode(status))
sys.exit(0 if os.waitstatus_to_exitcode(status) == 0 else 1)
