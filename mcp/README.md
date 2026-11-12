# qnx-mac-mcp

qnx-mac's MCP server: the tools a coding agent uses to check the setup, start the persistent QNX
VM, build programs, run them on QNX, and debug them with GDB across tool calls. Users build and
install it with `qnx-mac mcp` (see the README's "The MCP server"); clients run `qnx-mac mcp serve`.

- [docs/mcp.md](../docs/mcp.md) is the design: the protocol, the clients, every tool, debug
  sessions, limits, cancellation, shutdown and tests.
- [docs/rust-style.md](../docs/rust-style.md) is the house style the code follows, with the lint
  table in `Cargo.toml` and `clippy.toml`.

```sh
cargo build                     # or bin/qnx-mac mcp build, for the release binary clients run
cargo test                      # unit tests, the fake qnx-mac, the MCP client test; no QNX needed
QNX_MAC_MCP_E2E=1 cargo test --test e2e -- --test-threads=1   # against real QNX, one VM
```

`cargo doc --open` shows the modules: `server` and `tools` are what clients see; `debug` holds the
GDB/MI parser and the session state machine, which do no I/O, and the actor that drives one session's
`qnx-mac debug --interpreter mi2`; `jobs` holds work that outlives a tool call; `process`, `paths`,
`build_args` and `limits` hold the rules every child, path, compiler argument and buffer follows.
