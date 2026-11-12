#!/usr/bin/env python3
"""Drives `qnx-mac debug <program> wait` through a real pseudo-terminal, as a person does: GDB stops at
main, readline completes a command and recalls it from the history, a Ctrl-C while the program runs
stops it, and the session ends with quit. qnx-mac's hint for a thread that ended (container/gdb-hint.py)
must stay silent through all that; then the fault is simulated, since it is rare: the hook is told that
the program was resumed and that no thread can be read, and its line must appear once, before the next
prompt, with GDB left on its thread. Prints what it saw and exits 0 if each step behaved.
Usage: debug-tty.py <qnx-mac> <program>"""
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
            # Without GDB's colours, which would split the text matched.
            buffer += re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", data.decode("utf-8", "replace"))
    return None


seen = until(r"\(gdb\) ")
print("MAIN:", (seen or "<none>")[-300:])
if not seen or "main" not in seen:
    print("no stop at main")
    sys.exit(1)
# Readline: Tab completes "info thr" to "info threads", and the up arrow brings it back.
os.write(fd, b"info thr\t")
seen = until(r"info threads ", 30)
print("COMPLETION:", seen or "<none>")
if not seen:
    print("Tab did not complete the command")
    sys.exit(1)
os.write(fd, b"\n")
seen = until(r"\(gdb\) ", 30)
print("INFO THREADS:", (seen or "<none>")[-300:])
if not seen or not re.search(r"\* 1 +pid \d+ tid 1", seen):
    print("info threads did not list thread 1, selected")
    sys.exit(1)
os.write(fd, b"\x1b[A")
seen = until(r"info threads", 30)
os.write(fd, b"\n")
seen = until(r"\(gdb\) ", 30)
print("HISTORY:", (seen or "<none>")[-300:])
if not seen or not re.search(r"\* 1 +pid \d+ tid 1", seen):
    print("the up arrow did not recall info threads")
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
if "qnx-mac:" in seen:
    print("the hint appeared after a stop that GDB reported")
    sys.exit(1)
# The hook's own look at the threads, on QNX: thread 1 can be read, and none can't.
os.write(fd, b"python import __main__ as m; print('threads', m._threads())\n")
seen = until(r"\(gdb\) ", 30)
print("THREADS:", (seen or "<none>")[-300:])
if not seen or "threads ([1], [])" not in seen:
    print("the hook did not read thread 1")
    sys.exit(1)
# The fault, simulated: no thread can be read, and the program was resumed with no stop since.
os.write(fd, b"python import __main__ as m; m._readable = lambda thread: False; m._Watch.resumed = True\n")
seen = until(r"\(gdb\) ", 30)
print("SIMULATED:", (seen or "<none>")[-400:])
hint = 'qnx-mac: a thread ended as GDB resumed the program, and GDB left the program stopped. No thread is left'
if not seen or seen.count("qnx-mac:") != 1 or hint not in seen:
    print("the simulated fault did not give the hint once, before the prompt")
    sys.exit(1)
os.write(fd, b"info threads\n")
seen = until(r"\(gdb\) ", 30)
print("AFTER:", (seen or "<none>")[-300:])
if not seen or "qnx-mac:" in seen or not re.search(r"\* 1 +pid \d+ tid 1", seen):
    print("after the hint: a second hint, or GDB not on its thread")
    sys.exit(1)
os.write(fd, b"quit\n")
until(r"y or n", 30)
os.write(fd, b"y\n")
while until(r".+", 20):
    pass
_, status = os.waitpid(pid, 0)
print("EXIT:", os.waitstatus_to_exitcode(status))
sys.exit(0 if os.waitstatus_to_exitcode(status) == 0 else 1)
