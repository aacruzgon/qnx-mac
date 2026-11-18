#!/usr/bin/env python3
"""Says whether a session that tests/debug-protocol.py ran failed because of the SDP's GDB failing one of
its own checks while threads step (README, "When GDB crashes"): a fault qnx-mac can't fix, which
tests/debug-tests.sh runs once more and counts as a GDB flake.

Only that internal error counts, in finish_step_over or resume_1, in GDB's MI stream. A crash as GDB
ended the session ("terminate called after throwing an instance of 'gdb_exception_quit'") is one that
qnx-mac's own interrupt caused before, and must fail the test if it comes back; a fatal signal alone
could be either. Neither is retried, and neither is a session that shows both.

Usage: debug-flake.py <debug-protocol.py result>
Prints GDB's line about the internal error when the session is a flake, and nothing otherwise.
"""
import json
import re
import sys

FLAKE = re.compile(r"internal-error: (?:finish_step_over|resume_1): ")
NOT_A_FLAKE = re.compile(r"gdb_exception_quit|terminate called")

try:
    with open(sys.argv[1], encoding="utf-8") as f:
        result = json.load(f)
except (OSError, ValueError):
    sys.exit()
lines = [line for line in result.get("gdb_crash") or [] if isinstance(line, str)]
if any(NOT_A_FLAKE.search(line) for line in lines):
    sys.exit()
for line in lines:
    # qnx-mac's report on standard error repeats GDB's lines; GDB's own are in the MI stream.
    if not line.startswith("stderr: ") and FLAKE.search(line):
        print(line[:200])
        break
