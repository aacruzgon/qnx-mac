# The system log: what drivers, services and slog2f() said

A resource manager that won't register, a driver that rejects a device, `syslog()` and `slog2f()`
report in QNX's system log, not on stderr. `qnx-mac run --json --log` returns a run's own entries;
`qnx-mac log --json [--program <name>] [--buffer-set <name>] [--pid <n>] [--severity error] [-n <n>]
[--wait <s>]` reads the persistent VM's (exit 1: couldn't read it; 130 if interrupted; no match is an empty `entries`).

## A run's own entries: `run --log`

```sh
qnx-mac run --json --log ./resmgr      # in a one-shot boot or the persistent VM alike
```

`run --json`'s `log`, with `--log`: what the program and its children wrote to QNX's system log
during the run, `entries` (`time`, `pid`, `process`, `buffer_set`, `severity`, `code`, `message`),
`matched`, `omitted`, `size_omitted` (entries past what a run brings back: 1 MB of them in a
one-shot run, 16 MB in the persistent VM), `error` (why the log is missing, such as a capture that
ran out of its 30 seconds, `QNX_MAC_LOG_CAPTURE_SECONDS`, which comes after the program's status and
never counts against `--timeout` or `run_seconds`); null without it.

The entries are those of the program and of every process that started during the run: its
children, whether they exited, still run or became daemons. A process that was already running,
such as `io-sock`, isn't counted. A missing log never changes the exit status. This is the way to
see why a resource manager or driver you run failed: run it with `--log` and read `log.entries`.

## The persistent VM's log: `qnx-mac log`

`qnx-mac log` needs the persistent VM (`qnx-mac vm start`); it reads the whole system log there,
services included.

```sh
qnx-mac log --json --severity warning -n 20       # the last 20 warnings and worse, from every process
qnx-mac log --json --program my-driver            # one program's entries, running or exited
qnx-mac log --json --buffer-set io_sock           # one buffer set (a service's, or a slog2_register() name)
qnx-mac log --json --program my-server --wait 10  # then up to 10 s for new ones: read new_entries
```

| Option | What it does |
| --- | --- |
| `--program <name>` | A running process with this name, or a buffer set named after the program, as `syslog()` names theirs. slogger2 stores `-` and `+` as `_`, and a first character that isn't a letter or `_` as `_` (`log-probe` writes to `log_probe`); both spellings match. Repeatable |
| `--buffer-set <name>` | Buffer sets with this name: `io_sock`, `devb_virtio`, or what a program gave `slog2_register()`. Repeatable |
| `--pid <pid>` | That process. Repeatable |
| `--severity <level>` | That severity and more severe: `critical`, `error`, `warning`, `notice`, `info`, `debug1`, `debug2` (or 0 to 7) |
| `-n`, `--lines <n>\|all` | The last n matching entries (default 100, 10 with `--follow`) |
| `-f`, `--follow` | Then print new entries until Ctrl-C (exit 130); in a tool with a time limit, prefer `--wait` |
| `--wait <s>` | Then wait up to s seconds for new entries, ending half a second after the first ones come |
| `--json` | One result: `entries` (`time` in UTC, `epoch_ms`, `pid`, `tid`, `process`, `buffer_set`, `buffer`, `severity`, `severity_level`, `code`, `message`), `matched`, `omitted`, `warnings`, `error`; with `--wait`, `new_entries`; with `--follow`, one entry per line |

`qnx-mac log` exits 0 when it read the log, matching entries or not, 1 when it couldn't (no VM, SSH,
the reader failing; `error` says what to do), 2 for a usage error, and 130 when Ctrl-C ends a
`--follow` or `--wait`.

- QNX keeps the log in RAM: an exited process's entries go once 16 more processes that logged have
  exited. Read them soon after the run, or use `run --log`, which reads them in the run itself.
- The log is data from QNX: in text output, control characters come out escaped (`\x1b`, `\t`),
  bytes that aren't UTF-8 as `\xNN`, and a backslash as `\\`.
