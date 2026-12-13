# qnx-mac-mcp

qnx-mac's MCP server: the tools a coding agent uses to check the setup, start the persistent QNX
VM, build programs, run them on QNX, and debug them with GDB across tool calls. It also serves
qnx-mac's Agent Skill, the checkout's `skills/qnx-mac` (an installation's
`share/qnx-mac/skills/qnx-mac`), as `skill://qnx-mac/...` resources through MCP's skills extension
(SEP-2640; `src/skills.rs`), so that a client that loads skills from servers, such as Claude Code,
gets the guide with the tools. Users of a checkout build and install it with `qnx-mac mcp` (see the
README's "The MCP server"); Homebrew's formula builds it into `libexec/qnx-mac/qnx-mac-mcp`, which
`qnx-mac mcp` then uses as it is. Clients run `qnx-mac mcp serve`. `qnx-mac-mcp uninstall` removes
the entries `install` wrote (`src/uninstall.rs`), for `qnx-mac uninstall`. Its version is
`Cargo.toml`'s, which is qnx-mac's (`share/qnx-mac/VERSION`; `tests/release.sh` checks).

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
