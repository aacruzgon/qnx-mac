//! qnx-mac's MCP server, `qnx-mac-mcp`.
//!
//! It lets an AI client drive qnx-mac over the Model Context Protocol: check the setup, start and
//! stop the persistent QNX VM, build programs, run them on QNX, and debug them with GDB across tool
//! calls. Everything goes through `bin/qnx-mac` and its `--json` output; the server adds only what
//! the command line has no reason to have: jobs that outlive a tool call, output caps, path roots,
//! a build-argument allowlist and GDB/MI sessions.
//!
//! The design is `docs/mcp.md` in the qnx-mac repository, and the house style `docs/rust-style.md`.

pub mod build_args;
pub mod cli;
pub mod convert;
pub mod core;
pub mod coverage;
pub mod deadline;
pub mod debug;
pub mod forward;
pub mod ids;
pub mod install;
pub mod jobs;
pub mod limits;
pub mod log;
pub mod options;
pub mod paths;
pub mod process;
pub mod program_env;
pub mod project;
pub mod schema;
pub mod serial;
pub mod server;
pub mod skills;
pub mod tools;
pub mod trace;
pub mod truncate;
pub mod uninstall;
