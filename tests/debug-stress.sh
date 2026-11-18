#!/bin/bash
# Measures how often a qnx-mac debug session fails because GDB crashes, the way tests/debug-tests.sh's
# "two sessions at once" runs them: rounds of concurrent MI sessions (tests/debug-protocol.py mi2: a
# breakpoint in a thread, the stack, locals, a step, -gdb-exit) under CPU load. The SDP's GDB crashes
# now and then in such sessions (README, "When GDB crashes"), too rarely for one test run to show it.
# Needs the installed SDP and a persistent VM that is already up (qnx-mac vm start); it starts none.
#
# Usage: tests/debug-stress.sh [rounds (20)] [sessions per round (2)] [load processes (6)]
# Environment: QNX_MAC_TEST_SETUP    MI commands for each session before its breakpoint, one per line,
#                                    such as -gdb-set scheduler-locking step (see debug-protocol.py)
#              QNX_MAC_TEST_TIMEOUT  seconds each step of a session may take (60): a GDB that hangs
# Prints one line per session and a summary, and keeps each session's result under build/tests/debug-stress.
# Exits 0 when every session passed, 1 otherwise, 2 when it couldn't run.
set -uo pipefail
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
qnx_mac="$root/bin/qnx-mac"
out="$root/build/tests/debug-stress"
rounds="${1:-20}" per_round="${2:-2}" load="${3:-6}"
for n in "$rounds" "$per_round" "$load"; do
  [[ "$n" =~ ^[0-9]+$ ]] || { echo "usage: tests/debug-stress.sh [rounds] [sessions per round] [load processes]" >&2; exit 2; }
done

if [[ "$("$qnx_mac" vm status --json 2>/dev/null)" != *'"state":"running"'* ]]; then
  echo "debug-stress: no persistent VM is running; start one first (qnx-mac vm start)" >&2
  exit 2
fi

rm -rf "$out"
mkdir -p "$out"
cp "$root/tests/debug/threads.cpp" "$out/"
(cd "$out" && "$root/bin/qnx-clang++" -g -O0 threads.cpp -o threads) || exit 2

# The load: busy processes, each stopped by its own process id however this script ends.
load_pids=()
stop_load() {
  local pid
  for pid in ${load_pids[@]+"${load_pids[@]}"}; do
    kill "$pid" 2>/dev/null
  done
}
trap stop_load EXIT
for ((i = 0; i < load; i++)); do
  yes >/dev/null &
  load_pids+=($!)
done

export QNX_MAC_TEST_TIMEOUT="${QNX_MAC_TEST_TIMEOUT:-60}"
start=$SECONDS
for ((round = 1; round <= rounds; round++)); do
  pids=()
  for ((i = 1; i <= per_round; i++)); do
    python3 "$root/tests/debug-protocol.py" mi2 "$qnx_mac" "$out/threads" "$out/threads.cpp" 22 \
      >"$out/session-$round-$i.json" 2>&1 &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do
    wait "$pid"
  done
  for ((i = 1; i <= per_round; i++)); do
    python3 - "$out/session-$round-$i.json" "$round.$i" <<'PY'
import json, sys
try:
    r = json.load(open(sys.argv[1]))
except ValueError:
    print(f"{sys.argv[2]}: no result")
    sys.exit()
crash = " | ".join(r.get("gdb_crash") or [])
print(f"{sys.argv[2]}: status {r.get('qnx_mac_status')}, failures {r.get('failures')}" + (f", crash: {crash[:300]}" if crash else ""))
PY
  done
done

echo "debug-stress: $((rounds * per_round)) sessions in $((SECONDS - start))s, $load load processes"
python3 - "$out" <<'PY'
import collections, glob, json, os, sys
kinds = collections.Counter()
statuses = collections.Counter()
for path in sorted(glob.glob(os.path.join(sys.argv[1], "session-*.json"))):
    try:
        r = json.load(open(path))
    except ValueError:
        kinds["no result"] += 1
        continue
    status = r.get("qnx_mac_status")
    statuses[str(status)] += 1
    crash = " ".join(r.get("gdb_crash") or [])
    if "finish_step_over" in crash:
        kinds["GDB crashed: finish_step_over assertion (during a step)"] += 1
    elif "gdb_exception_quit" in crash:
        kinds["GDB crashed: gdb_exception_quit (at -gdb-exit)"] += 1
    elif crash:
        kinds["GDB crashed: other"] += 1
    elif status is None:
        kinds["qnx-mac debug didn't end (killed after the time limit)"] += 1
    elif status != 0:
        kinds[f"exit status {status}"] += 1
    elif r.get("failures") or not r.get("clean", True):
        kinds["other failure"] += 1
    else:
        kinds["passed"] += 1
for kind, count in sorted(kinds.items()):
    print(f"  {count:4d}  {kind}")
print("  statuses: " + ", ".join(f"{s}: {n}" for s, n in sorted(statuses.items())))
sys.exit(0 if set(kinds) == {"passed"} else 1)
PY
