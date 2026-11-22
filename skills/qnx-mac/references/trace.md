# Traces: why a thread waited, and at which priority

When a program is slow, hangs, misses its period or runs things in the wrong order, trace it in the
persistent VM (`qnx-mac vm start` first; one-shot runs don't trace):

```sh
qnx-mac trace --json --timeout 60 ./app args        # the program, with QNX recording kernel events
qnx-mac trace --json --seconds 2                    # the whole system, no program
```

The result is `run`'s, plus `trace`. Read `trace.process.threads`: for each thread (`name`, as
`pthread_setname_np` set it), `seconds` per state (`RUNNING`; `READY` means it could run but higher
priorities held the CPUs; `MUTEX`, `CONDVAR`, `SEND`, `REPLY`, `RECEIVE`, `NANOSLEEP`, `JOIN` say what it
waited on), `priorities` (inherited ones included: a thread that ran at a priority above its own got
it through a mutex or a message; a new thread also starts at its creator's priority until it sets
its own, so that one isn't inheritance), and `longest_blocked`. A thread id QNX reused for a later thread (created after an earlier one ended)
appears once per thread. `user_events` holds the program's own
`trace_logf()`/`trace_logi()` markers (`<sys/trace.h>`) with their times: add some around the code in
question. A hung program still gets its trace at the timeout (exit 124), ending where it was stuck; the
timeout counts from the deploy's start, so the trace covers less than `--timeout` (seconds less on a
busy Mac).
QEMU emulates the CPU, so compare orders, states and priorities, never durations with real hardware.
`trace.path` is the file for the person: tell them to open it in https://ui.perfetto.dev (Open trace
file); `trace.warning`, when set, says the file is large enough (over about 500 MB) that Perfetto may
struggle: then trace again with `--seconds` or a lower `--max-mb`. Other options: `--max-mb <n>` (default 64; `truncated` says the recording was cut, `truncated_by`
why: `max_mb`, `seconds`, `memory`, `tracelogger` with `tracelogger_error`, or `ring`; the first
three mean the program's end isn't in the trace; after a timeout, only `max_mb` and `seconds` are
told, and `false` means the trace runs to the timeout unless `/dev/shmem` filled up), `--ring`
(only the last part; `--max-mb` at most 384), `--fast`, `--no-kernel-calls`, `--no-interrupts`, `-o <file>`. Exit 126 with
`tracelogger is already running` means another trace is being recorded: wait and retry.
