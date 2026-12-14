# QNX 8.0 codelabs

Hands-on tutorials for QNX 8.0 that you follow on an Apple Silicon Mac. In each one you write a small
program, build it on the Mac with [qnx-mac](../../README.md), run it on QNX 8.0 in a virtual machine,
and learn how QNX works by watching what your program does. You don't need any QNX hardware.

| Codelab | What you learn | Time | Level |
| --- | --- | --- | --- |
| [QNX message passing: a server and a client](message-passing.md) | Channels and connections, `MsgSend()`, `MsgReceive()` and `MsgReply()`, the blocked states, pulses, and a kernel trace of your messages | 60 min | Introductory |
| [A QNX resource manager: your own /dev/memo](resource-manager.md) | How QNX turns `open()`, `read()` and `write()` into messages, and how to serve a device of your own with `resmgr_attach()` | 50 min | Introductory |
| [Debug a QNX program on your Mac](debugging.md) | Crashes and core files, QNX's heap checker, GDB with several threads in VS Code, thread states in a kernel trace, and code coverage | 60 min | Intermediate |
| [Rust on QNX 8.0](rust.md) | Building Rust for QNX, calling QNX's kernel from Rust, message passing in Rust, tests, panics, debugging and coverage | 50 min | Introductory, some Rust |
| [Develop for QNX with an AI coding agent](ai-agents.md) | qnx-mac's MCP server and Agent Skill in Claude Code and Claude Desktop: an agent builds, runs, debugs and fixes a QNX program | 45 min | Beginner |

New to QNX? Start with message passing, then the resource manager, which builds on it. The others
stand on their own.

## Before you start

Every codelab needs a Mac with Apple Silicon and qnx-mac installed and set up. Follow the README's
[Quick start](../../README.md#quick-start) up to `qnx-mac doctor`. Setup installs the QNX SDP 8.0
under your own myQNX license (the free non-commercial license works). Each codelab's "What you need"
lists anything else it uses, such as CMake, VS Code, rustup or Claude Code.

## The code

Each codelab's finished code is in the folder of the same name, next to it: for example
[message-passing/](message-passing/). The debugging and AI-agent codelabs start from code of their
own, which their folders hold in `start/`; the AI-agent codelab's finished project is in its
`finished/`. A test script for each one, in [tests/](../../tests), builds that code and runs it on
QNX, checking the output the codelab shows, so the codelabs keep working as qnx-mac changes.
