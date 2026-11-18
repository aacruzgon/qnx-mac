# Port forwards: reaching a QNX server from the Mac

A QNX program in the persistent VM that serves TCP (HTTP, WebSocket) is reached from the Mac through
a port on the Mac's `127.0.0.1`:

```sh
qnx-mac vm forward add <guest port> [--host-port N] --json   # default: the same number; below 1024, a free port
curl -s http://127.0.0.1:<host port>/                         # the result's "url"
qnx-mac vm forward list --json                                 # state: active, waiting (VM stopped) or failed; re-opens any that isn't open
qnx-mac vm forward rm <host port>... | --all --json
```

- The forward connects to `127.0.0.1` on QNX: a server bound to `0.0.0.0` (`INADDR_ANY`) or
  `127.0.0.1` is reached, one bound to `10.0.2.15` only is not. `add` warns about that, or that
  nothing listens yet, in `warnings` (`guest_listener` says where it listens); fix the program, the
  forward can stay.
- Start the server with `qnx-mac run` in the background (it runs until it exits or the run's
  `--timeout`), then add the forward; or add it first, it waits for a listener. Forwards are saved
  and applied at every `vm start` until removed; `vm stop` closes them. A `failed` forward whose
  SSH connection ended, or whose port came free, is applied again by `vm forward list` (so it isn't
  read-only); `vm status` only reports.
- A port on the Mac already in use fails with `"ok": false` and `holder`; pick another
  `--host-port` (or 0 for any free one), don't stop the holder.
- TCP only, and only on the Mac's `127.0.0.1`: no option opens it to the network. Many connections
  at once, as a browser opens them, are fine.
