# qnx-mac's MCP server: design

This is the specification for `qnx-mac-mcp`, a Model Context Protocol server that lets an AI client
drive qnx-mac: check the setup, start and stop the persistent QNX VM, build, run programs on QNX, and
debug them with GDB across tool calls. It is written for the worker who implements it and the
auditor who checks it; [rust-style.md](rust-style.md) is the house style it is checked against.
It is implemented in `mcp/`. What the implementation decided where this design was silent, and
where it departs from it, is listed in [Implementation decisions](#implementation-decisions) and
changed in place below; the few decisions the owner should confirm are in
[Decisions to confirm](#decisions-to-confirm).

Claims are labelled: **[tested]** means run on this Mac on 2026-11-11 (spikes in a scratch
directory, not committed), **[source]** means read in the named source code, **[docs]** means read in
the named documentation, **[read from the app, not tested]** means read in an installed app's
bundled code (Claude Desktop 5.1231.2's, on 2026-11-11), and **[unverified]** means none of these.

## Contents

- [At a glance](#at-a-glance)
- [Sources](#sources)
- [The protocol](#the-protocol)
- [The skill over MCP](#the-skill-over-mcp)
- [rmcp](#rmcp)
- [The clients](#the-clients)
- [Client support](#client-support)
- [Architecture](#architecture)
- [Shipping and installing](#shipping-and-installing)
- [Environment](#environment)
- [Tool conventions](#tool-conventions)
- [The tools](#the-tools)
- [Debug sessions](#debug-sessions)
- [Concurrency, limits and safety](#concurrency-limits-and-safety)
- [Cancellation](#cancellation)
- [Shutdown and cleanup](#shutdown-and-cleanup)
- [Testing](#testing)
- [Changes to bin/qnx-mac](#changes-to-binqnx-mac)
- [Dependencies](#dependencies)
- [Implementation decisions](#implementation-decisions)
- [Decisions to confirm](#decisions-to-confirm)
- [Not verified](#not-verified)

## At a glance

- A Rust crate in `mcp/`, binary `qnx-mac-mcp`, on **rmcp 3.13.0**. It speaks MCP over stdio only.
- It serves both protocol eras: the `initialize` handshake (2024-11-05 to 2025-11-25) that Codex,
  Zed and most clients use, and the stateless **2026-07-28** revision that Claude Code uses. rmcp
  does both on one stdio connection **[tested]**.
- **Tools**, and qnx-mac's Agent Skill as **resources** through the skills extension (SEP-2640,
  `io.modelcontextprotocol/skills`): `skill://qnx-mac/SKILL.md` and its references, from the
  checkout's `skills/qnx-mac` ([The skill over MCP](#the-skill-over-mcp)). Prompts, completion,
  sampling, elicitation, roots, logging and the tasks extension are not used: the clients this must
  work in either don't support them or don't show them to the model (see [The
  protocol](#the-protocol)).
- **No tool call lasts more than 45 seconds.** Codex and Zed end a tool call after 60 seconds by
  default **[source]**, and so does Claude Desktop **[read from the app, not tested]**. A run, a VM
  start, a build or a debug session that takes longer becomes a job or a session the model waits on
  with a second call. Progress notifications are sent while waiting, for clients that show them.
  The rule holds for every tool, not only the ones that wait (`deadline.rs`). Each call runs in a
  task of its own with a deadline 44 seconds after it starts. What the tool waits on itself (a
  job, a session's stop, GDB's answer) ends 2 seconds before that, whatever `wait_seconds` says, so
  that the reply can say what is going on. A request GDB hasn't answered by then, such as a stack
  of many threads, gets a refusal saying GDB is still working: the request goes on in the session,
  its answer is dropped, and `qnx_debug_wait` shows the state. Anything else still working at the
  deadline, such as `qnx_vm_stop`'s sessions' stops followed by `vm stop`, goes on in its task,
  which nothing drops halfway, and the call returns a refusal that says to look with
  `qnx_status`.
- The server calls `bin/qnx-mac` for everything, reading its `--json` output, and reimplements
  nothing. The debugger is `qnx-mac debug --interpreter mi2`, one child process per session, driven
  by a GDB/MI parser and a sans-I/O state machine.
- 33 tools by default, 43 with the opt-in ones: a root command on QNX (`qnx_vm_shell`), raw GDB
  commands (`qnx_debug_console`) and the eight serial tools, which reach the user's hardware
  (`--allow-serial`), are listed only when the user turns them on in the server's command line.
- `qnx-mac mcp build` builds it with cargo; `qnx-mac mcp serve` is what clients run;
  `qnx-mac mcp install --client <name>` writes a client's configuration.
- Supported now: Claude Desktop, Claude Code, Codex, VS Code with Copilot and Zed. Cursor and others
  come later ([Client support](#client-support)).

## Sources

| Source | Version, date | Used for |
| --- | --- | --- |
| [MCP specification](https://modelcontextprotocol.io/specification/2026-07-28), repository [modelcontextprotocol/modelcontextprotocol](https://github.com/modelcontextprotocol/modelcontextprotocol) | 2026-07-28 (latest, tag `2026-07-28`); draft at commit `0b22bfe`, 2026-11-11 | the protocol |
| Earlier revisions in the same repository | 2024-11-05, 2025-03-26, 2025-06-18, 2025-11-25 | what legacy clients negotiate |
| [rmcp](https://crates.io/crates/rmcp), [modelcontextprotocol/rust-sdk](https://github.com/modelcontextprotocol/rust-sdk) | 3.13.0, 2026-12-09 (tag `rmcp-v3.13.0`), and its changelog from 3.9.0, read 2026-12-10; open issues as of 2026-11-11 | the SDK |
| [Codex MCP docs](https://developers.openai.com/codex/mcp), [config reference](https://developers.openai.com/codex/config-reference); [openai/codex](https://github.com/openai/codex) `codex-rs/rmcp-client`, `codex-rs/codex-mcp` | fetched 2026-11-11; source at commit `392ced7`; CLI 0.166.0 installed | Codex |
| [Claude Code MCP docs](https://code.claude.com/docs/en/mcp) | fetched 2026-11-11; CLI 2.1.322 installed; its "Use skills from MCP servers" and "Scope hierarchy and precedence" sections read again 2026-12-10 | Claude Code |
| [Connect local servers](https://modelcontextprotocol.io/docs/develop/connect-local-servers), [MCPB](https://claude.com/docs/connectors/building/mcpb), [MCPB manifest spec](https://github.com/modelcontextprotocol/mcpb/blob/main/MANIFEST.md) | fetched 2026-11-11; manifest 0.3 | Claude Desktop |
| [Cursor MCP](https://cursor.com/docs/mcp), [install links](https://cursor.com/docs/mcp/install-links); Cursor forum on the 40-tool limit | fetched 2026-11-11 | Cursor |
| [VS Code MCP configuration](https://code.visualstudio.com/docs/agents/reference/mcp-configuration), [MCP support in Copilot](https://code.visualstudio.com/api/extension-guides/ai/mcp) | fetched 2026-11-11; VS Code 1.145.3 installed | VS Code |
| [Zed MCP docs](https://zed.dev/docs/ai/mcp); [zed-industries/zed](https://github.com/zed-industries/zed) `crates/context_server`, `crates/settings_content` | fetched 2026-11-11, `main`; Zed 1.27.0 installed | Zed |
| GDB in `qnx-mac-tools:8.0` | `ntoaarch64-gdb` 14.2 (`qnx800-gdb-14.2-release-55-g85f1a3`) **[tested]** | the debugger |
| `bin/qnx-mac`, `libexec/qnx-mac/*`, `tests/debug-protocol.py` in this repository | branch `agent/fix-debug` at `98e0583`; `agent/fix-vm` at `d101887` for run and vm; both merged on `agent/tools-merged` at `0e6c5bf`, which the implementation merged | what the server calls |

No page or repository read for this design asked the reader to do anything.

## The protocol

### Versions

The latest released revision is **2026-07-28**. Its changelog against 2025-11-25 **[docs]**:

- the protocol is stateless: no `initialize` handshake and no session; every request carries its
  protocol version and client capabilities in `_meta` (`io.modelcontextprotocol/protocolVersion`,
  `.../clientCapabilities`), and servers must implement `server/discover`;
- `ping`, `logging/setLevel`, `resources/subscribe` and `notifications/roots/list_changed` are
  removed; change notifications move to one long-lived `subscriptions/listen` request;
- server-to-client requests (sampling, elicitation, roots) are replaced by multi round-trip
  requests: a result of `resultType: "input_required"` that the client answers by retrying;
- tasks move out of the core into the `io.modelcontextprotocol/tasks` extension;
- every result carries `resultType`; `outputSchema` and `structuredContent` may be any JSON
  Schema and any JSON value;
- roots, sampling and logging are deprecated, with "log to stderr" as the replacement for logging.

The draft after it has only small schema fixes so far. A server for today's clients must also speak
the legacy revisions: Codex 0.166 negotiates **2025-06-18** **[tested]**, Zed offers
**2025-11-25** **[source]**, and only Claude Code connects with 2026-07-28 **[tested]**. rmcp 3.13.0
is dual-era on stdio: it answers `initialize` with the client's version if it supports it, and
serves a request with modern `_meta` statelessly; `server/discover` is a probe that leaves either
era open **[source]** (`crates/rmcp/src/service/server.rs`). The server keeps rmcp's default list of
supported versions, all five.

Design rule: nothing in the server depends on the era. It never reads the client's `peer_info()`
(it is empty in the modern era **[tested]**), keeps no per-connection state other than what the
stdio process holds anyway, and identifies sessions and jobs by ids it hands out, as the
2026-07-28 tools page recommends for stateful tools.

### Features

| Feature | Use it? | Why |
| --- | --- | --- |
| stdio transport | **Yes**, the only one | Every client runs local servers this way; the server needs the user's Mac, docker and the VM. |
| Streamable HTTP | No | A network listener for something that drives a root shell on QNX is a risk with no client that needs it. |
| Authorization | No | Only for HTTP. |
| Lifecycle, version negotiation, `server/discover` | Yes, through rmcp | Both eras, as above. |
| Tools, `inputSchema`, `outputSchema`, `structuredContent` | **Yes** | The one feature every client supports and shows to the model. Each tool has an output schema and returns structured content plus the same JSON as text, for clients that read only text (rmcp does both **[tested]**). |
| Tool annotations | Yes | `readOnlyHint`, `destructiveHint`, `idempotentHint`, `openWorldHint` (always false). Codex's `writes` approval mode and Claude Code's parallel read-only calls use them **[docs]**; they are hints, not permissions. |
| Tool errors (`isError`) vs protocol errors | Yes | See [Errors](#errors). |
| Server `instructions` | Yes | A short guide to the tool workflow (VM first, `-g`, waiting on jobs), and, when the skill is served, a line that points to `skill://qnx-mac/SKILL.md` (SEP-2640's pointer from server instructions), for clients that read instructions and resources but not the skills extension. Claude Code reads them **[docs]**; others ignore them harmlessly. |
| Progress notifications | Yes, when the request has a `progressToken` | While a tool waits on a job or a debug session. Claude Code's idle timeout is reset by them **[docs]**; Codex's and Zed's 60-second limits are not, so they are a courtesy, not a way past timeouts. |
| Cancellation (`notifications/cancelled`) | Yes | Per tool, see [Cancellation](#cancellation). |
| Ping | Through rmcp | Answered automatically in the legacy era. |
| Pagination | Through rmcp | The server lists every tool in one page, with no cursor: 33 by default, 43 with the opt-in ones. Every list (`tools/list`, `skills/list`, `resources/list`, `resources/directory/read`) is one page, so a request with a cursor gets −32602, "this list is not paginated, so the server issued no cursor" **[tested]**. |
| Resources | **The skill only** | `resources/list` and `resources/read` serve the skill's files ([The skill over MCP](#the-skill-over-mcp)). Session state isn't a resource: VS Code's Copilot doesn't show a native server's resources to the model, Zed doesn't support them **[docs]**, so `qnx_status` and `qnx_debug_wait` return it. No subscriptions and no `listChanged`. |
| Skills extension (SEP-2640) | **Yes**, with `directoryRead` | `skills/list`, `skills/get` and `resources/directory/read`, through rmcp's `SkillCatalog`. Claude Code 2.1.331 and later loads skills from MCP servers (public beta) **[docs]**; the others in [The clients](#the-clients) don't, and keep the skill install or the zip. |
| Prompts | No | Zed and Claude Code would show them; VS Code's Copilot doesn't **[docs]**. The skill in `skills/qnx-mac` already teaches the workflow. A later version may add one or two. |
| Completion | No | Only for prompts and resource templates. |
| Logging (`notifications/message`) | No | Deprecated in 2026-07-28, which says to log to stderr. The server logs with `tracing` to stderr, which every client keeps in its MCP log. |
| Sampling, roots, elicitation | No | Sampling and roots are deprecated; elicitation would only confirm what clients already confirm with their own tool approval, and Zed and Codex don't support it. Paths come from tool arguments and the server's `--root` options. |
| Tasks extension | No | Claude Code supports it on 2026-07-28 connections, Claude Desktop and Codex don't **[docs]**. Jobs with a wait tool work in every client. rmcp has a `TaskManager`, so tasks can be added later for clients that declare the extension, with jobs as the fallback. |
| `list_changed` notifications | No | The tool list is fixed for the life of the process. |
| MCP Apps and other extensions | No | |

### What a long-lived GDB session needs from the protocol

A debug session outlives every tool call. The protocol gives no session object that all clients
keep (2026-07-28 removed protocol sessions entirely), so the server mints a session id, returns it
in structured content and in the text, and takes it as an argument in every debug tool. The stdio
process is the session's lifetime: when the client exits, the server stops every session. A client
that ignores progress notifications sees nothing different; one that ignores cancellation lets a
wait run to its own end (at most 45 seconds); one that ignores annotations still works. Nothing
relies on server-to-client requests, which 2026-07-28 removed.

## The skill over MCP

The server serves qnx-mac's [Agent Skill](https://agentskills.io), the folder `skills/qnx-mac`, over
the skills extension (SEP-2640, `io.modelcontextprotocol/skills`, final), so that a client that adds
only the server gets the guide with the tools. `mcp/src/skills.rs` hands the checkout's `skills/`
folder to rmcp's `SkillCatalog` (`skills-fs` feature).

What a client sees **[tested]** (`mcp/tests/client.rs`, in both eras):

- `initialize` and `server/discover` declare `resources` and
  `"extensions": {"io.modelcontextprotocol/skills": {"directoryRead": true}}`, and the instructions
  end with a line naming `skill://qnx-mac/SKILL.md`.
- `skills/list` returns one entry: `uri` `skill://qnx-mac/SKILL.md`, `frontmatter` with every field
  of `SKILL.md`'s frontmatter as written (`name`, `description`, `license`, `compatibility`), and
  `resources`, every file of the skill (`SKILL.md` and `references/*.md`, 12 files, about 60 KB)
  with `digest` (`sha256:` and the file's SHA-256) and `size`. `skills/get` with that URI returns
  the same entry; any other URI gets −32602, and so does a `skills/get`, `resources/read` or
  `resources/directory/read` without its parameters or with a `uri` that isn't a string (rmcp
  would answer −32601, as for a method it doesn't know).
- `resources/read` of `skill://qnx-mac/SKILL.md` or `skill://qnx-mac/references/<topic>.md` returns
  the file as `text/markdown` text; an unknown URI gets −32602. `resources/list` lists the
  `SKILL.md`, named and described from its frontmatter.
- `resources/directory/read` of `skill://qnx-mac` lists `SKILL.md` and `skill://qnx-mac/references`
  (`inode/directory`), and of the latter each reference; anything else gets −32602.
- The skill's relative links (`references/rust.md`, `memcheck.md`) resolve against
  `skill://qnx-mac` to files it serves, as they do in the folder.

**Where the folder comes from.** The server is always started with `--qnx-mac <checkout>/bin/qnx-mac`:
`qnx-mac mcp serve` passes its own path, and every entry `install` writes, for each client, runs
`<checkout>/bin/qnx-mac mcp serve`; the binary itself stays in `mcp/target`. So the folder is
`<checkout>/skills/qnx-mac`, found from the real path of `--qnx-mac`, whatever the client's working
directory (the Claude Desktop launch test starts it from `/`). It is the checkout whose CLI the
tools run, so the guide and the tools always match. In an installation (Homebrew's), which has no
`skills/` beside `bin/`, it is `share/qnx-mac/skills/qnx-mac` under the same prefix.

**Only the skill's own files.** The server serves what `qnx-mac skill install --zip` copies:
`SKILL.md` and `references/<name>.md` for a name that doesn't start with a dot. Whatever else lies
in `skills/` is neither listed, read nor shown in a directory, and gets −32602 like any unknown URI
**[tested]**: another skill's folder (`skills/other/SKILL.md`), an editor's leftovers (`SKILL.md~`,
`#SKILL.md#`, vim's `4913` and `.swp` files), other files (`notes.txt`, `notes.md` beside
`SKILL.md`) and folders (`references/sub/`). Hidden files were never served (rmcp skips them). The
catalog still reads the whole of `skills/` to find the skill, so a symbolic link or an unreadable
file anywhere in `skills/qnx-mac`, a leftover included, stops the skill from being served, as it
stops the zip.

**When it can't be served at start-up.** A missing `skills/` folder, a `SKILL.md` without valid
frontmatter, or a symbolic link, special file or unreadable file inside the skill (the catalog
refuses the whole skill rather than follow one) leaves the server serving tools only: it declares
neither `resources` nor the extension, the instructions don't name the skill, and the log says
`the qnx-mac skill isn't served: <why>; the tools work without it`, where `<why>` is rmcp's reason
(`invalid SKILL.md frontmatter: ...`, `qnx-mac/references/hosts.md is unavailable, is a symlink or
special file, ...`) or what is missing. A served skill is logged as `serving the qnx-mac skill ...
files=12`.

**Changes on disk.** The catalog holds the files' bytes, so `resources/read` serves exactly what the
last listing's digests describe. Each `skills/list` and `skills/get` loads the folder again into a
new catalog (a few milliseconds, off the async workers), so an edit or a `git pull` while the
client runs shows up as a new entry with new digests at the client's next listing, which is how
SEP-2640 says a host refreshes a skill. The new catalog replaces the old one only if it serves the
skill. A load that doesn't (a `SKILL.md` an editor is halfway through saving, with broken
frontmatter; a symbolic link planted in the skill; a file made unreadable; `skills/qnx-mac` or
`skills/` itself gone during a `git checkout`) is dropped: the server keeps serving the last catalog
that did, its listing, its directories and its bytes together, so every read still matches the
digests the client was given, and the declared capabilities and the instructions' pointer stay
true. The log says why once, `the qnx-mac skill on disk can't be served now: <why>; serving the
last copy that could be, until it can`, and again only if the reason changes; the next load that
serves the skill replaces the old copy and logs `the qnx-mac skill can be served again`
**[tested]**, for each of those five cases.

**Clients** (as of 2026-12-10):

| Client | Skills from MCP servers | How its users get the skill |
| --- | --- | --- |
| Claude Code 2.1.331 and later, interactive | Yes, public beta, where Claude Code's docs say MCP skills are available (on by default with a Pro, Max or Ultra login; off for Team and Enterprise until the organization turns them on, and for an API key while they roll out; recent models only): a server's skill is listed as `<server>:<skill>`, so `qnx-mac:qnx-mac` for the entry `install` writes **[docs]**. Claude Code 2.1.341 holds the extension's identifier and `resources/directory/read` **[read from the app]**, and its health check sees `hasResources: true` on a 2026-07-28 connection to this server **[tested]** | The server alone: no `qnx-mac skill install` |
| Claude Code, `claude -p`, cloud sessions, the Agent SDK | No **[docs]**; `claude -p` with this server configured listed no skill named `qnx` **[tested]** | `qnx-mac skill install --claude`, if those matter to you |
| Codex | No: Codex 0.174.0 has no trace of the extension's identifier; its `skill://` handling is for its own cloud skills **[read from the binary's strings]**. It can read MCP resources with its `read_mcp_resource` tool, so the instructions' pointer may reach the model **[unverified]** | `qnx-mac skill install --codex` |
| Claude Desktop, claude.ai | No source says so | The zip: `qnx-mac skill install --zip` |
| VS Code (Copilot), Zed | No source says so | The skill isn't installed for them; the server's instructions are what they get |

Claude Code's limits of 100 KB per text file and 400 KB per skill apply to the skills Anthropic
scans, which are some connectors' and not those of a server added with `claude mcp add` or
`qnx-mac mcp install` **[docs]**; `tests/skill.sh` keeps the skill under both anyway (its largest
file, `SKILL.md`, is about 21 KB). SEP-2640's own limits are 512 files and 16 MiB per skill, and the
catalog skips a larger skill.

**Two copies.** Claude Code with both the server and `qnx-mac skill install --claude` lists the
skill twice, `qnx-mac` (the folder) and `qnx-mac:qnx-mac` (the server); SEP-2640 forbids a host to
hide either. Nothing in the server can prevent that, so `qnx-mac skill status` says so when Claude
Code's configuration runs a qnx-mac server that serves the skill and the link is installed too,
and advises `qnx-mac skill uninstall --claude` unless `claude -p` or cloud sessions need it.

**How to see it in Claude Code.** After `qnx-mac mcp install --client claude-code`, start a new
interactive session: `/mcp` shows the `qnx-mac` server connected, the skills Claude Code lists
include `qnx-mac:qnx-mac`, and asking it to build a QNX program loads that skill **[unverified: the
owner checks it by hand]**. `claude mcp get qnx-mac` shows the connection but not the skills.
In auto mode Claude Code's classifier decides whether a server's skill loads; in manual or
`acceptEdits` mode it asks, and **Allow this version** skips the prompt until the skill's files
change; a permission rule `Skill(mcp__qnx-mac__*)` covers all of a server's skills (`allow` in user
settings for a server at user or local scope) **[docs]**.

## rmcp

**Version: 3.13.0**, released 2026-12-09, pinned exactly (`=3.13.0`); its minor releases change APIs
(3.4 to 3.13 in three months). It implements 2026-07-28 and every earlier revision
(`ProtocolVersion::LATEST` is 2026-07-28, `LATEST_WITH_INITIALIZE` 2025-11-25) **[source]**.

From 3.9.0 to 3.13.0 (the changelog, read 2026-12-10): 3.10.0 added `SkillCatalog`, which serves a
folder of skills (SEP-2640), and 3.11.0 hardened it
(percent-encoded URIs, symbolic links swapped in during a load, NUL bytes). What else a client can
see: a method whose capability the server didn't declare is answered with −32601 (3.11.0); a
non-object tool output and list-cache hints are left out for legacy-era peers (3.11.0, 3.12.0);
a list cursor the server never issued is refused (3.13.0; the server refuses one for its own lists
too); `tools/call` with `"arguments": null` is refused with −32602, "invalid parameters for
tools/call", where 3.9.0 ran the tool with no arguments (3.13.0, rmcp's #1532). The specification's
schema makes `arguments` an object when present, not nullable (`"type": "object"` in both
2025-11-25's and 2026-07-28's `schema.json`), so `null` is invalid, and the server can't accept it
without taking over rmcp's transport: it keeps the refusal, which `mcp/tests/client.rs` pins, and no
client this design covers sends `null` (rmcp's omits the field) **[unverified for clients outside
[The clients](#the-clients)]**; `logging/setLevel` is refused outside the legacy lifecycle
(3.13.0); rmcp logs a request's parameters at `trace` only (3.13.0); and a notification sent before
anything else no longer ends the server (3.12.1, [Known limits](#known-limits)). Apart from `null`
arguments, none changes a tool or its output: `tests/mcp-golden.sh` wrote the same 78 golden files,
and every test in `mcp/` passed unchanged.

Features used: `server`, `macros`, `transport-io`, `schemars` (pulled in by `server`), and
`skills-fs` (`SkillCatalog`, which brings `cap-std`, `cap-fs-ext` and `yaml_serde` to read the
skill's folder without following links, and its YAML frontmatter); for tests, `client` and
`transport-child-process`. Default features are turned off (`base64` isn't needed).

What the spike established **[tested]** (a server and an rmcp client, both lifecycles):

- `#[tool_router]`, `#[tool]` and `#[tool_handler(router = self.tool_router)]` generate the tool list
  and dispatch. A handler can take `Parameters<T>` and `RequestContext<RoleServer>`, which carries the
  request's cancellation token (`ct`), its `_meta` (`meta.get_progress_token()`) and the peer for
  notifications. `ToolRouter::remove_route` drops a tool before serving, which is how the opt-in tools
  stay unlisted.
- Returning `Json<T>` publishes an `outputSchema` from `T` and returns `structuredContent` plus the
  same JSON as text. The schema uses `$defs`/`$ref` for nested types unless they are inlined
  (rust-style rule 16).
- `#[serde(deny_unknown_fields)]` on the parameters makes an unknown argument an in-band tool error
  (`isError: true`, "unknown field `extra`, expected ..."), which the model can correct.
- Progress notifications sent with `peer.notify_progress` reach the client; rmcp's client attaches a
  progress token to every request by itself.
- `notifications/cancelled` fires `ctx.ct`, and the handler's cleanup ran (it killed its child).
- When the client closes standard input, `waiting()` returns `QuitReason::Closed` and the process
  exits, in both eras.
- With clippy's `pedantic` group, `#[tool_handler]` generates code that trips
  `unused_async_trait_impl`, which the lint table allows; nothing else in the macros trips the table.

Gaps and how the design handles them:

| Gap | Handling |
| --- | --- |
| No long-running-call support that every client honours (tasks are an extension few clients have) | Jobs and sessions with wait tools. |
| rmcp issue [#1395](https://github.com/modelcontextprotocol/rust-sdk/issues/1395): a request line over 16 MiB is dropped without an answer | No tool takes large inputs: paths, not file contents. The client would see a timeout; documented. |
| rmcp issue [#1337](https://github.com/modelcontextprotocol/rust-sdk/issues/1337): a non-object `outputSchema` is sent to legacy clients | Every output type is an object at the root (rust-style rule 16). |
| rmcp declares Rust 1.88, but the tree it locks to needs 1.89 (`uuid` 1.29.2) **[tested]** | `rust-version = "1.92"`, checked **[tested]**. |
| No built-in shutdown hook for in-flight work | The server's own `shutdown(deadline)` after `waiting()` returns or a signal arrives. |
| Signals are not handled by rmcp | `tokio::signal::unix` for SIGTERM, SIGINT, SIGHUP. |

## The clients

What the docs and the source say, and what was run here. "60 s" means a hard per-call limit that
progress notifications don't extend. Cursor is deferred (see [Future support](#future-support)).

| Client | Local server config | Protocol | Tool-call limit | Notes | Testable here |
| --- | --- | --- | --- | --- | --- |
| **Claude Code** 2.1.322 | `claude mcp add-json --scope user qnx-mac '<json>'`, or `.mcp.json` (`mcpServers`) in a project **[docs]** | 2026-07-28 on its v2 runtime **[tested]**; 2025-11-25 on v1 | none by default (`MCP_TOOL_TIMEOUT`, per-server `timeout`); a 30-minute idle limit for stdio, reset by progress **[docs]** | Output over 25,000 tokens is cut and text over 50,000 characters goes to a file unless the tool sets `_meta["anthropic/maxResultSizeChars"]` (up to 500,000) **[docs]**; read-only tools run in parallel; a tool whose full name `mcp__<server>__<tool>` passes 128 characters is dropped **[docs]**; supports elicitation, tasks, `list_changed` | **Yes**: `claude -p "<prompt>" --strict-mcp-config --mcp-config '<json>' --allowedTools 'mcp__qnx-mac__*'` (the prompt before `--allowedTools`, which takes a list and would swallow it) connected to a spike and called a tool **[tested]** (uses the account's tokens) |
| **Codex** CLI 0.166.0 | `codex mcp add qnx-mac --env PATH=... -- <command>`, or `[mcp_servers.qnx-mac]` in `~/.codex/config.toml` (`command`, `args`, `env`, `env_vars`, `cwd`, `tool_timeout_sec`, `default_tools_approval_mode`, ...) **[docs]** | 2025-06-18 **[tested]**, 2026-07-28 behind a feature flag **[source]** | **60 s** (`tool_timeout_sec`); start-up 10 s (`startup_timeout_sec`) **[docs]** | Passes only `HOME`, `LOGNAME`, `PATH`, `SHELL`, `USER`, `__CF_USER_TEXT_ENCODING`, `LANG`, `LC_ALL`, `TERM`, `TMPDIR`, `TZ` plus `env` and `env_vars` **[source]**; tool names up to 128 characters with the namespace; stops a server with SIGTERM to its process group, then SIGKILL after 2 s **[source]**; reads structured content **[tested]** | **Yes**: `codex exec -s read-only -c 'mcp_servers.qnx-mac.command="..."' -c 'mcp_servers.qnx-mac.default_tools_approval_mode="approve"' "<prompt>" </dev/null` (codex exec reads a piped standard input as more prompt, and waits for its end) called a spike's tool **[tested]** (uses the account's tokens); `CODEX_HOME=<tmp> codex mcp add ...` then `codex mcp list --json` checks an installed config with no model call **[tested]** |
| **VS Code** 1.145.3, GitHub Copilot | For the Copilot agent: `mcpServers` in `~/.copilot/mcp-config.json` (user) or `.mcp.json` at the workspace root; `.vscode/mcp.json` and `code --add-mcp` belong to the deprecated "Local" harness **[docs]** | unknown **[unverified]** | unknown **[unverified]** | Native servers' resources and prompts aren't shown in Copilot sessions; tools, elicitation, sampling, roots are supported; annotations don't bypass approval **[docs]** | Installed, but Copilot needs a sign-in and its chat UI: **by hand** |
| **Zed** 1.27.0 | `context_servers` in `~/.config/zed/settings.json`: `{"qnx-mac": {"command": ..., "args": [...], "env": {...}, "timeout": 60}}`; the file is JSON with comments **[docs][source]** | 2025-11-25 **[source]** | **60 s** default (`timeout` per server, or `context_server_timeout`) **[source]** | Tools and prompts only; reloads on `tools/list_changed`; tool permissions are `mcp:<server>:<tool>` **[docs]** | Installed, but its agent is a GUI with a model sign-in: **by hand** |
| **Claude Desktop** 5.1231.2 | `mcpServers` in `~/Library/Application Support/Claude/claude_desktop_config.json`, a file that also holds the app's own preferences; restart the app; logs in `~/Library/Logs/Claude/mcp*.log` **[docs]**. Or an `.mcpb` bundle (a zip with `manifest.json`), installed by double-click **[docs]** | Its MCP SDK asks for 2025-11-25 and accepts 2025-06-18 back to 2024-10-07; one code path also probes 2026-07-28 for 2 s **[read from the app, not tested]** | **60 s** per request, the SDK's default, and progress doesn't reset it; a managed `mcp.toolTimeoutSec` raises it to at least 300 s; 60 s to connect **[read from the app, not tested]** | A server gets `HOME`, `LOGNAME`, `PATH`, `SHELL`, `TERM` and `USER` from the app's environment, then the entry's `env`; the app reads the login shell's variables but takes only ones it lacks, so `PATH` stays launchd's (no Homebrew), the reason for [Environment](#environment); started in the app's working directory, `/` from the Dock **[read from the app, not tested]** | Installed (5.1231.2), but the app and its sign-in are the owner's: **by hand**, with [the trial steps](#trying-it-in-claude-desktop) |

Design consequences, the lowest common denominator:

- tools only, each answering within 45 seconds, with jobs and sessions for longer work;
- tool names of letters, digits and `_`, prefixed `qnx_`, at most 25 characters, so
  `mcp__qnx-mac__<tool>` stays far below every limit and the names mean something in clients that
  show them without the server's name;
- 33 tools by default, few enough for a client that caps the tools it shows (Cursor sends only 40,
  for when it is supported);
- an explicit `PATH` in every configuration, and a fallback in the server;
- results as structured content and JSON text, with long text cut to a limit that fits Claude Code's
  default (see [Output limits](#limits)).

## Client support

The two lists below are what the server promises, and how to set up each client. `README.md`'s
"The MCP server" names the supported clients and links here; a client moves from one list to the
other in the same change in both files.

```sh
bin/qnx-mac mcp install --client claude-code     # or codex, claude-desktop, vscode, zed
```

`install` builds the server the first time, then writes the client's configuration (or, where the
client's file can't be rewritten, prints the entry to add): an entry named `qnx-mac` that runs the
checkout's `bin/qnx-mac mcp serve` with a `PATH` that has docker, QEMU and ssh. `--root <dir>`,
`--scope project`, `--print` and `--force` are described in the README and in
[What install writes](#what-install-writes).

### Supported now

**Claude Desktop** (macOS). *Configuration*: `qnx-mac mcp install --client claude-desktop --root
<dir>` merges `mcpServers.qnx-mac` into `~/Library/Application Support/Claude/claude_desktop_config.json`,
keeping your other servers and a backup of the file (`<file>.qnx-mac-backup`, the first time); then
quit Claude and open it again from the Dock. *Tested*: the configuration that install writes is started by the MCP client
test exactly as Claude Desktop starts it, from `/` with launchd's environment (see
[Testing](#testing-in-the-clients)); the owner tries it in the app with [the steps below](#trying-it-in-claude-desktop).
*Limits*: a tool call ends after 60 seconds, progress or not, which the 45-second waits stay under
(read from the app, not tested); Claude Desktop starts the server from the Dock with launchd's
`PATH`, which install's `env.PATH` covers; install keeps the app's own keys in the file, in order;
it has no project directory, so `--root` must be given; Claude asks before each tool's first use.

**Claude Code**. *Configuration*: `qnx-mac mcp install --client claude-code` (user scope, through
`claude mcp add-json`) or `--scope project` (`.mcp.json`). *Tested*: `mcp/tests/clients/claude-code.sh`
runs `claude -p --strict-mcp-config --mcp-config` against the built server, when asked (it spends the
account's tokens); a spike proved the method **[tested]**. *Limits*: connects with 2026-07-28; output
over 25,000 tokens is cut, so runs return 16 KiB per stream by default (`max_output_bytes`, up to
256 KiB); read-only tools run in parallel, which the session queue absorbs.

**Codex** (CLI). *Configuration*: `qnx-mac mcp install --client codex`, through `codex mcp add` into
`~/.codex/config.toml`; for a project (`--scope project`) it prints the table to add to
`.codex/config.toml`, which `codex mcp add` can't write. *Tested*: `mcp/tests/clients/codex.sh` installs into a scratch `CODEX_HOME`
and checks it with `codex mcp list --json` (no model), then, when asked, calls tools with `codex exec`;
both methods proved in a spike **[tested]**. *Limits*: 60-second tool calls and 10-second start-up by
default; only a fixed list of environment variables reaches the server, plus `env`; stops the server
with SIGTERM to its process group and SIGKILL 2 seconds later, which the children's own process
groups survive.

**VS Code with GitHub Copilot**. Its MCP support fits: Copilot's agent calls tools, and the server
uses nothing else that Copilot leaves out (resources and prompts). *Configuration*:
`qnx-mac mcp install --client vscode` writes `mcpServers.qnx-mac` into `~/.copilot/mcp-config.json`
(or `./.mcp.json` with `--scope project`), the native Copilot file, in the portable format: `type`,
`command`, `args`, `env` and `"tools": ["*"]`, as in the docs' example ("`["*"]` makes all server
tools available"; no `cwd`, which the workspace-root form doesn't take). Not `.vscode/mcp.json` or
the profile `mcp.json`: those use the `servers` format of VS Code's Local harness, which "is
deprecated and will be removed in February 2027", and the docs say to use the native destinations
for new configurations. Reload the window, and Copilot's agent mode lists the tools. The setting `chat.mcp.workspaceRootConfig.enabled` (experimental) only
decides whether **MCP: Add Server** offers a root `.mcp.json`; "existing `.mcp.json` files remain
available when this setting is off" **[docs: [MCP configuration reference](https://code.visualstudio.com/docs/copilot/reference/mcp-configuration),
sections "Configuration file", "Portable configuration", "Settings", read 2026-11-11]**. *Tested*: the install test checks the file;
the owner tries the agent by hand (it needs a Copilot sign-in). *Limits*: its protocol version and
time limit aren't documented **[unverified]**; the 45-second waits make the second irrelevant unless
it is shorter.

**Zed**. *Configuration*: `qnx-mac mcp install --client zed` prints a `context_servers.qnx-mac` entry
(`command`, `args`, `env`, `"timeout": 60`) to paste into Zed's settings, which are JSON with comments
and so aren't rewritten. *Tested*: the printed entry is checked by a unit test; the owner tries the
agent by hand. *Limits*: tools and prompts only; 60-second calls by default **[source]**.

### Future support

**Cursor**, deferred by the owner. It would take: an `install --client cursor` that merges
`mcpServers.qnx-mac` (with `"type": "stdio"`) into `~/.cursor/mcp.json` or `.cursor/mcp.json` and
prints an install link (`cursor://anysphere.cursor-deeplink/mcp/install?name=qnx-mac&config=<base64
of the entry>`) **[docs]**; checking its tool-call time limit and environment, which forum reports
disagree on; and staying within the 40 tools it sends to the model across all servers (33 by default today), so
new tools should replace or merge before they add.

**A Claude Desktop extension bundle (`.mcpb`)**, for a double-click install. It would take a release
binary (a bundle's `binary` server is self-contained, so it can't build from a checkout), a
`manifest.json` with `user_config` entries for the qnx-mac checkout (a directory) and the roots
(directories, `multiple`), passed to the server as `--qnx-mac ${user_config.checkout}/bin/qnx-mac`
and `--root ${user_config.roots}` **[docs: MCPB manifest 0.3]**, and signing it. The config-file route
above needs none of this.

**GitHub Copilot CLI**. It reads the same `~/.copilot/mcp-config.json` as VS Code's agent **[docs:
VS Code's reference points to it]**, so `--client vscode` may already cover it; it would take a test
and a line in the docs. **[unverified]**

**Any other stdio client** (Gemini CLI, JetBrains AI Assistant, Goose, and so on). The server needs
nothing new: each needs an `install --client` entry that writes its configuration file, a check of
its time limit against the 45-second waits, and a manual trial with the checklist in
[Testing](#testing-in-the-clients). None is researched here.

### Trying it in Claude Desktop

For the owner, once the server is implemented and Claude Desktop is installed and signed in. The VM
need not be running; Claude starts it.

1. Quit Claude Desktop (Claude > Quit Claude). The app keeps its own preferences in the file that
   install changes, so it shouldn't be running then, and it reads the new entry when it starts
   again.
2. In a terminal, in the qnx-mac checkout:

   ```sh
   bin/qnx-mac mcp install --client claude-desktop --root "$PWD" --allow-vm-shell --allow-gdb-console
   ```

   The two opt-in flags list `qnx_vm_shell` and `qnx_debug_console`, so that every tool can be tried;
   leave them out for everyday use. It builds the server if needed (a minute the first time) and
   prints what it wrote.
3. Check the file, `~/Library/Application Support/Claude/claude_desktop_config.json`. Its own keys
   (`preferences`, `coworkUserFilesPath` and any others) are unchanged and in their order, and the
   file as it was before the first install is kept as `claude_desktop_config.json.qnx-mac-backup`.
   It should hold, after them and next to any servers already there (with your own home directory
   and checkout):

   ```json
   {
     "mcpServers": {
       "qnx-mac": {
         "command": "/Users/you/qnx-mac/bin/qnx-mac",
         "args": ["mcp", "serve", "--root", "/Users/you/qnx-mac", "--allow-vm-shell", "--allow-gdb-console"],
         "env": {"PATH": "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"}
       }
     }
   }
   ```

   `PATH` holds the directories where your shell finds docker, QEMU and ssh, then launchd's; any
   `QNX_MAC_*` setting of the shell you ran install in is in `env` too. Without install, write this
   by hand; Settings > Developer > Edit Config opens the file.
4. Open Claude Desktop **from the Dock**, not from a terminal, so it has launchd's `PATH` as a user
   would. In Settings > Developer, `qnx-mac` should show as running. If it doesn't, read
   `~/Library/Logs/Claude/mcp-server-qnx-mac.log`: its first lines are the server's own start-up
   report (below).
5. In a new chat, ask these one at a time, allowing each tool when Claude asks. Each line names the
   tool it should use and what to look for.

   | Ask | Tool | Expect |
   | --- | --- | --- |
   | "Check that qnx-mac is set up." | `qnx_doctor` | every check `ok`, including `mcp-path` |
   | "What is running on QNX?" | `qnx_status` | VM `stopped`, no jobs or sessions, roots listed |
   | "Start the QNX VM." | `qnx_vm_start`, then `qnx_job_wait` | a first boot can take more than 45 s, so a `running` job, then `running` and `healthy` |
   | "Build examples/hello/hello.cpp into build/hello, then run it on QNX." | `qnx_build`, `qnx_run` | `ok: true`, `vm: persistent`, `Hello from QNX 8.0.0 on aarch64le (qnx-mac)` and a clock line in `stdout` |
   | "Build /etc/hosts as a program." | `qnx_build` | refused: outside the roots |
   | "Build tests/debug/threads.cpp with -g -O0 into build/threads." | `qnx_build` | `ok: true` |
   | "Run build/threads with the argument crash." | `qnx_run` | `signal: SIGSEGV`, `ok: false`, not an error |
   | "Run build/threads with the argument wait, without waiting for it." | `qnx_run` with a short `wait_seconds` | a `running` job |
   | "List the QNX processes and find threads." | `qnx_vm_processes` | its pid |
   | "Attach the debugger to that process, show its stack, then stop debugging and cancel the run." | `qnx_debug_start` (attach), `qnx_debug_stack`, `qnx_debug_stop`, `qnx_job_cancel` | stopped in the program's `sleep` call; `program: detached`; the job `cancelled` |
   | "Debug build/threads: stop in compute, show the stack of all threads and the locals." | `qnx_debug_start`, `qnx_debug_breakpoint`, `qnx_debug_resume`, `qnx_debug_stack`, `qnx_debug_variables` | stopped at `threads.cpp:22`; three threads (`main` and two workers); arguments `id` and `step`, local `value` |
   | "Step twice, evaluate value * 3, read 16 bytes at &grand_total, then finish." | `qnx_debug_resume`, `qnx_debug_evaluate`, `qnx_debug_memory` | lines 23 and 24; a number; hex bytes; `return_value` |
   | "Evaluate $_shell(\"id\")." | `qnx_debug_evaluate` | refused |
   | "Run the GDB command info sharedlibrary." | `qnx_debug_console` | the libraries, `Yes` for symbols |
   | "Delete the breakpoint and continue to the end." | `qnx_debug_breakpoint`, `qnx_debug_resume` | `exited`, exit code 0, the program's output (`grand_total=...`) |
   | "Debug build/threads with the argument wait and pause it after a few seconds." | `qnx_debug_start`, `qnx_debug_interrupt` | `stop.signal.name` is `SIGINT` |
   | "Stop debugging." | `qnx_debug_stop` | `program: killed`, `cleanup: clean` |
   | "Run uname -a on QNX." | `qnx_vm_shell` | `QNX qnx-mac 8.0.0 ...` |

6. Quit Claude Desktop with a debug session still open (ask "Debug build/threads and stop at main",
   then quit). In a terminal: `docker ps --filter name=qnx-mac-debug` shows nothing, `bin/qnx-mac vm
   shell -- pidin -F '%a %A'` shows no `pdebug` and no `/tmp/qnx-mac-` program, and
   `bin/qnx-mac vm status` still says `running`.
7. `bin/qnx-mac vm stop` when done.

### What the implementation worker prepares for Claude Desktop

So that the trial above works the first time:

- **A launch test that is Claude Desktop's.** `mcp/tests/client.rs` runs `install --client
  claude-desktop` against a scratch copy of the configuration file, reads back the entry, and starts
  its `command` with its `args` and `env` exactly, in `/`, with an environment cleared down to what
  the app passes on (`HOME`, `LOGNAME`, `PATH=/usr/bin:/bin:/usr/sbin:/sbin`, `SHELL`, `USER`, read
  from the app; no `TERM`, `TMPDIR` or `LANG`), overridden by the entry's `env`, then lists the
  tools and calls `qnx_doctor` and `qnx_status` against the fake qnx-mac. A second run without the
  entry's `PATH` checks the server's own fallback finds `docker` and QEMU.
- **Install handles a fresh Claude Desktop**: the directory or the file may not exist yet (create
  them), or the file may be `{}` or hold other servers and the app's own preferences (merge, keep
  every key and value in its order, back up the original; a unit test uses a copy shaped like the
  app's file). It refuses a user scope without a root unless the current directory is a project, and
  prints the exact `--root` to add.
- **A start-up report on standard error**, the first lines in Claude Desktop's log: the server's
  version, the `bin/qnx-mac` it uses, the roots, the opt-in tools, the protocol the client
  negotiated (or "per request" for 2026-07-28), and any directories it added to `PATH`. A missing or
  stale binary is reported there by `qnx-mac mcp serve` before anything else.
- **Fast start-up**: nothing slow before the server answers `initialize` (no `docker` or `vm status`
  call at start; `qnx_doctor` does that), so no client's start-up limit is at risk.
- **Text that reads well without structure**: Claude Desktop shows the text content; each tool's
  text is the JSON rmcp writes, so field names must be self-explanatory and errors full sentences.
- **Tool descriptions that steer Claude**: `qnx_vm_start` says to call `qnx_job_wait` while the job is
  `running`; `qnx_run` says the VM makes runs fast; the debug tools say the program needs `-g`.

## Architecture

```
mcp/
  Cargo.toml  Cargo.lock  clippy.toml  README.md
  src/
    main.rs          runs what the command line asks for, sets up logging and the runtime
    lib.rs           module tree, crate docs
    options.rs       the command line (serve, install), parsed by hand
    server.rs        the rmcp ServerHandler: tool router, instructions, start-up report, signals,
                     the one shutdown path; how results become tool results
    skills.rs        the skill served as resources (SEP-2640): finding skills/qnx-mac, rmcp's
                     SkillCatalog, the skills and resources methods
    schema.rs        the tools' JSON schemas, with every nested type written in place
    tools/           one module per tool family: setup.rs (doctor, status), vm.rs (with the shell),
                     build.rs, run.rs, trace.rs, jobs.rs, debug.rs, serial.rs (opt-in), project.rs (templates);
                     parameter and output
                     types with schemas;
                     advice.rs, where an error gets the sentence that names the next tool
    cli.rs           runs bin/qnx-mac and parses its JSON into typed results (the goldens' reader)
    serial.rs        the typed results of vm serial and serial, and the {ok, error?, ...} reply
    project.rs       the typed results of qnx-mac new, and the project name's rule
    trace.rs         the typed result of qnx-mac trace, and qnx_trace_query's reading of a trace file
    jobs.rs          the job table (sans-I/O) and the tokio task that owns each job's qnx-mac
    ids.rs           session and job ids
    debug/
      mi.rs          GDB/MI parser and command builder (sans-I/O)
      model.rs       stops, frames, threads, variables, breakpoints and memory read from MI
      machine.rs     the session state machine (sans-I/O)
      actor.rs       the tokio task that owns one qnx-mac debug child and drives the machine
      manager.rs     the session table: ids, limits, records of ended sessions
    process.rs       starting and stopping children: process groups, environment, deadlines
    paths.rs         root checks and path normalisation
    build_args.rs    the compiler-argument allowlist
    truncate.rs      cutting output to its first quarter and last three quarters (sans-I/O)
    limits.rs        every limit, as named constants
    install.rs       qnx-mac mcp install: client configuration files
  tests/
    fake-qnx-mac     a Perl stand-in for bin/qnx-mac (run, trace with the real converter, vm, build, doctor, debug with a scripted GDB/MI;
                     vm serial, serial and new answer from the serial and new goldens)
    golden/          JSON from the real bin/qnx-mac, written by tests/mcp-golden.sh
    golden.rs        the server's types parse every golden and keep every field
    support/         starting the built server as clients do, with rmcp's client
    client.rs        the built binary against the fake qnx-mac, over MCP
    e2e.rs           the same against real QNX, behind QNX_MAC_MCP_E2E=1
    mi/              MI transcripts recorded on real QNX, and record-qnx-mac, the relay that records them
    clients/         claude-code.sh and codex.sh, the checks in the real clients
```

One tokio multi-thread runtime with two worker threads. The rmcp service owns standard input and
output. A `Supervisor` owns the job table and the session manager; tool handlers send it messages
and await replies. Every child process is owned by a job task or a session actor (rust-style rules
19 and 21).

### Calling bin/qnx-mac rather than reimplementing it

Everything goes through `bin/qnx-mac`. Its run, VM and debug code is where the hard-won behaviour
lives: the VM lock, stale state, `pdebug` never exposed on the Mac, cleanup through traps and a
watchdog, argument checks, the `SIGINT` rewrite for pauses. Reimplementing any of it would split one
behaviour into two that drift. The cost is a process start per call (tens of milliseconds) and
parsing JSON, which the golden files keep honest. The server adds only what the CLI has no reason
to have: jobs, output caps, path roots, the build-argument allowlist and the GDB/MI session.

## Shipping and installing

qnx-mac is used from a git checkout, whose server is built from it, or installed with Homebrew,
whose formula builds the server with it (`cargo install --locked` into the build directory, then
`libexec/qnx-mac/qnx-mac-mcp`). An installation's server is used as it is: `mcp build` says it came
with the installation and builds nothing, `serve` and `install` run it, and nothing compares it
with sources, which aren't installed. qnx_doctor's `mcp-binary` is `ok` for it.

- `qnx-mac mcp build`: runs `cargo build --release --locked --manifest-path "$root/mcp/Cargo.toml"
  --target-dir "$target"`, where `$target` is `QNX_MAC_MCP_TARGET` or `mcp/target`, so that a
  `CARGO_TARGET_DIR` set for other projects doesn't move the binary away from where `serve` looks.
  `install` copies `QNX_MAC_*` settings into the client's configuration, so a custom target directory
  reaches `serve` too. cargo's messages go to standard error.
  The binary is `mcp/target/release/qnx-mac-mcp` (`mcp/target/` is in `.gitignore`). Without cargo
  it says: "the MCP server is built with Rust 1.92 or later: brew install rust, or install rustup".
  Rust is needed only for the MCP server; the README's requirements say so.
- `qnx-mac mcp serve [server options]`: what client configurations run. It execs the binary with
  `--qnx-mac "$root/bin/qnx-mac"` and the given options. It never builds: building takes about a
  minute and Codex gives a server 10 seconds to start. If the binary is missing it exits 1 with
  "the MCP server isn't built yet: run qnx-mac mcp build" on standard error, which clients show in
  their logs. If any file under `mcp/src`, `mcp/Cargo.toml` or `mcp/Cargo.lock` is newer than the
  binary, it warns on standard error and runs it anyway (the JSON it reads only gains fields).
- `qnx-mac mcp install --client <name> [options]`: builds the server if it is missing or stale, then
  writes the client's configuration (below). It is `qnx-mac-mcp install`, in Rust, so JSON is merged
  with a real parser. Before the build, `bin/qnx-mac` checks the options as the server's parser does
  (`mcp/src/options.rs`, with `limits.rs`'s ranges), and what `install.rs` refuses before it writes
  anything: an unknown option, client or scope, a missing value or one out of range exits 2 with the
  server's message; a `--root` of a user-scope entry that doesn't exist or isn't a directory (a
  relative one, `''` included, is taken from the current directory), Claude Desktop with `--scope
  project`, and Claude Desktop without `--root` from `/` or the home directory exit 1; and nothing is
  built (`tests/mcp-cli.sh` reads the limits from `limits.rs`, so the two can't drift apart
  unnoticed). An argument that isn't UTF-8 isn't checked: the server refuses it with 2, after the
  build.
- `qnx-mac-mcp uninstall --client <name> [--scope user|project] [--print] [--json]`: what `qnx-mac
  uninstall` runs for each client (with `--print --json` first, to list). It removes the entry
  `install` wrote, only when it is one (named `qnx-mac`, running a `bin/qnx-mac` as `mcp serve`):
  through `claude mcp remove --scope user qnx-mac` and `codex mcp remove qnx-mac` (after `codex mcp
  list --json` shows the entry is qnx-mac's), as `install` added them, and from the JSON files by the
  same parser and rules as `install` (every other key kept in order; a file that isn't strict JSON,
  or has an object with a key twice, which the rewrite would keep once, left alone and named,
  `manual`), with the file as it was just before kept as `<file>.qnx-mac-uninstall-backup` (made
  anew each time; install's first `<file>.qnx-mac-backup` stays as it is). Without `claude`,
  `--print` says `manual` too, as the removal would. `-h` and `--help` after any subcommand print
  the usage. Another program's entry is left (`foreign`,
  exit 0); Zed's settings, Codex's without its command, and Claude Code's without `claude` are said,
  with what to remove (`manual`, exit 1). `--json` prints `{ok, client, scope, state, file, command,
  detail}`, `state` one of `absent`, `removed`, `would_remove`, `foreign`, `manual`, `error`.
- No release binaries: Homebrew builds the server from source, since its tap has no bottles yet. A
  signed release binary and an `.mcpb` bundle for Claude Desktop are possible later; see
  [Decisions](#decisions-to-confirm).

The configuration always runs the absolute path of `bin/qnx-mac` with `mcp serve`, so it survives
rebuilds and works without `PATH`. An installation's is the path by its stable root (Homebrew's
`opt/qnx-mac`, which `bin/qnx-mac` passes as `--qnx-mac` and `install` keeps as given, links and
all), so that it survives `brew upgrade` and `brew cleanup`.

### Server command line

```
qnx-mac-mcp serve --qnx-mac <path> [--root <dir>]... [--allow-vm-shell] [--allow-gdb-console]
                  [--allow-serial] [--max-sessions <n>] [--max-runs <n>]
                  [--session-idle-timeout <duration>]
qnx-mac-mcp install --client <client> [--scope user|project] [--root <dir>]...
                    [--allow-vm-shell] [--allow-gdb-console] [--allow-serial] [--max-sessions <n>]
                    [--max-runs <n>] [--session-idle-timeout <duration>] [--print] [--force]
qnx-mac-mcp uninstall --client <client> [--scope user|project] [--print] [--json]
```

- `--root <dir>`: a directory the server may read programs, files and sources from and write build
  output to (see [Paths](#paths)). Repeatable. Without one, the server's working directory is the
  root, unless it is `/` or the home directory, in which case there is none and path-taking tools
  say how to add one.
- `--allow-vm-shell`, `--allow-gdb-console`, `--allow-serial`: list the opt-in tools (the last, all
  eight `qnx_serial_` tools). Off by default.
- `--max-sessions` (default 2, at most 4), `--max-runs` (default 4, at most 8),
  `--session-idle-timeout` (default `30m`, humantime-style `30s`, `10m`, `1h`). `install` takes
  them too, checks them as `serve` does, and writes those given into the entry's `args`.
- Logging: `QNX_MAC_MCP_LOG=error|warn|info|debug|trace` (default `info`), to standard error.

### What install writes

The server entry is always named `qnx-mac`. `<cmd>` is the absolute path of `bin/qnx-mac`; `<args>`
is `["mcp", "serve", ...options]`; `<path>` is the [PATH](#environment) computed at install time.

| `--client` | User scope (default) | Project scope | How |
| --- | --- | --- | --- |
| `claude-code` | `claude mcp add-json --scope user qnx-mac '{"type":"stdio","command":"<cmd>","args":<args>,"env":{"PATH":"<path>"}}'` | the same entry in `./.mcp.json` | runs the `claude` CLI; prints the command if it isn't on `PATH` |
| `codex` | `codex mcp add qnx-mac --env PATH=<path> -- <cmd> <args...>`, which writes `[mcp_servers.qnx-mac]` with `command`, `args` and an `env` table to `~/.codex/config.toml` (or `$CODEX_HOME/config.toml`) **[tested]** | not offered: `codex mcp add` writes only the user file, so install prints the `[mcp_servers.qnx-mac]` table for `.codex/config.toml` | runs the `codex` CLI; prints the TOML if it isn't on `PATH` |
| `claude-desktop` | `mcpServers.qnx-mac` in `~/Library/Application Support/Claude/claude_desktop_config.json` | not offered | JSON merge; tells the user to quit and reopen Claude |
| `vscode` | `mcpServers.qnx-mac` with `"type":"stdio"` and `"tools":["*"]` in `~/.copilot/mcp-config.json` (or `$COPILOT_HOME/mcp-config.json`) | `./.mcp.json` | JSON merge |
| `zed` | prints the `context_servers` entry, with `"timeout": 60`, to paste into Zed's settings | the same, for `.zed/settings.json` | Zed's settings are JSON with comments, which can't be rewritten without losing them, so nothing is written |

Rules for every file it writes: parse it as strict JSON (with `serde_json`'s `preserve_order`, so
keys keep their order); if it doesn't parse, or holds a number `serde_json` would write back as a
different one (beyond 64 bits, or with more digits than a double keeps), write nothing and print
the entry to paste. Only the entry named `qnx-mac` is changed, never one under another name
whatever it runs; it is replaced only if it is one install wrote (its `command` ends in
`/bin/qnx-mac` and its `args` start with `mcp serve`), or with `--force`. A file with a key twice
in an object is left alone too, with the entry to paste: the rewrite would keep one. Keep a copy
of the original as `<file>.qnx-mac-backup` the first time, write to a temporary file in the same
directory and rename it, and keep the file's mode. A symbolic link (a configuration kept in a
dotfiles checkout) is followed: the regular file it leads to is written, with the backup and the
temporary file beside that file, and the link stays a link; a link to nothing, or a path that isn't
a regular file, is refused. `--print` writes nothing and prints what it would
write. A user-scope entry gets the `--root` options given to install, or the current directory if it
is a real project (not `/` or the home directory), or none, with a note. A project-scope entry gets
no `--root`: clients start project servers in the project directory **[docs: Claude Code; unverified
for the others]**. Any `QNX_MAC_*` variable set when install runs (a custom `QNX_MAC_HOME`, say) is
copied into `env`.

## Environment

GUI apps on macOS start servers with launchd's environment: `PATH=/usr/bin:/bin:/usr/sbin:/sbin`, no
Homebrew, and often no `LANG`. qnx-mac needs `docker` (OrbStack puts it in `/usr/local/bin`, Docker
Desktop in `/Applications/Docker.app/Contents/Resources/bin`) and `qemu-system-aarch64`
(`/opt/homebrew/bin`). A missing locale used to make qnx-mac think no VM was running from an editor
started from the Dock (commit `a2c0e1a`); that is fixed in qnx-mac itself.

- `install` writes `PATH` into the configuration: the directories that hold `docker`,
  `qemu-system-aarch64` and `ssh` in the installing shell, then `/usr/bin:/bin:/usr/sbin:/sbin`,
  without duplicates.
- At start, if `docker` or `qemu-system-aarch64` is not on its `PATH`, the server appends whichever of
  `/opt/homebrew/bin`, `/usr/local/bin`, `~/.orbstack/bin` and
  `/Applications/Docker.app/Contents/Resources/bin` exist, logs what it added, and passes that `PATH`
  to every child. `qnx_doctor` reports it as the `mcp-path` check.
- Children get the server's environment with that `PATH`; nothing else is added or removed.

## Tool conventions

### Names and descriptions

`qnx_` then a family and a verb, letters, digits and `_` only. Every description says what the tool
does, what it needs first (a running VM, a session id), how long it may take and what to call next,
in two to five sentences. Every parameter and output field has a description.

### Jobs: waiting within 45 seconds

`qnx_run`, `qnx_trace`, `qnx_build`, `qnx_vm_start`, `qnx_cargo_build`, `qnx_cargo_test` and `qnx_serial_record` start a **job** and
wait for it up to `wait_seconds`
(default 40, 0 to 45). If it finishes in time, the result is in the reply. If not, the reply says
`"state": "running"` with the job id, and the model calls `qnx_job_wait` (up to 45 seconds a call)
until it finishes, or `qnx_job_cancel`. While waiting with a progress token, the server sends a
progress notification every 2 seconds: `progress` is the elapsed seconds, no `total`, and the message
says what is happening ("booting QNX", "running the program", "building").

Every job reply has this shape, with `result` set once it is finished:

```json
{"job": "job_7f3a91c2", "kind": "run", "state": "running", "elapsed_seconds": 41.2,
 "activity": "running the program in the persistent VM", "result": null, "error": null}
```

`activity` says what a running job is doing (the progress message), and `error` says why a job that
has ended has no `result` (qnx-mac stopped without printing one).

`state` is `running`, `finished` or `cancelled`. A finished job is kept for 15 minutes, and at most
the 32 most recent are kept; after that `qnx_job_wait` says the job is unknown and why.

### Errors

Three kinds, chosen by who can act on them:

1. **Protocol errors** (JSON-RPC errors): an unknown tool, and requests that aren't valid MCP. rmcp
   produces them. Arguments that don't match a tool's input schema (an unknown field, a wrong type)
   are not: they come back as an `isError` result naming the problem ("unknown field `verbose`"),
   as the 2025-11-25 specification asks, so that the model can correct the call. Parameters that
   deserialize but break a rule are refusals (below).
2. **Refusals** (`isError: true`, text only): the server won't or can't start the operation: a path
   outside the roots, a build argument not on the allowlist, a limit reached, an unknown session or
   job, no VM running, a debug command while the program runs. The text is a full sentence that says
   what to do, naming tools ("start the VM with qnx_vm_start, then call this again").
3. **Failed operations** (`isError: true`, with structured content): qnx-mac ran but couldn't carry
   the operation out, meaning a run that ended with status 125 or 126, a VM start or stop with
   `"ok": false`, or a failed doctor. The structured content is the normal output with qnx-mac's
   `error`, so the model sees the same fields as on success.

A program that fails, crashes or times out is **not** an error: the run succeeded in telling the
model what happened (`isError: false`, `ok: false`, `exit_code`, `signal`). A build with compiler
errors is the same (`ok: false`, `diagnostics`).

### Annotations

| Tool | readOnly | destructive | idempotent |
| --- | --- | --- | --- |
| `qnx_doctor`, `qnx_status`, `qnx_vm_processes`, `qnx_job_wait`, `qnx_debug_wait`, `qnx_debug_stack`, `qnx_debug_variables`, `qnx_debug_memory`, `qnx_core_list`, `qnx_core_show`, `qnx_project_templates`, `qnx_trace_query` | true | false | true |
| `qnx_vm_start`, `qnx_vm_forward_list`, `qnx_coverage_report` (it writes the directory's merged `coverage.profdata`) | false | false | true |
| `qnx_vm_stop`, `qnx_debug_stop`, `qnx_core_delete`, `qnx_vm_forward_remove` | false | true | true |
| `qnx_vm_forward_add` | false | false | true |
| `qnx_job_cancel` | false | true | true |
| `qnx_build`, `qnx_cargo_build` | false | false | true |
| `qnx_cargo_test` | false | false | false |
| `qnx_run`, `qnx_trace`, `qnx_debug_start`, `qnx_debug_resume`, `qnx_debug_interrupt`, `qnx_debug_breakpoint`, `qnx_debug_evaluate` | false | false | false |
| `qnx_project_new` | false | false | false |
| `qnx_vm_shell`, `qnx_debug_console` (opt-in) | false | true | false |
| `qnx_serial_list`, `qnx_serial_info` (opt-in) | true | false | true |
| `qnx_serial_attach`, `qnx_serial_record`, `qnx_serial_replay`, `qnx_serial_step` (opt-in) | false | false | false |
| `qnx_serial_detach` (opt-in) | false | true | true |
| `qnx_serial_reset` (opt-in) | false | true | false |

`openWorldHint` is false for all: nothing reaches outside the Mac and its VM.

## The tools

Schemas are given as field lists; the implementation derives them from Rust types (`schemars`), with
the descriptions as doc comments. "Path" means a string checked as in [Paths](#paths). Integers have
the ranges shown, and the code checks them again.

### qnx_doctor

Checks that everything qnx-mac needs is in place. Calls `qnx-mac doctor --json` (a few seconds: it
starts a container once).

- **Input**: none.
- **Output**: `{ok: bool, version?: string, checks: [{name, status: ok|fail|warn|skip, detail, fix?}]}`:
  qnx-mac's version (`qnx-mac --version`'s, absent before 0.1.0) and checks, then the server's own:
  `mcp-binary` (warn if older than its sources; ok for an installation's, which came built with it,
  `libexec/qnx-mac/qnx-mac-mcp`), `mcp-path` (docker
  and QEMU found on the `PATH` children get), `mcp-roots` (the roots, or warn if there are none).
- **Errors**: failed operation if qnx-mac's `ok` is false; the description tells the model that
  `qnx-mac setup` is for the user to run, never the model (it needs the user's myQNX login).

### qnx_status

What is running: the persistent VM, this server's jobs and debug sessions. Calls `qnx-mac vm status
--json`, which exits 1 when the VM isn't running; its JSON is read either way.

- **Input**: none.
- **Output**:
  `{vm: {state: stopped|starting|running|unhealthy, healthy, pid?, console?, image_stale, forwards},
  jobs: [{job, kind: run|build|vm_start|cargo_build|cargo_test|serial_record, state, elapsed_seconds, program?}],
  sessions: [{session, state, mode: launch|attach|core, program, pid?, idle_seconds}],
  serial: [{port, guest_device, mode: bridge|replay|null, device?, device_state?}]?,
  server: {version, roots: [path], vm_shell: enabled|disabled, gdb_console: enabled|disabled,
  serial: enabled|disabled}, vm_error?}`, where `vm` is null and `vm_error` says why when the VM's
  state couldn't be read, and `serial` is null unless `--allow-serial` is on and the VM runs (it
  comes from `qnx-mac vm serial list --json`). `forwards` are the port forwards, as
  [qnx_vm_forward_list](#port-forwards) shows them.
  The VM's SSH port, user, key and known-hosts paths are left out: the tools are the way in.

### qnx_vm_start

Boots the persistent VM, so that runs deploy over SSH in about a second instead of booting QNX
each time, and debugging works. Calls `qnx-mac vm start --json --timeout <timeout_seconds>` as a job.
The VM keeps running after the client exits; `qnx_vm_stop` stops it.

- **Input**: `timeout_seconds` (1 to 900, default 120: image build and boot), `wait_seconds`.
- **Output**: a job reply; `result` is the VM status above plus `image_built?`, `already_running?`,
  `seconds?`, `forwards?` (the saved port forwards it applied: `active`, or `failed` with the reason,
  a taken port on the Mac, without failing the start) and `error?`, as `vm start --json` prints them.
- **Errors**: failed operation if `ok` is false (another run holds the VM, QEMU stopped, the image
  build failed: qnx-mac's message says which).

### qnx_vm_stop

Shuts the persistent VM down. First stops this server's debug sessions and cancels its runs in the
VM (they would fail anyway), then calls `qnx-mac vm stop --json`.

- **Input**: none.
- **Output**: `{was_running: bool, active_sessions: int, serial_detached: int, stopped_sessions:
  [session], cancelled_jobs: [job], error?}`; `serial_detached` is how many serial bridges and
  replays stopping the VM ended; `active_sessions` is qnx-mac's count of the runs and `qnx-mac debug` sessions
  that stopping the VM ended (other clients' and terminals', since this server's own end first);
  `error` is qnx-mac's message (a failed operation) if it couldn't stop the VM.

### qnx_vm_processes

Lists processes on QNX, to find a pid for `qnx_debug_start` with `mode: attach`. Runs `qnx-mac vm
shell -- pidin -F '%a %A'` (the format qnx-mac's own cleanup uses) with a 20-second limit. This uses
the root shell internally with a fixed command, so it is not opt-in.

- **Input**: `filter?` (a substring of the arguments, at most 200 characters).
- **Output**: `{processes: [{pid: int, arguments: string}]}`, at most 500 entries, with
  `omitted: int`.
- **Errors**: refusal if the VM isn't running.

### qnx_log

Reads QNX's system log (slog2) in the persistent VM: what drivers, resource managers, system
services and programs that call `slog2f()` or `syslog()` wrote ([docs/design/log.md](design/log.md)).
Calls `qnx-mac log --json --lines <lines> [--program <p>]... [--buffer-set <b>]... [--pid <n>]...
[--severity <s>] [--wait <wait_seconds>]` with a limit of 30 seconds beyond the wait. Read-only:
qnx-mac's reader on QNX (`qnx-mac-slog`, built on `libslog2parse`) only reads the log; the first
call in a VM installs it there, in `/data/qnx-mac/slog/<key>`. Each entry is one packet of the log, with the
pid and names slogger2 recorded, so a message can't pass for another process's entry.

- **Input**: `program`, `buffer_set` (each at most 16 names of letters, digits and `. _ + -`, at
  most 64 bytes), `pid` (at most 16), `severity?` (`critical` to `debug2`: that and more severe),
  `lines` (1 to 100, default 50, `limits::LOG_ENTRIES_DEFAULT`, `LOG_ENTRIES_MAX`), `wait_seconds`
  (0 to 40, default 0: `--wait`, which returns half a second after the first new entries come).
  There is no follow mode: a call has to end, and a bounded wait is what an agent needs to see a
  program it just started come up.
- **Output**: `{ok, entries: [{time, epoch_ms, pid, tid, process, buffer_set, buffer, severity,
  severity_level, code, message}], matched, omitted, server_omitted, new_entries?, messages_cut,
  unparsed_lines, warnings, error}`. Messages are cut to 512 bytes (`limits::LOG_MESSAGE_MAX_BYTES`);
  slog2 keeps at most 501 bytes of one, so the cut is a guard, counted in `messages_cut`. The size
  that counts is the JSON's, escapes included: an entry's fields are about 200 bytes besides its
  message, and each control character in a message is 6 (`\u0001`), so 100 messages of 500 control
  characters are 319,591 bytes [measured: `log::tests`, the server's own serialization; the audit saw
  312 KB of text through the server, 678 KB on the wire with the structured copy, before this cap].
  The server keeps the newest entries whose JSON fits in 48 KiB (`limits::LOG_JSON_MAX_BYTES`) and
  counts the rest in `omitted` and `server_omitted`: 15 such entries, a result of 48,244 bytes of text
  and 104,564 on the wire [measured through the server: `tests/client.rs`, `log_results_stay_small`];
  100 entries of 100-byte messages, 29,591 bytes, all fit.
- **Errors**: failed operation, with qnx-mac's `error`, when the log couldn't be read (no persistent
  VM: it says to start one; SSH; the reader failing, or impossible to build or install). No
  matching entries is a normal,
  empty result. Refusal for a name or a range off the schema.

### qnx_build

Builds a QNX aarch64le program natively with qnx-clang or qnx-clang++. Calls
`qnx-mac build --json <args>` in `cwd` as a job.

- **Input**: `args` (1 to 256 strings: gcc-style arguments, checked as in
  [Build arguments](#build-arguments)), `cwd?` (a root or a directory in one; default the first root),
  `wait_seconds`.
- **Output**: a job reply; `result` is `build --json`'s object: `ok`, `exit_code`, `seconds`, `output`
  (path or null), `diagnostics` (cut as in [Limits](#limits), with `diagnostics_omitted_bytes`),
  and for an ELF file `machine`, `interpreter`, `needed`, `bytes`.
- The directory of `-o`, if it doesn't exist and is inside a root, is created first, so a model
  without a shell can build into `build/` (which `.gitignore` already keeps out).
- **Errors**: refusal for an argument off the allowlist or a path outside the roots. Compiler errors
  are a normal result.

### qnx_run

Runs a QNX program in the persistent VM if one is running, else in a fresh QEMU boot (a minute or
more; the description says to start the VM first for repeated runs). Calls `qnx-mac run --json
--timeout <timeout_seconds> [--file <f>]... [--log] [--memcheck[=leaks|abort]] [--memcheck-stacks] [--memcheck-status <n>]
[--coverage=<dir>] [--coverage-continuous] [--env <NAME=VALUE>]... <program> [args...]` as a job. Programs run as root on
QNX.

- **Input**: `program` (path), `args` (at most 256 strings of at most 4,096 bytes; passed as given),
  `files` (at most 32 paths), `env` (an object of at most 64 variables, as in [Environment
  variables](#environment-variables)), `timeout_seconds` (1 to 3,600, default 300: qnx-mac's limit, boot
  included), `wait_seconds`, `max_output_bytes` (1,024 to 262,144, default 16,384, per stream: `output`, `stdout` and `stderr` together then stay under Claude Code's 25,000-token default);
  `memcheck` (`off`, the default; `report`; `leaks`; `abort`: `--memcheck`, QNX's heap checker
  librcheck, README "Finding memory errors"), `memcheck_stacks` (leaks' allocation stacks),
  `memcheck_status?` (1 to 123: the status for a run with findings whose program exited 0).
  `memcheck_stacks` and `memcheck_status` without `memcheck` are refused, and so is a status from
  124, whose meanings are qnx-mac's. The field's description says what librcheck can't see (plain
  loads and stores, the stack and globals, a `memcpy` or `memset` the compiler inlined unless the
  program is built with `-fno-builtin`), so that a clean result isn't read as proof, and that
  `report` slows a program holding many blocks (a longer `timeout_seconds`, or `leaks`). It isn't
  opt-in: it changes only how a program the model can already run is run. `log` (bool, default
  false: `run --log`) returns what the program and its children wrote to QNX's system log, with
  `size_omitted`, the entries past what a run brings back (1 MB of qnx-mac's reader's text in a
  one-shot run, 16 MB in the persistent VM). The server lists the newest 50 entries whose JSON fits
  in 16 KiB (`limits::RUN_LOG_ENTRIES_MAX`, `RUN_LOG_JSON_MAX_BYTES`), counting the rest in
  `omitted` and `server_omitted`. `coverage` (bool, default false: `run --coverage`,
  [docs/design/coverage.md](design/coverage.md)) brings back the code coverage profiles of a program
  built with `-fprofile-instr-generate -fcoverage-mapping` into `coverage_dir?` (a path inside a
  root, `Use::MayNotExist`; default `qnx-coverage` next to the program, which is in a root);
  `coverage_continuous` (bool: `--coverage-continuous`, which implies `coverage`) for a program
  built with `-fprofile-continuous` too, whose counts survive a crash or a timeout. A
  `coverage_dir` without either is refused. qnx-mac's `--coverage` without a directory would use
  the server's working directory, so the server always names one. The server removes
  `QNX_MAC_COVERAGE` from the environment of every `qnx-mac` it runs: left exported in the shell that
  started it, it would turn coverage on for every run, and a tool call that wants coverage asks.
- **Output**: a job reply; `result` has `run --json`'s fields: `ok`, `exit_code`, `signal`,
  `signal_source` (`core` when a core file confirms the signal, `status` when it is inferred from
  the status, `memcheck` for a crash librcheck caught, `stop` for a program that a stop signal
  stopped and qnx-mac ended, with `exit_code` 128 + its number), `vm` (`one-shot` or `persistent`), `boot_seconds`, `run_seconds`, `deploy_seconds?`,
  `output` (stdout and stderr interleaved; for writes to both within a few milliseconds of each other
  the order is best effort, since they come back on two channels), `stdout`, `stderr`, `error?`,
  `console_tail?`, `core` (the crash's core file, kept with
  the binary that crashed: `{id, path, bytes, pid, build_id, skipped}`, or null), `memcheck`
  (`run --json`'s, null without `memcheck`: `tool`, `mode`, `stacks`, `errors` of `{code, message,
  function, signal, pid, thread, block: {address, bytes, allocated_by}, stack}`, `leaks` of `{address,
  bytes, allocated_by, pid, stack}`, each stack of `{address, function, file, line, library}`,
  `error_count`, `leak_count`, `leaked_bytes`, `events_omitted`, `complete`, `truncated`,
  `unparsed_events`, `status_applied`, `error`, `signal`, `ended_by_signal`, `internal_error_count`,
  `incomplete_reason`, `warning`; the server lists at most 16 errors and leaks together, errors
  first, each stack at most 8 frames, and adds `server_omitted: {errors, leaks, frames}` when it left
  any out, the counts staying those of all: qnx-mac's own list of up to 100 of each, with 20-frame
  stacks, was 87 KB for one crash), `ubsan` (UBSan's runtime reports, at most 100 `{file, line,
  column, message}`, or null), `log` (`run --json`'s, null without `log`: `entries` as
  [qnx_log](#qnx_log) gives them, `matched`, `omitted`, `error`; the server keeps the 50 newest,
  `limits::RUN_LOG_ENTRIES_MAX`, adding the rest to `omitted`, and cuts messages as `qnx_log` does,
  with `messages_cut` when it cut any), `coverage` (`run --json`'s, null without `coverage`: `dir`,
  `profiles` (this run's, one per module), `profdata`, `continuous`, `complete`, `error`, `warning`,
  `summary: {lines, functions, regions, branches}` each `{count, covered, percent}`, over every
  profile in the directory; small, so returned whole); plus
  `omitted_bytes: {output, stdout, stderr}` when cut. The description says to call `qnx_core_show`
  with `core.id` when it is set.
- `exit_code` keeps qnx-mac's meanings: the program's status, 124 (timeout), 125 (QEMU stopped), 126
  (qnx-mac couldn't run it), 129/130/143 (interrupted, as after `qnx_job_cancel`).
- **Errors**: failed operation for 125 and 126; refusal for paths outside the roots or the run
  limit.
- One-shot runs are serialised by the server (only one VM boots at a time); while one waits its
  progress message says so. Runs in the persistent VM run side by side up to `--max-runs`.

### qnx_trace

Records a QNX kernel event trace while a program runs in the persistent VM, or of the whole system
for `seconds` with no program (README, "Tracing"). Calls `qnx-mac trace --json --timeout
<timeout_seconds> --max-output <max_output_bytes> --max-mb <max_mb> --output <output> [--seconds <s>]
[--ring] [--fast] [--no-kernel-calls] [--no-interrupts] [--file <f>]... [--env <NAME=VALUE>]...
[<program> [args...]]` as a job, which waits on `--max-runs` with the persistent VM's runs. The
description says that the summary in `result.trace` is what the model reads, that the file in
`trace.path` is for the person, who opens it in ui.perfetto.dev, that `qnx_trace_query` reads its
slices, and that QEMU emulates the CPU, so the durations are not real-time ones.

- **Input**: `program?` (path; leave it out, with `seconds`, for the whole system), `args`, `files`,
  `env`, `timeout_seconds`, `wait_seconds` and `max_output_bytes` as for `qnx_run`; `output?` (path
  inside the roots, which may not exist yet; default `<program>-trace.json` next to the program, or
  `qnx-trace.json` in the first root; replaced if it exists), `seconds?` (0.1 to 600), `max_mb` (1
  to 512, default 64), `ring` (default false; `max_mb` at most 384 with it), `fast` (default false), `kernel_calls` (default true),
  `interrupts` (default true).
- **Output**: a job reply with `kind` `trace`; `result` has `qnx_run`'s fields and `trace`:
  `trace --json`'s object, `{path, kev_path, events, seconds, cpus, cycles_per_second, bytes_kev,
  truncated, truncated_by, tracelogger_error, mode, kernel_calls, interrupts, timing, unparsed_lines,
  bytes_json, warning, process, processes?,
  user_events, user_events_omitted, error}`, where `process` is `{pid, name, threads, messages_sent,
  pulses_received}` and each thread `{tid, name, priorities, seconds (per state), longest_blocked}`;
  null when no trace was made.
- **Errors**: refusal without a running persistent VM ("start it with qnx_vm_start"), for an output
  or program outside the roots, an output that is a directory, `args`, `files` or `env` without a
  program, neither a program nor `seconds`, and `ring` with `max_mb` above 384; failed operation for 125 and 126 (another trace
  being recorded, a trace that couldn't be decoded). A timeout (124) is a result, with the trace.

### qnx_trace_query

Reads a trace file that `qnx_trace` wrote and returns its slices, the earliest first, so that a model
can look closer at what the summary points to: a thread's longest wait, the moments around a user
event. No qnx-mac call: the server reads the file a line at a time (`trace.rs`), since a trace
can be hundreds of megabytes, keeps only the slices it returns, and refuses a file that doesn't
start and end as `trace-json.pl` writes one (`"source": "qnx-mac trace"` in `otherData`). It reads
at most a megabyte for any line (the first line, no more than its own length), so a large file
without newlines is refused without being read into memory. Reading is
off the server's threads (`spawn_blocking`).

- **Input**: `trace` (path), `pid?`, `tid?` (with `pid`), `from_seconds?`, `to_seconds?` (a slice is
  returned if it overlaps the window), `kinds` (`state`, `cpu`, `ipc`, `user`, `interrupt`,
  `kernel`; default all), `max_slices` (1 to 500, default 200).
- **Output**: `{slices: [{kind, pid, tid, track, thread, name, start_seconds, seconds, args}],
  omitted, trace_seconds, timing}`: `seconds` is null for an instant, `omitted` counts the slices that
  matched after the ones returned, and `timing` is always `emulated`. QNX gives a new thread the id
  of one that has ended, and the trace puts each thread on a track of its own: `tid` is the thread's
  id on QNX (`tid` in the input matches every thread that had it), `track` the track's id in the
  file, the thread id except for such a later thread. The file names its threads before its events
  (`thread_name` metadata with the QNX `tid` in `args`), which is how the query knows them.
- **Errors**: refusal for a path outside the roots, a file that isn't such a trace, `tid` without
  `pid`, or a value out of range.

### Environment variables

`env` in `qnx_run`, `qnx_debug_start` (launch only) and `qnx_cargo_test` is an object of variables
for the program on QNX, such as `{"RUST_BACKTRACE": "1", "RUST_LOG": "debug"}`, passed to qnx-mac as
`--env NAME=VALUE` in name order. The program never gets the Mac's environment. Refused before
anything starts, as qnx-mac itself would refuse them: a name that isn't letters, digits and `_` or
starts with a digit, a value with a NUL, more than 64 variables (`limits::ENV_MAX`) and a value over
4,096 bytes (`ENV_VALUE_MAX_BYTES`). A value is passed exactly otherwise, newlines included. With
`mode: attach` or `core`, `env` is refused: no program is started. `LD_LIBRARY_PATH` goes after the
directory qnx-mac installs the program in, so `files` libraries are still found.

### qnx_cargo_build

Builds a Rust cargo project for QNX with `qnx-mac cargo --json build`, as a job (slot: a build). The
project's toolchain is the one rustup picks for its directory; std is built from the toolchain's
source the first time, about a minute. The description says that build scripts and proc macros run
on the Mac, as for any cargo build.

- **Input**: `cwd?` (the project: a root or a directory in one, holding `Cargo.toml`; default the
  first root), `release?`, `profile?`, `package?`, `bin?`, `example?`, `features?` (at most 64),
  `all_features?`, `no_default_features?`, `wait_seconds`.
- Fields, never a free argument list: cargo options such as `--config` or `-Z unstable-options` can
  run any program, as for `qnx_build`'s [allowlist](#build-arguments). Names (`profile`,
  `package`, `bin`, `example`, `features`) use letters, digits and `_ - . +` (a feature `/` too) and
  can't start with `-`; `release` and `profile` can't be given together. The server passes
  `--manifest-path <cwd>/Cargo.toml` and runs qnx-mac in `cwd`, so cargo never builds a project
  found above the roots.
- **Output**: a job reply (`kind: cargo_build`); `result` is `cargo --json`'s summary: `ok`,
  `exit_code` (cargo's, 101 for compiler errors), `seconds`, `toolchain`, `rustc`, `bootstrap`,
  `artifacts` (`path`, `kind`, `name`, `machine`, `interpreter`, `needed`, `bytes`: the programs to
  give `qnx_run` and `qnx_debug_start`), `diagnostics` (cut to 64 KiB, with
  `diagnostics_omitted_bytes`), `error?`.
- **Errors**: refusal for a field off its rules, a `cwd` outside the roots or without `Cargo.toml`;
  failed operation when qnx-mac refused before cargo ran (`exit_code` 126: no toolchain, no
  `rust-src`, with the `rustup` command for the user in `error`). Compiler errors are a normal
  result.

### qnx_cargo_test

Builds the project's tests for QNX and runs them on QNX with `qnx-mac cargo --json test`, as a job:
unit tests, integration tests and doctests, each test binary through qnx-mac cargo's runner, that
is `qnx-mac run`, with `--no-fail-fast`, so that one call reports every failing binary rather than
the first. The description says to start the persistent VM first: without it each binary
boots QNX.

- **Input**: as `qnx_cargo_build`, plus `test?` (an integration test target), `filter?` (passed to
  the test harness after `--`; it can't start with `-` or hold a control character), `env`,
  `timeout_seconds` (per test binary, 1 to 3,600, default 300), `max_output_bytes` (per stream of
  each run, as for `qnx_run`), `wait_seconds`, and `memcheck`, `memcheck_stacks`,
  `memcheck_status?` as for `qnx_run`, for every test binary (`qnx-mac cargo --memcheck`): findings
  fail a test binary only with `memcheck_status`, whose status cargo then exits with. `coverage`
  (bool: `qnx-mac cargo --coverage=<project>/qnx-coverage`) builds the workspace's crates with
  Rust's source-based coverage and brings every test binary's profile back there; a toolchain whose
  LLVM isn't Homebrew's major version is refused by qnx-mac (126, naming one that would do).
- **Output**: a job reply (`kind: cargo_test`); `result` as for a build, plus `tests` (per test
  binary `path`, `exit_code`, `passed`, `failed`, `ignored`, `measured`, null for a binary that gave
  no summary, with `error`; then per crate `doctests` with the same counts), `runs` (per program run
  on QNX: `program`, `args`, and `qnx_run`'s result fields, cut to `max_output_bytes`, `memcheck`
  and `ubsan` included), `memcheck` (with `memcheck`: `runs`, `error_count`, `leak_count`,
  `leaked_bytes` over all of them and `programs_with_findings`; null otherwise), `coverage` (with
  `coverage`: `dir`, `runs`, `profiles`, `programs_without_profile`, `complete`, `profdata`,
  `summary`, `error`, `warning` (each run's, after its program's name, then the directory's); null
  otherwise; each run's own is in `runs`) and `output`
  (rustdoc's doctest report).
- A failed test is a normal result (`exit_code` 101, `ok` false). Errors as for `qnx_cargo_build`.
- The runs go into the persistent VM beside `qnx_run`'s, outside `--max-runs`; without a VM they
  boot one at a time, and a one-shot `qnx_run` meanwhile finds the VM busy.

### qnx_coverage_report

Reports on a coverage directory that `qnx_run` or `qnx_cargo_test` filled with `coverage`. Calls
`qnx-mac coverage report --format json [--ignore=<re>]... [--all-files] <dir>`, which merges the
directory's profiles of each program's latest build and reads them, with the copies of the binaries
they need, with Homebrew's llvm-cov on the Mac, within 120 seconds
(`limits::COVERAGE_REPORT_TIMEOUT`). Needs no VM.

- **Input**: `dir` (a path inside a root, an existing directory), `ignore` (at most 8 POSIX
  extended regular expressions of 1 to 256 bytes without control characters, for source paths to
  leave out), `include_system` (bool, default false: `--all-files`, which keeps the SDP's headers
  and Rust's standard library, left out by default).
- **Output**: `{ok, dir, profiles, summary: {lines, functions, regions, branches}, files, files_omitted,
  warning, error}`. `files` are the source files with the most lines never run (count minus
  covered), those first, then by path: at most 16 (`limits::COVERAGE_FILES_MAX`), each `{path,
  summary, uncovered: [[first, last]], uncovered_omitted, functions_not_run: [{name, line, count}],
  functions_not_run_omitted}`, with at most 32 ranges and 32 functions (`COVERAGE_RANGES_MAX`); the
  rest are counted. qnx-mac's own JSON has every file, range and function, which for a large project
  would pass the clients' limits; 40 files of 100 ranges and 50 functions each come back in under
  64 KiB [measured: `tests/client.rs`]. `warning` is llvm-cov's about profiles that don't fit a
  binary (another build's).
- **Errors**: failed operation, with qnx-mac's `error`, when the directory has no profile or no
  binary; refusal for a path outside the roots or a pattern off the schema.

### qnx_job_wait

Waits for a job from `qnx_run`, `qnx_trace`, `qnx_build`, `qnx_vm_start`, `qnx_cargo_build` or `qnx_cargo_test`.

- **Input**: `job`, `wait_seconds` (1 to 45, default 40).
- **Output**: the job reply, with `kind` saying which result it holds.
- **Errors**: refusal for an unknown or expired job.

### qnx_job_cancel

Stops a job: `SIGTERM` to its qnx-mac's process group, so qnx-mac stops the program on QNX (or the
boot) and reports what it got so far; then waits up to 15 seconds for that result.

- **Input**: `job`.
- **Output**: the job reply, `state: cancelled`, with the result if qnx-mac printed one.

### qnx_project_templates

Lists the templates `qnx_project_new` writes projects from ([design](design/new.md)). Calls
`qnx-mac new --list --json`.

- **Input**: none.
- **Output**: `{ok, templates: [{name, version, description, programs, tests}]}`, in `--list`'s
  order (`resmgr`, `msg`, `timer`, `sensor`, `c`, `cpp`); `programs` and `tests` have `@name@`
  for the project's name.

### qnx_project_new

Writes a QNX project from a template: CMake with a `qnx` preset, clangd's and VS Code's files, a
README and tests that `ctest` runs on QNX; configured once if CMake is installed. Calls `qnx-mac new
--json -- <template> <name> <directory>` (a few seconds, within the quick-command limit).

- **Input**: `template` (a name from `qnx_project_templates`), `name` (1 to 32 characters, a lowercase
  letter, then lowercase letters, digits, `-` and `_`), `directory?` (a path inside a root, default
  `<name>` in the first root; qnx-mac makes parents that don't exist).
- **Output**: `qnx-mac new --json`'s result: `{ok, template, template_version, name, directory,
  files, kept, configured, configure_error, editor: {clangd, vscode, zed, clangd_target,
  clangd_target_warning}, editor_error, next}`. `clangd_target` says whether the target files'
  `.clangd` (for the SDP's headers) is this checkout's; `clangd_target_warning` says why it was left
  as it is (another checkout's, a symbolic link on their path), which doesn't make the call fail.
- The directory must not exist, or be empty: the server checks before calling qnx-mac and never
  passes `--force`, so nothing of the user's is touched. A new directory is checked as a new build
  output is ([Paths](#paths)): no `..`, no dot-directory.
- `qnx_build` takes compiler arguments, not CMake, so the description gives the CMake commands
  (`cmake --build --preset qnx`, `ctest --preset qnx`) for a model with a shell; without one,
  `qnx_run` runs a program from the project's `build/` once it is built.
- **Errors**: refusal for a bad name, an unknown template (naming the templates), or a directory
  outside the roots or with files in it; failed operation if qnx-mac says `ok: false` (the
  directory appeared meanwhile, or the files couldn't be written). A failed configure or editor
  step is a normal result with `configure_error` or `editor_error`.

### qnx_vm_shell (opt-in: `--allow-vm-shell`)

Runs one command as root on QNX: `qnx-mac vm shell -- <argv...>`. Not listed unless the server was
started with `--allow-vm-shell`, which the user puts in the client configuration (`install
--allow-vm-shell`).

- **Input**: `argv` (1 to 256 strings; no shell unless the model names `sh -c` itself),
  `timeout_seconds` (1 to 45, default 30), `max_output_bytes` (as for runs).
- **Output**: `{exit_code: int?, timed_out: bool, stdout, stderr, omitted_bytes?}`; 255 is ssh's own
  failure, and `exit_code` is null when the command was stopped at its timeout, with what it printed
  until then kept. Output is collected as its first and last `max_output_bytes`, so a command that
  prints gigabytes costs no more memory.
- On timeout the local `ssh` is stopped; a command that ignores the hang-up may keep running on
  QNX. The description says so.

### Port forwards

Three tools over `qnx-mac vm forward` ([docs/design/forward.md](design/forward.md)): a port on the
Mac's 127.0.0.1 that leads to a TCP port on QNX in the persistent VM, so that a QNX program's HTTP or
WebSocket server can be reached from the Mac. The VM's SSH carries the forwards (one ssh connection
master per VM, `-L 127.0.0.1:<port>:127.0.0.1:<guest port>` added and removed with `ssh -O`). They
are quick commands, not jobs, and are listed by default, the owner's choice: a forward only opens a
loopback port to a program the model could already run with `qnx_run`. There is no `address`
parameter, and no way to open a port to the network: the forward's bind to the Mac's 127.0.0.1 is
the safeguard.
`openWorldHint` is false. The types are in `mcp/src/forward.rs`; the goldens are `forward-*.json`
and `vm-status-forwards.json`.

Every output is `{ok, error?, holder?, ...}`: qnx-mac's JSON fields when `ok` is true; when it is
false, qnx-mac couldn't (a port on the Mac in use, with `holder: {pid, command}`; a port that isn't
forwarded; ssh's own refusal; the VM's SSH not answering), a failed operation, with qnx-mac's
fields too when it gave them all: a removal that failed partway keeps `removed`
(`forward-rm-partial.json`). A forward is `{proto: tcp, address: 127.0.0.1,
host_port, guest_port, state: active|waiting|failed|removed, url, error}`. Refusals, as text, before
qnx-mac runs: a guest port of 0, a host port from 1 to 1023 (macOS keeps those from ordinary users),
`host_ports` empty or with more than 64, both or neither of `host_ports` and `all`.

| Tool | Calls | Input | Output |
| --- | --- | --- | --- |
| `qnx_vm_forward_add` | `vm forward add --json [--host-port <n>] <guest port>` | `guest_port` (1 to 65535), `host_port?` (0 for any free one, or 1024 to 65535; default the guest port's number, or a free one below 1024) | `forward`, `already` (the same forward added again), `guest_listener` (`0.0.0.0` or `127.0.0.1`, both reachable, another address, or null when nothing listens or the VM is stopped), `warnings` (nothing listens yet; a listener on another address only, such as 10.0.2.15, which no forward reaches; a line of the saved list that was ignored). `host_port: 0` twice is one forward, so the tool is idempotent |
| `qnx_vm_forward_list` | `vm forward list --json` | none | `vm` (`stopped`, `starting`, `running`, `stopping`), `forwards`, `extra` (forwards open that weren't saved, as a removal whose port didn't close leaves: `proto`, `address`, `host_port`, `guest_port`), `warnings`. **Not read-only**: with the VM running it first re-opens every saved forward that isn't open (its SSH connection ended, or an add or `vm start` was interrupted), starting a new ssh connection to the VM when none answers, and closes forwards open that aren't saved |
| `qnx_vm_forward_remove` | `vm forward rm --json <port>... \| --all` | exactly one of `host_ports` (1 to 64) or `all: true` | `removed` (each with state `removed`), `warnings`. When a port stays open, `ok` is false, that forward stays saved, and `removed` still lists the ones it removed |

A forward works with the VM stopped: it is saved, `waiting`, and applied at the next `qnx_vm_start`.
The descriptions tell the model that the program on QNX must listen on 0.0.0.0 or 127.0.0.1, and
that `qnx_vm_forward_list` re-opens saved forwards that aren't open, which is why its `readOnlyHint`
is false: a client that approves read-only tools by themselves mustn't take it for one. `qnx_status`
(`vm status`) only reports the forwards: it takes no lock, and never starts, ends or signals the
ssh connection. Under the MCP server, which macOS gives an empty `netstat` (it is ad-hoc signed when
built locally), `add` still refuses a port lsof or a bind finds taken, and warns that another user's
listener can't be ruled out. A forward command may take up to 90 seconds when the VM's SSH doesn't
answer (each ssh call has a limit of its own); it normally takes a second.

### Serial tools (opt-in: `--allow-serial`)

Eight tools over `qnx-mac vm serial` and `qnx-mac serial` (docs/design/serial-bridge.md and
docs/design/replay.md): a Mac serial device bridged to a port in the persistent VM (`/dev/ser2`, a
UART, or `/dev/ser3` to `/dev/ser8`, virtio), recordings of its traffic as pcapng, and replays of
them. They reach the user's real hardware, which no other tool does, so they are listed only when
the user starts the server with `--allow-serial` (`install --allow-serial` writes it); the owner
chose that over listing them by default. `openWorldHint` stays false: nothing leaves the Mac.

Every output but `qnx_serial_record`'s is `{ok, error?, ...}`: qnx-mac's JSON fields when `ok` is
true; when it is false, qnx-mac couldn't do it (a port or device in use, naming the holder; a device
another program has open, "Resource busy"; a rate the device refuses), which is a failed operation
with `error`. Refusals, as text: a device that isn't a `/dev/cu.*` name (letters, digits and `. _ -`),
a recording path outside the roots, not ending in `.pcapng`, or one that already exists, numbers out
of range, and the VM not running for attach, reset, replay and step ("start the VM with
qnx_vm_start"). The types are in `mcp/src/serial.rs`; the goldens are `serial-*.json`.

| Tool | Calls | Input |
| --- | --- | --- |
| `qnx_serial_list` | `vm serial list --json` | none. Output: `vm` (`running`/`stopped`), `ports` (port, guest_device, driver_device, kind, attached, and for a bridge mode, device, baud, device_state, the byte counters, last_error, record, record_error; for a replay file, interface, how, speed, state, position_seconds, sent_packets, remaining_packets, late_ms_max, stalled_seconds, capture, record_error; on a free port, `last_replay`), `devices` (path, port, stable_name) |
| `qnx_serial_attach` | `vm serial attach --json` | `device` (`^/dev/cu\.[A-Za-z0-9._-]+$`), `port?` (2 to 8), `baud?` (50 to 4,000,000), `record_path?` (a new `.pcapng` in a root), `reset?` (default false) |
| `qnx_serial_detach` | `vm serial detach --json` | exactly one of `port`, `device`, `all: true`. Output: `detached` with each port's counters or replay result |
| `qnx_serial_reset` | `vm serial reset --json` | exactly one of `port`, `device` |
| `qnx_serial_record` | `serial record --json --duration` as a [job](#jobs-waiting-within-45-seconds) | `devices` (1 to 8 `/dev/cu.*`), `output` (a new `.pcapng` in a root), `baud?`, `duration_seconds` (1 to 3,600), `labels?`, `wait_seconds`. `qnx_job_cancel` sends SIGTERM, which ends the recording normally: the result has `stopped_by: "signal"` and what was recorded |
| `qnx_serial_info` | `serial info --json` | `file` (a `.pcapng` in a root) |
| `qnx_serial_replay` | `vm serial replay --json` | `file`, `port?` or `map?` (`[{interface, port}]`), `interface?`, at most one of `speed?` (0.01 to 1000), `max?`, `step?`, `from_seconds?`, `to_seconds?`, `loop?`, `capture_path?` (a new `.pcapng` in a root) |
| `qnx_serial_step` | `vm serial step --json` | `port`, `packets?` (1 to 100,000) or `seconds?`; returns once the packets are in the port, within the 40 s a quick command gets. A replay that stays stalled for 5 s (the program in QNX isn't reading) fails at once with that reason; past the 40 s, the refusal says whether the port is stalled, and never to try again, which would only queue more packets |

A typical agent loop for a test: `qnx_serial_replay` with `step: true`, `qnx_run` the program in the
background (a job), then `qnx_serial_step` and read the program's output after each step.

### Core files

A crash in `qnx_run` leaves its core file in qnx-mac's core store (`QNX_MAC_CORE_STORE`, by default
`$QNX_MAC_HOME/cores`), with a copy of the binary that crashed (README, "Crashes and core files"). The
store is outside the roots, and the server reaches it only through ids: it never takes a path into it
from the model, so it needs no path rule. An id with a slash is refused before qnx-mac runs, since
`qnx-mac core show` would take it as a core file's path (and so tell whether such a file exists). The
tools are quick commands, not jobs.

| Tool | Calls | Input | Output |
| --- | --- | --- | --- |
| `qnx_core_list` | `core list --json` | none | `ok`, `cores` (newest first, at most 100: `id`, `created`, `program`, `signal`, `bytes`, `vm`, `pid`, `has_binary`, `core`, `binary`, `files`), `bytes_total`, `store` |
| `qnx_core_show` | `core show --json --max-frames <n> -- <id>` | `id` (an id, a unique start of one, or `latest`), `max_frames` (1 to 200, default 50) | `ok`, `id`, `core`, `program`, `binary`, `signal`, `pid`, `args`, `qnx_command`, `build_id_match`, `faulting_thread`, `threads` (`id`, `name`, `frames` of `{level, function, file, line, address, library}`, `more_frames`, `ubsan_check`: the UBSan check that trapped, for a program built with `-fsanitize-trap`, or null), `warnings` |
| `qnx_core_delete` | `core rm --json <id>...` | `ids` (1 to 100; not `--all` or `latest`) | `ok`, `removed` |

`qnx_core_show` gives a model the crash in one call, without a debug session: one GDB in a container
and `coreinfo` in another, a few seconds. A bad id, or qnx-mac's own failure, is a failed operation
with qnx-mac's `error`. `qnx_core_pull` isn't there: cores reach the store through `qnx_run`, and a
person can run `qnx-mac core pull` for others.

### Debug tools

Described in [Debug sessions](#debug-sessions): `qnx_debug_start`, `qnx_debug_wait`,
`qnx_debug_resume`, `qnx_debug_interrupt`, `qnx_debug_breakpoint`, `qnx_debug_stack`,
`qnx_debug_variables`, `qnx_debug_evaluate`, `qnx_debug_memory`, `qnx_debug_stop`, and the opt-in
`qnx_debug_console`.

## Debug sessions

### How it works

One session is one child: `qnx-mac debug --interpreter mi2 [--attach <pid> | --core <file>] [--file
<f>]... <program> [args...]`, started in its own process group with pipes for standard input, output
and error. qnx-mac copies the program to QNX, starts `pdebug`, runs the SDP's GDB 14.2 in a
container connected to it, and keeps standard output for GDB/MI alone. Its `debug-input.pl` already
solves the hard part of driving GDB on this target: GDB can't read input while the program runs (the
`qnx` target is synchronous), so it turns `-exec-interrupt` into a `SIGINT` to the container,
answers it with `^done` under the same token, rewrites the resulting `signal-name="0"` stop to
`SIGINT`, and interrupts on `-gdb-exit` and at end of input, sending GDB a `kill` first for a
program it started; GDB on QNX loses a SIGINT now and then, so it sends it again every 3 seconds
while the program runs and no stop has come (a lost `qnx_debug_interrupt` then stops the program
within its `wait_seconds`, and a stop within `STOP_INTERRUPT_WAIT`). It answers `-thread-info` itself while the program runs (GDB would answer it
only at the next stop), and leaves threads that have ended out of GDB's own replies; the server
sends `-thread-info` only with the program stopped, so it gets GDB's replies. It also resumes the
program when GDB leaves it stopped for something that isn't a stop of the program's: a thread that
ended as GDB resumed the program, and a breakpoint trap that QNX reported late, after GDB had
removed its breakpoint (README, "A breakpoint that two threads reach at once"); the server sees the
program still running and a `qnx-mac:` line on GDB's error stream. `tests/debug-protocol.py` shows
the sequence working on real QNX: breakpoints, `-exec-run`, stops, frames, variables, stepping,
pauses, exit.

In the server, a session is:

- a **`SessionId`**, `dbg_` and 8 random hex digits, never reused;
- an **actor** task that owns the child, reads its standard output line by line into the MI parser,
  keeps its standard error in a 64 KiB ring, and runs one command at a time;
- a **state machine** (`debug/machine.rs`, sans-I/O) that the actor feeds with parsed records, child
  exit, commands from tools and the time, and that answers with actions;
- a **watch channel** with the session's public state, which `qnx_debug_wait` and `qnx_status` read
  without queueing behind commands.

### The GDB/MI parser

`debug/mi.rs`, on bytes, following the GDB manual's output syntax:

```
output   = { out-of-band } [ result-record ] "(gdb)" [" "] nl
result   = [token] "^" class { "," name "=" value } nl      class: done running connected error exit
async    = [token] ("*" | "+" | "=") class { "," name "=" value } nl
stream   = ("~" | "@" | "&") c-string nl                     console, target, log
value    = c-string | "{" [ result { "," result } ] "}" | "[" [ (value | result) { "," ... } ] "]"
```

- Tokens are decimal `u64`; the server's tokens start at 1 and increase per session (`MiToken`).
- c-strings decode `\n \t \r \" \\` and octal `\ooo` into bytes, then UTF-8 with replacement
  (GDB writes non-ASCII as octal escapes).
- Tuples and lists of results keep order and allow repeated names (`stack=[frame={...},frame={...}]`):
  they are `Vec<(String, Value)>`, with lookup helpers.
- A line may end in `\r\n`. A line over 1 MiB (`limits::MI_LINE_MAX`) is an error that ends the
  session: GDB never writes one for the commands the server sends.
- Anything that isn't a record (impossible while qnx-mac keeps standard output clean) is kept as
  `Unknown(bytes)` and logged, not an error.
- The command builder `mi::Command` writes `[token]-command [--thread N] [--frame N] [options]
  [args]`, quoting every free-form argument (an expression, a location, a condition) as a c-string,
  and refuses any control character in them. It is the only way MI text is made (rust-style rule 17).
- Quoting doesn't stop GDB from reading text that starts with `-` as an option
  (`-data-read-memory-bytes "-8+(char*)&x" 4` gave "Unknown option"). The commands that read options
  (`-break-insert`, `-break-watch`, `-data-read-memory-bytes`) get `--` after their options. The others
  don't, as QNX's GDB showed: `--` was an error for `-data-evaluate-expression` and `-var-create`,
  which take `"-1"` as it is, and became part of the location for `-exec-until`; `-break-condition`'s
  text comes after the breakpoint's number, where it isn't read as an option.

### The state machine

Public states, in the tools' output as `state`:

| State | Meaning | Allowed tools |
| --- | --- | --- |
| `starting` | qnx-mac is copying the program and starting `pdebug` and GDB, or the server is setting GDB up; a launched program is `running` from `-exec-run` on, until its first stop | wait, stop |
| `stopped` | the program is stopped; `stop` says where and why | all |
| `running` | the program runs; GDB reads nothing but an interrupt | wait, interrupt, stop |
| `exited` | the program ended; GDB is still there | wait, stop, breakpoint `list` |
| `ended` | GDB or qnx-mac is gone; `ended` says how | wait, stop (both report the end) |

Internally the machine also tracks the command in flight (its token, its kind, its deadline), the
queue (at most 8 commands, `limits::SESSION_QUEUE`), and an **execution generation** that increases
with every resume. A `*stopped` record ends the resume of the current generation; one that arrives
with no resume in flight (a breakpoint hit inside a function called by `qnx_debug_evaluate`) is a new
stop and bumps the generation itself. `*running` moves to `running`; `*stopped` with
`reason="exited-normally"`, `"exited"` or `"exited-signalled"` moves to `exited`; end of output or the
child's exit moves to `ended`.

A tool that needs GDB to read a command while the state is `running` is **refused**, not queued:
"the program is running; call qnx_debug_interrupt to stop it, or qnx_debug_wait to wait for a
breakpoint". Queued, it would run at some later stop the model didn't ask for. Commands in `stopped`
queue behind each other, because Claude Code calls read-only tools in parallel.

### Starting

`qnx_debug_start` input:

- `mode`: `launch` (default), `attach` or `core`;
- `program` (path; built with `-g` for sources and variables); optional with `core_id`;
- `args` (launch only; qnx-mac refuses an empty argument, one starting with `<`, `>` or `2>`, and
  control characters, and its message reaches the model);
- `files` (paths, installed next to the program as for `qnx_run`);
- `env` (launch only: variables for the program, as in [Environment
  variables](#environment-variables); qnx-mac gives them to `pdebug`, which starts the program);
- `pid` (attach: a process on QNX, from `qnx_vm_processes`);
- `core` (core: a path inside the roots, or an absolute path on QNX such as
  `/data/var/dumper/app.core`);
- `core_id` (core, instead of `core`: a kept core's id from `qnx_run`'s `core` or `qnx_core_list`,
  a unique start of one, or `latest`). The server resolves it with `core list --json` and starts
  `qnx-mac debug --core <the kept core> [--file <kept library>]... <the kept binary>`; a `program`
  given replaces the kept binary, and is needed for a core pulled from QNX, which has none. No VM;
  `qnx-mac debug` checks the binary's build ID against the core's and refuses another binary;
- `breakpoints` (launch: at most 32 locations, inserted before the program starts);
- `stop_at` (launch): `main` (default, a temporary breakpoint at `main`) or `first_breakpoint` (run
  until one of `breakpoints`, or the end); `first_breakpoint` without `breakpoints` is refused, since
  the program would run to its end without a stop;
- `wait_seconds` (default 40).

Refused before anything starts: no VM running (except a core file on the Mac), the session limit,
paths outside the roots, and an attach to a process another session of this server is attached to
(QNX lets one debugger attach at a time; the refusal names the session).

Sequence, all within one deadline of 180 seconds (`limits::SESSION_START`), which continues across
`qnx_debug_wait` calls if the first call's `wait_seconds` runs out. The deadline ends when the
program is started (`-exec-run` answered) or examined: a program may run for an hour before its
first breakpoint, and is `running` (interruptible) meanwhile.

1. Start the child. Read records until the first `(gdb)` prompt, which follows GDB's run of the
   session file (connect, `set args`; for attach, `attach`; for core, `core-file`). If the child exits
   first, the session is `ended` with qnx-mac's status and the last lines of its standard error, which
   say why (status 126: no VM, GDB couldn't connect to `pdebug`, a refused argument).
2. Set up GDB, each command checked for `^done`: the `$_shell` guard (below);
   `-gdb-set print elements 200`, `print repeats 10`, `max-value-size 1048576`.
3. Launch: `-break-insert -f <location>` for each breakpoint (pending allowed, for shared libraries);
   `-break-insert -t main` for `stop_at: main`; `-exec-run`; wait for the first stop. Attach: the
   program is stopped already; read `-thread-info` for the stop. Core: read `-stack-list-frames`; the
   state is `stopped` with `reason: core`, and resuming is refused.
   An attach or a core with no threads is a failed start: the call is an error with `state:
   ended`, `ended.reason: start_failed`, and GDB's own words in `ended.gdb_message`. On QNX, an
   attach to a pid with no process, or to one another debugger holds, gives `Failed to attach` while
   GDB reads the session file, and no threads after it.

### Output of every debug tool

```json
{
  "session": "dbg_4b1e09aa",
  "state": "stopped",
  "stop": {
    "reason": "breakpoint-hit", "thread": 1, "breakpoint": 2,
    "frame": {"level": 0, "function": "worker", "file": "threads.cpp", "fullname": "/Users/.../threads.cpp",
              "line": 42, "address": "0x0000000000401234", "library": null},
    "signal": null, "exit_code": null, "return_value": null,
    "source": [{"line": 41, "text": "    int value = n * 2;"}, {"line": 42, "text": "    total += value;"}]
  },
  "program_output": "started\n",
  "program_output_omitted_bytes": 0,
  "ended": null,
  "elapsed_seconds": 3.4,
  "note": null
}
```

- `stop.reason` is GDB's (`breakpoint-hit`, `end-stepping-range`, `function-finished`,
  `signal-received`, `watchpoint-trigger`, `location-reached`, `exited-normally`, ...) plus the
  server's `attached` and `core`: an enum with `Other(String)`, since GDB owns the set.
- `signal` is `{name, meaning}` for `signal-received`; an interrupt asked for shows `SIGINT`.
- `source` is up to 3 lines either side of the stop, read from `fullname` on the Mac when it is inside
  a root or the target files (`QNX_MAC_SYSROOT`); otherwise empty.
- `program_output` is what the program wrote (MI `@` records) since the previous reply for this
  session, at most 16 KiB; the rest is counted in `program_output_omitted_bytes`. The session keeps a
  256 KiB ring. GDB's own messages (`&` records) go into errors when a command fails.
- `ended` is `{reason, exit_status, signal, gdb_message, stderr_tail}` once the state is `ended`;
  `reason` is `stopped`, `idle_timeout`, `vm_stopped`, `server_shutdown`, `start_failed`,
  `start_timed_out`, `setup_failed` (GDB refused the `$_shell` guard or a setting: `gdb_message`
  says what), `gdb_exited`, `gdb_stopped_answering`, `protocol_error` or `vm_gone` (the
  persistent VM's QEMU crashed or was killed, and GDB lost the program). `exit_status` is
  qnx-mac's: GDB's own, 128 + the signal's number when GDB crashed (134 for `SIGABRT`, 139 for
  `SIGSEGV`; the reason is `gdb_exited`, and `stderr_tail` holds `qnx-mac: GDB crashed` and GDB's last
  lines; README, "When GDB crashes"), or 126 when the session couldn't start.
- `note` says what went wrong with the call when the state doesn't: today only an interrupt
  whose program didn't stop within `wait_seconds`, a failed operation that points to
  `qnx_debug_stop` (GDB on QNX has been seen to answer an interrupt and never report a stop).
- The other debug tools return these fields with their own next to them (`breakpoints`, `threads`,
  `arguments`, `value`, `memory`, `output`), so that every reply also carries the program's output
  since the previous one.

### The operations

All take `session`. Commands that resume take `wait_seconds` (default 30, 0 to 45) and wait for the
next stop like `qnx_debug_start`. Inspection commands take optional `thread` (GDB's thread id) and
`frame` (level, default 0) and pass them as `--thread`/`--frame`, so no selection is left behind.

| Tool | Input | GDB/MI | Output |
| --- | --- | --- | --- |
| `qnx_debug_wait` | `wait_seconds` (1 to 45, default 40) | none: reads the state | the state; returns at once unless `starting` or `running` |
| `qnx_debug_resume` | `action`: `continue`, `next`, `step`, `finish`, `until`, `next_instruction`, `step_instruction`; `location` (for `until`); `thread` | `-exec-continue`, `-exec-next`, `-exec-step`, `-exec-finish`, `-exec-until [loc]`, `-exec-next-instruction`, `-exec-step-instruction` | the state; `finish` adds `return_value` |
| `qnx_debug_interrupt` | `wait_seconds` (1 to 20, default 10) | `-exec-interrupt` (debug-input.pl signals GDB) | the state, stopped with `SIGINT`; a program that isn't running is returned as it is; still `running` after `wait_seconds`, a failed operation with a `note` |
| `qnx_debug_breakpoint` | `action`: `insert`, `delete`, `enable`, `disable`, `list`; `location` (insert); `kind`: `breakpoint` or `watchpoint`; `watch`: `write`, `read`, `access`; `condition`; `ignore_count` (0 to 1,000,000); `lifetime`: `permanent` or `temporary`; `thread`; `number` (delete, enable, disable) | `-break-insert [-t] [-f] [-c] [-i] [-p] loc`, `-break-watch [-r\|-a] expr` then `-break-condition` and `-break-after` for its condition and ignore count (a watchpoint whose condition GDB refuses is deleted again; a watchpoint can't be temporary or per thread), `-break-delete`, `-break-enable`, `-break-disable` (each after a `-break-list`: GDB on QNX answered `^done` for a number that isn't there, so the server refuses one itself, "There is no breakpoint 99"), `-break-list` | `{breakpoints: [{number, kind, enabled, location, function?, file?, line?, address?, condition?, hits, ignore_count?, temporary, pending}]}`, the whole list after the change; `kind` is GDB's type (`breakpoint`, `hw watchpoint`, `read watchpoint`, `acc watchpoint`) |
| `qnx_debug_stack` | `threads`: `current` or `all`; `thread`; `max_frames` (1 to 256, default 32) | `-thread-info`, `-stack-list-frames --thread N 0 <max-1>` | `{current_thread, threads: [{id, name?, state, frames: [frame]}], omitted_frames}` |
| `qnx_debug_variables` | `thread`, `frame`, `max_value_bytes` (64 to 16,384, default 1,024) | `-stack-list-variables --thread N --frame N --simple-values` for the types, then `--all-values` | `{thread, frame, arguments: [{name, type?, value, truncated}], locals: [...], omitted_arguments, omitted_locals}`, values cut with `…`, at most 200 of each |
| `qnx_debug_evaluate` | `expression` (at most 4,096 bytes), `thread`, `frame`, `format`: `natural`, `hex`, `decimal`, `octal`, `binary` | `-data-evaluate-expression [--thread N --frame N] "expr"` (format via `-var-create` and `-var-set-format` for non-natural, then `-var-delete`) | `{value, truncated}`, at most 16 KiB |
| `qnx_debug_memory` | `address` (an expression), `bytes` (1 to 4,096, default 256) | `-data-read-memory-bytes -- "addr" N` | `{memory: {address, hex, ascii, bytes}}` (`.` for non-printable; `bytes` is fewer than asked when the rest isn't readable: on QNX, 4,096 bytes from 100 before the end of a mapping gave the 100 **[tested]**; an address with nothing readable is GDB's error, "Unable to read memory") |
| `qnx_debug_stop` | none | see [Stopping](#stopping-a-session) | `{session, program: killed\|detached\|none, cleanup: clean\|forced, exit_status, program_output, program_output_omitted_bytes}` |
| `qnx_debug_console` (opt-in: `--allow-gdb-console`) | `command` (one line, at most 4,096 bytes) | `-interpreter-exec console "cmd"` | `{output, error?}`: the console stream during the command |

Libc++ has no pretty printers in the SDP, so a `std::string` shows its internal fields; the
description of `qnx_debug_variables` says so. The descriptions no longer suggest `name.c_str()`: on
QNX, GDB couldn't call it, since the function "may be inlined".

### Timeouts

- A command in `stopped` must answer within 20 seconds (`limits::MI_COMMAND`; an evaluation that
  calls a function in the program may take that long). If it doesn't, the actor sends
  `-exec-interrupt` and waits 5 more seconds; if still nothing, the session is broken: it is stopped
  as in [Stopping](#stopping-a-session), and the tool's reply says GDB stopped answering.
- Waits are the caller's (`wait_seconds`), never a session limit: a program may run for an hour
  between breakpoints.
- A session nobody has called a tool on for `--session-idle-timeout` (30 minutes) is stopped, and
  `qnx_status` and later calls say it ended for that reason.

### The `$_shell` guard

GDB 14 has a `$_shell(command)` convenience function, and it runs the command in the tools
container, where the SDP volume (and its license files) is mounted: through
`-data-evaluate-expression "$_shell(\"...\")"` it ran a command there **[tested]**. Every session
therefore starts by replacing it with a Python function of the same name that refuses:

```python
class QnxMacRefused(gdb.Function):
    def __init__(self, name):
        super().__init__(name)
        self.refused = name
    def invoke(self, *args):
        raise gdb.GdbError("$" + self.refused + " is turned off by qnx-mac's MCP server")
QnxMacRefused("_shell")
```

It is sent as one MI command, `-interpreter-exec console "python exec(<the source as a Python
literal>)"`, the whole console command quoted as an MI c-string by `mi::Command`. Sent that way, it
made the same `-data-evaluate-expression` fail with `^error,msg="$_shell is turned off by qnx-mac's
MCP server"` while other expressions still worked **[tested]**. If it fails, the session is stopped
with an error: no session runs without it. As defence in depth,
`qnx_debug_evaluate`, `qnx_debug_memory`, breakpoint conditions and locations are refused if they
contain `$_shell`. `qnx_debug_console` is the deliberate way around this, and is opt-in. GDB's
auto-load stays at its default safe path, so scripts in the program's directory don't run.

### Stopping a session

`qnx_debug_stop`, the idle timeout, `qnx_vm_stop` and shutdown all do this, with a 25-second budget:

1. If `running`: `-exec-interrupt`, wait up to 5 seconds for the stop.
2. Attach: `-target-detach`, so the process keeps running, as `qnx-mac debug --attach` leaves it.
   Launch: nothing here. On the qnx target the SDP's GDB detaches from a program it started when it
   exits, even with `confirm off` (`[Inferior 1 (pid N) detached]`, 5 of 5 sessions on QNX), so
   qnx-mac's `debug-input.pl` puts a `kill` of its own before the `-gdb-exit` (or the end of input),
   which GDB reads once the program has stopped (`[Inferior 1 (pid N) killed]`), and sends GDB no
   `SIGINT` once it has answered it. It does that only after an `-exec-run` (the server's), never for
   a process GDB attached to. The stop's `program` is what GDB says it did as it exits: `killed`
   for `[Inferior 1 (pid N) killed]`, and `detached` for `[Inferior 1 (pid N) detached]`, as when
   GDB had lost the program's threads and refused the kill (`Process N has no active threads!`,
   seen now and then in `tests/debug-stress.sh`); qnx-mac's teardown then ends the program on QNX
   (step 3). Without either line it is what the server asked for.
3. `-gdb-exit`, then close standard input. qnx-mac's teardown kills the container, closes the SSH
   connection that tells QNX to kill the program and `pdebug` and remove the session directory, and
   removes its work directory.
4. Wait up to 15 seconds for the child to exit (`cleanup: clean`). Otherwise `SIGTERM` to its
   process group (qnx-mac's trap runs the same teardown), wait 5 seconds, then `SIGKILL`
   (`cleanup: forced`; qnx-mac's watchdog and the next session's stale cleanup remove what is left).

A stopped or ended session stays in the table for 15 minutes as a record, so a late call gets "the
session ended: ..." rather than "unknown session".

### When things fail

| Event | What the model sees |
| --- | --- |
| The program exits | `state: exited`, `stop.reason: exited-normally` or `exited` with `exit_code`; resuming is refused ("start a new session") |
| The program is killed by a signal | `stop.reason: signal-received`, `signal` set; inspection works |
| GDB or qnx-mac dies | `state: ended`, `ended.exit_status` (134 or 139 when GDB crashed), the last lines of standard error; in-flight and queued calls get the same as a refusal |
| GDB stops answering | the session is stopped (above), the call says so |
| `qnx_vm_stop` | it stops the sessions first: `ended.reason: vm_stopped` |
| QEMU crashes or is killed | the session ends with `ended.reason: vm_gone`, and calls waiting on it are refused saying the VM went away. The server learns it from GDB (`Remote connection closed` for a running program, `putpkt: write failed` as the next command's error for a stopped one, as on real QNX) or, within 2 seconds, from the QEMU pid in the VM's state file, which each session checks. The stop skips `-exec-interrupt` and `-target-detach`: GDB can't reach the program any more, and on QNX an interrupt then crashed GDB. `-gdb-exit` and, if qnx-mac doesn't exit, `SIGTERM` (its trap needed 1 s on QNX) and `SIGKILL` end it within the stop budget; the session stops counting toward `--max-sessions` |
| The client cancels a wait | the wait ends, nothing else changes (see [Cancellation](#cancellation)) |
| The client disconnects or the server is killed | see [Shutdown](#shutdown-and-cleanup) |

## Concurrency, limits and safety

### Concurrency

- **VM**: one per `QNX_MAC_HOME`, enforced by qnx-mac's lock; the server adds nothing.
- **One-shot runs** (no persistent VM): one at a time, through a server mutex, so parallel calls
  queue instead of failing with "the VM is busy". At most 4 may queue; more are refused.
- **Runs in the persistent VM**: at most `--max-runs` (default 4) at once, the same as this repository's
  memory rule; more are refused with the limit named. Which of the two limits a run waits on is read
  from the persistent VM's state file (`state=running` and a live QEMU `pid`), without starting a
  process; qnx-mac's own lock still decides where the run goes.
- **Builds**: at most 2 at once (C++ compiles use a lot of memory), with 8 more waiting; beyond that
  they are refused.
- **Debug sessions**: at most `--max-sessions` (default 2): each is an emulated x86-64 GDB in a
  container.
- **Per session**: one MI command at a time, 8 queued.

### Limits

`limits.rs`, each a named constant used in code, schema ranges and docs:

| What | Limit | Why |
| --- | --- | --- |
| A tool call, whatever it waits on | 44 s, its own waits 42 s (`limits::CALL_DEADLINE`, `CALL_REPLY_MARGIN`) | Codex's, Zed's and Claude Desktop's 60-second limits |
| `memcheck` findings returned (`qnx_run`, each run of `qnx_cargo_test`) | 16 errors and leaks together, errors first, 8 frames per stack, `server_omitted` saying what was left out; under 32 KiB with QNX's long build paths in every frame (a unit test builds that case) | Claude Code's 25,000-token default, with the three streams' 48 KiB |
| Run output returned | 16 KiB per stream by default, 256 KiB at most: the first quarter and the last three quarters, cut at line ends, with `omitted_bytes` and a marker line where the gap is, the marker within the limit (also when the server cuts again, after invalid UTF-8 has grown as it was replaced: the audit saw 1,078 bytes for 1,024) | Claude Code's 25,000-token default |
| qnx-mac's JSON line read | 64 MiB, else the job fails "the program's output was too large" | a qnx-mac without `--max-output` prints all output in that line (see [Changes](#changes-to-binqnx-mac)); with it, the line is at most three times `max_output_bytes` and some |
| Build diagnostics | 64 KiB | |
| MI line | 1 MiB | |
| Program output per debug reply | 16 KiB; 256 KiB ring per session | |
| Values | 1 KiB per variable by default, 16 KiB per evaluation | |
| Memory read | 4,096 bytes | |
| Frames | 256 | |
| Arguments, files | 256 arguments of 4,096 bytes, 32 files, 32 start breakpoints | |
| Environment | 64 variables, 4,096 bytes per value | |
| Cargo fields | 64 features, 128 bytes per name | |
| Jobs kept | 32 finished, 15 minutes | |
| Traces | `max_mb` 1 to 512 (default 64; at most 384 with `ring`), `seconds` at most 600, 500 slices per query (default 200) | QNX holds the raw trace in the VM's 1 GB of RAM |
| System log (`qnx_log`) | 100 entries (default 50), messages cut to 512 bytes, at most 48 KiB of the entries' JSON (escapes included: the newest that fit), a wait of at most 40 s; a run's `log` the 50 newest entries within 16 KiB | Claude Code's 25,000-token default: without the size cap, 100 messages of control characters were 319,591 bytes of JSON (measured); a run's 16 KiB beside the streams' 48 KiB stays under it too |
| Session start | 180 s | copying, `pdebug`, the container and an emulated GDB |

### Paths

Every path from the client (a program, `files`, a core file on the Mac, build inputs and outputs,
`cwd`, a new project's directory) is checked in `paths.rs`:

1. Refuse control characters and NUL. Relative paths are resolved against the first root (for builds,
   against `cwd`).
2. Canonicalise (resolve `..` and symbolic links; for a build output that doesn't exist yet, its
   parent). The roots are canonicalised at start.
3. It must be inside a root. Within that, the same rules as `debug-sources.pl`: nothing inside the
   home directory's own dot-directories (`~/.ssh`, `~/.config`) or `~/Library`, and nothing in a
   dot-directory inside the root (`.git`), though a root may itself sit in one (a worktree in
   `.claude/worktrees`).
4. Pass the canonical path to qnx-mac.

Why: `files` are copied into the VM, where a program can print them back to the model, so an
unchecked path would let a model read any of the user's files through QNX. Source lines for stop
events are read only from roots and the target files. A path on QNX (a core file) must be absolute
and is passed through; qnx-mac quotes it.

### Build arguments

`qnx-mac build` passes its arguments to Clang, which can load plugins and read arbitrary files, so
`qnx_build` takes only an allowlist (`build_args.rs`):

- **Options without a value**: `-c`, `-S`, `-E`, `-M`, `-MM`, `-MD`, `-MMD`, `-g`, `-g0` to `-g3`,
  `-ggdb`, `-O0` to `-O3`, `-Os`, `-Oz`, `-Og`, `-pthread`, `-shared`, `-static`, `-pie`, `-no-pie`,
  `-w`, `-v`, `-pedantic`, `-pedantic-errors`, `-ansi`; `-std=<standard>`; `-W<warning>` except
  `-Wl,`, `-Wa,` and `-Wp,`; `-m<flag>` for `-mcpu=`, `-mtune=`, `-march=`, `-mno-outline-atomics`,
  `-moutline-atomics`.
- **`-f` options**, an allowlist too, since Clang keeps adding `-f` options that read or write files
  (`-fsanitize-coverage-allowlist=` printed a file's first line in the diagnostics):
  - as `-f<name>` and `-fno-<name>`: `exceptions`, `cxx-exceptions`, `rtti`, `unwind-tables`,
    `asynchronous-unwind-tables`, `threadsafe-statics`, `use-cxa-atexit`, `elide-constructors`,
    `sized-deallocation`, `aligned-allocation`, `char8_t`, `operator-names`, `signed-char`,
    `unsigned-char`, `short-enums`, `dollars-in-identifiers`, `common`, `builtin`, `freestanding`;
    `stack-protector`, `stack-protector-strong`, `stack-protector-all`, `stack-clash-protection`,
    `omit-frame-pointer`, `function-sections`, `data-sections`, `pic`, `PIC`, `pie`, `PIE`, `plt`,
    `semantic-interposition`, `visibility-inlines-hidden`, `lto`, `verbose-asm`; `strict-aliasing`,
    `strict-overflow`, `strict-enums`, `wrapv`, `trapv`, `inline`, `inline-functions`,
    `delete-null-pointer-checks`, `merge-all-constants`, `zero-initialized-in-bss`, `jump-tables`,
    `vectorize`, `slp-vectorize`, `unroll-loops`, `math-errno`, `fast-math`, `finite-math-only`,
    `unsafe-math-optimizations`, `associative-math`, `reciprocal-math`, `signed-zeros`,
    `trapping-math`, `honor-nans`, `honor-infinities`; `sanitize-address-use-after-scope`,
    `sanitize-minimal-runtime`, `sanitize-trap`, `sanitize-recover`, `sanitize-merge` (UBSan's
    settings bare, as qnx-clang takes them), `standalone-debug`, `limit-debug-info`,
    `eliminate-unused-debug-types`; `profile-instr-generate`, `coverage-mapping`,
    `profile-continuous` (source-based coverage, bare: `-fprofile-instr-generate=<file>` names a
    file and is refused, as qnx-clang refuses gcov's `--coverage`); `syntax-only`,
    `color-diagnostics`, `diagnostics-show-option`, `caret-diagnostics`, `show-column`,
    `show-source-location`;
  - `-fno-builtin-<function>` (letters, digits and `_`);
  - with a value: `-fvisibility=` (`default`, `hidden`, `protected`, `internal`),
    `-fdiagnostics-color=` (`always`, `never`, `auto`), `-flto=` (`thin`, `full`), `-ffp-contract=`
    (`fast`, `on`, `off`, `fast-honor-pragmas`), `-ftrivial-auto-var-init=` (`uninitialized`,
    `zero`, `pattern`), `-fprofile-update=` (`atomic`, `prefer-atomic`, `single`), `-finput-charset=` and `-fexec-charset=` (`UTF-8`); a whole number for
    `-fpack-struct=`, `-fmessage-length=`, `-ferror-limit=`, `-ftabstop=`, `-ftemplate-depth=`,
    `-ftemplate-backtrace-limit=`, `-fmacro-backtrace-limit=`, `-fconstexpr-depth=`,
    `-fconstexpr-steps=`, `-fbracket-depth=`; and for `-fsanitize=`, `-fno-sanitize=`,
    `-fsanitize-recover=`, `-fno-sanitize-recover=`, `-fsanitize-trap=`, `-fno-sanitize-trap=`, a
    comma-separated list of sanitizers (`address`, `hwaddress`, `thread`, `memory`, `leak`,
    `undefined`, `safe-stack`, `shadow-call-stack`, `pointer-compare`, `pointer-subtract`) and
    UBSan checks (`integer`, `nullability`, `alignment`, `bounds`, `null`, `shift`,
    `signed-integer-overflow`, `vptr` and the rest of Clang's list in `build_args.rs`), `all` too
    except for `-fsanitize=`. The allowlist says what may reach the driver, which decides the rest:
    qnx-clang takes UBSan's checks and refuses the sanitizers QNX has no runtime for (`address`,
    `thread`, `memory`, `leak`, `vptr`, `function`, ...) with the reason, which the build result's
    diagnostics carry.
- **Options with a value** (attached or as the next argument): `-D`, `-U` (any text);
  `-I`, `-isystem`, `-iquote`, `-L`, `-include`, `-MF`, `-o` (a path, checked as above);
  `-l` (a library name: letters, digits, `_`, `+`, `-`, `.`); `-x` (`c`, `c++`, `c-header`,
  `c++-header`, `none`); `-MT`, `-MQ` (any text).
- **Inputs**: any argument not starting with `-`, as a path inside the roots.
- Everything else is refused, naming the argument: `@file`, `-Xclang`, `-Xlinker`, `-Wl,`, `-B`,
  `--ld-path`, `-fuse-ld` in any form, `--config`, `-specs`, `--sysroot`, `-target`, `-load`, every
  `-f` option not listed (`-fsanitize-coverage*`, `-fplugin*`, `-fprofile-*`, `-fmodules*`,
  `-fstack-usage`, `-fsave-optimization-record`, `-f*-prefix-map=`, …) and any other option not
  listed. The refusal says that the `qnx-mac build` command itself takes any option, so a build that needs one
  is run with it in a terminal, outside MCP, and that a project with a Makefile or CMake is built
  with those tools (`qnx-mac env` puts the drivers on `PATH`).

### What the server refuses, in short

Paths outside the roots or in protected directories; build options off the allowlist; cargo
fields that aren't plain names, and any cargo option; `env` names QNX's shell can't set; debug
commands while the program runs; `$_shell` in expressions; more than the limits; root commands on
QNX and raw GDB commands unless turned on; and `qnx-mac setup` in any form, which no tool offers (it
needs the user's myQNX login).

## Cancellation

| Cancelled call | Effect |
| --- | --- |
| `qnx_run`, `qnx_build`, `qnx_vm_start` | Cancels the job: as `qnx_job_cancel`. The client has no job id yet, so stopping the work is the only thing that makes sense. |
| `qnx_job_wait`, `qnx_debug_wait` | Ends the wait only; the job or program goes on. |
| `qnx_debug_start` | Stops the session, as `qnx_debug_stop` does: the client has no session id yet. |
| `qnx_debug_resume` | Ends the wait only; the program keeps running. The model can wait again, interrupt or stop. |
| `qnx_debug_interrupt`, `qnx_debug_stop`, `qnx_job_cancel`, `qnx_vm_stop` | Ignored: stopping things halfway is worse than finishing. |
| An inspection command | The reply is dropped when it comes; the command already sent finishes in GDB. |
| `qnx_vm_shell` | Stops the local `ssh`, as its timeout does. |

rmcp sends no reply for a cancelled request, as the spec requires. Each row has a test.

## Shutdown and cleanup

Triggers: end of standard input (the client closed it, rmcp's `waiting()` returns), `SIGTERM`,
`SIGINT`, `SIGHUP`. All run `shutdown(deadline)` once, with a 10-second budget:

1. Stop accepting tool calls.
2. In parallel: every session gets `-gdb-exit`, then its standard input closed and `SIGTERM` to its
   process group (qnx-mac's trap tears it down); every job's qnx-mac gets `SIGTERM` to its group
   (qnx-mac stops the program on QNX or the boot, and removes its files).
3. Keep reading the children's output and wait for them to exit, until the budget is spent. Reading
   matters: a child's cleanup trap that writes to a closed pipe dies part-way **[tested]**.
4. Exit 0, or 1 if a child had to be left, at once: the runtime is shut down without waiting for
   its blocking threads, since rmcp's read of standard input, which a client that sent `SIGTERM`
   may keep open, never ends. Waiting for it (`shutdown_timeout`) had added a whole second after
   the cleanup, so that a server with a session exited 2.2 s after `SIGTERM` on real QNX, past
   Codex's `SIGKILL` at 2 s.

Because each child has its own process group, the client's `SIGKILL` of the server's group (Codex
sends it 2 seconds after `SIGTERM` **[source]**) doesn't reach them, and their own cleanup finishes.
If the server is killed outright without a `SIGTERM`, each session's standard input closes, which
`debug-input.pl` turns into an interrupt and GDB's exit, so the session tears itself down; a run
goes on until its `timeout_seconds`, which bounds it; a VM start finishes booting. Nothing is left
that qnx-mac's own stale cleanup doesn't remove. The persistent VM stays up in every case.

What "nothing left" means, checked by the end-to-end tests: no `qnx-mac-debug-*` container
(`docker ps`), no `pdebug` and no program of the session on QNX (`pidin`), no `/tmp/qnx-mac-*`
directory of a session on QNX, no `debug.*` or `run.*` directory in `$QNX_MAC_HOME/vm/persistent`,
no SSH forward or ssh process of a session on the Mac, and no QEMU other than the persistent VM's.

## Testing

### Unit tests (no processes)

- **MI parser**: every record kind; tokens; nested tuples and lists; repeated names; empty tuples and
  lists; every escape including octal and invalid UTF-8; `\r\n`; a line split across reads; the
  prompt with and without its space; garbage, which must be an error and never a panic (a `proptest`
  over random bytes and over records generated from a grammar, printed and parsed back). Fixtures:
  MI transcripts recorded from `tests/debug-tests.sh` programs on real QNX, with the user's home
  directory replaced by `/Users/user`, in `mcp/tests/mi/`. They contain no SDP file contents.
- **Command builder**: quoting of `"`, `\`, spaces and non-ASCII; refusal of a newline in an
  expression; the `$_shell` guard command matches the one tested in the spike.
- **State machine**: the start sequence for each mode; a stop for each reason; `exited`; a refused
  command while running; a queued command in stopped; the generation rule (a late `*stopped` doesn't
  end the next command; a stop from an evaluation is published); a command timeout leading to an
  interrupt and then to a broken session; GDB dying with a command in flight and three queued; the
  idle timeout; stopping from each state. Time is a parameter.
- **Jobs**: wait budgets, finishing during a wait, retention and expiry, cancellation of each kind.
- **Limits and truncation**: head and tail at line ends, UTF-8 boundaries, `omitted_bytes` exact.
- **Paths and build arguments**: each rule both ways (rust-style rule 29): a path accepted inside a
  root and refused outside; through a symbolic link; `..`; dot-directories; each allowed option and
  each refused one.
- **Schemas**: every tool's input and output schema has no `$ref`, an object at the root, a
  description on every property, and the tool list matches the table in this document (names,
  annotations, opt-in tools absent without their flags).
- **Goldens**: the Rust types parse every file in `mcp/tests/golden/` and keep every field.

### Integration tests against a fake qnx-mac

`mcp/tests/fake-qnx-mac` is a Perl script (as `tests/fake-docker` is a shell one) that the server is
pointed at with `--qnx-mac`. Behaviour is chosen per test through environment variables and files in
a temporary directory: `vm status` in each state; `run --json` with a given delay, status and output
size, writing a marker file when it gets `SIGTERM` and printing an interrupted result; `build --json`;
`doctor --json`; `cargo --json` (a build, compiler errors, qnx-mac's refusal, failing tests, a
test that prints 100,000 bytes); `run` and `cargo test` with `--memcheck`, answering with the
findings of the `run-persistent-memcheck` golden, of the `run-persistent-memcheck-crash` golden (a
crash librcheck caught) with `FAKE_MEMCHECK=crash`, or of 100 errors and 100 leaks of 20 frames with
`FAKE_MEMCHECK=many`, which the server must list in part; `vm serial` and `serial`, answering from the `serial-*.json`
goldens (a device named `/dev/cu.busy` is refused as taken, and `serial record` lasts
`FAKE_RECORD_SECONDS` and ends on `SIGTERM` with `stopped_by: "signal"`); `new`, answering from
the `new-*.json` goldens with the template, name and directory asked for (an unknown template is
refused); and `debug --interpreter mi2` with a scripted GDB/MI responder: prompt after a delay,
`-break-insert`, `-exec-run` with a stop later, `-exec-continue` with or without a stop,
`-exec-interrupt` with a `SIGINT` stop, an exit, dying mid-command, never answering, and reporting
how it ended (end of input, `SIGTERM`) in a marker file. These tests start the real binary and talk
to it with the MCP client below.

### MCP client test

`mcp/tests/client.rs` uses rmcp's `client` and `transport-child-process` features, so no downloaded
tool is needed. It starts the built binary (`env!("CARGO_BIN_EXE_qnx-mac-mcp")`) with the fake
qnx-mac and checks, in both lifecycles (`serve` for `initialize`, `serve_with_lifecycle(Discover)` for
2026-07-28):

- the tool list, schemas and annotations; opt-in tools only with their flags;
- each tool's happy path and refusals; structured content matching the output schema (validated
  with the schema itself in the test, using a small checker for the subset the schemas use);
- jobs: a run longer than `wait_seconds` returns `running`, then `qnx_job_wait` gets the result;
  progress notifications arrive during a wait;
- cancellation, each row of [the table](#cancellation), with the fake's marker proving the signal
  arrived, and the same call without cancellation completing;
- the skill: the capability, `skills/list` and `skills/get` against the files on disk (digests
  from `shasum`, sizes, the frontmatter read by the test itself), `resources/read`,
  `resources/directory/read`, −32602 for unknown URIs and for missing or unreadable parameters,
  a cursor refused by every list, only the skill's own files served (another skill, editors'
  leftovers), the last good copy kept when the skill breaks while the server runs (five ways) and
  a fix picked up, `"arguments": null` refused, the relative links, a skill edited while the
  server runs, and a server without the skill's folder or with a link inside it, which serves the
  tools alone and says why;
- shutdown: closing standard input stops the server within the budget and the fake debug and run
  record `SIGTERM` or end of input; `SIGTERM` to the server does the same; `SIGKILL` to the server
  leaves the fake debug seeing end of input; the server's own process group can be killed without
  touching the children's.

### End-to-end tests on real QNX

`mcp/tests/e2e.rs`, run with `QNX_MAC_MCP_E2E=1 cargo test --locked --test e2e --
--test-threads=1`, under a scratch `QNX_MAC_HOME` set up like `tests/vm-tests.sh`'s (links to the
image and target files), refusing to run if a VM is already up there. In a few minutes and with one
VM: `qnx_vm_start`; `qnx_build` and `qnx_run` of `tests/gonogo.c`; `qnx_run` of `tests/memerr.c`
with `memcheck: report` (the overrun found, with `write_past` in its stack) and of `tests/ubcheck.c`
built with `-fsanitize=undefined` (a `ubsan` report, through the SDP's `libubsan` that the run
installs); with `QNX_MAC_COVERAGE_SOURCES` (the profile runtime built in the scratch home from it),
`tests/coverage/covspike.c` built with coverage, `qnx_run` with `coverage` (one profile, complete,
10 functions of which 8 ran) and `qnx_coverage_report`, whose functions never run are
`covlib_unused` and `never_called`; a run longer than one wait; a cancelled run; `qnx_debug_start` on `tests/debug/threads.cpp` with a breakpoint, stack, variables,
evaluate, memory, step, finish, continue to exit; a pause of a running program; attach to a process
started with `qnx_vm_shell` (opt-in enabled for the test); a core file; `tests/forward-probe.c`
serving on QNX, `qnx_vm_forward_add`, a fetch from the test through the forward, and
`qnx_vm_forward_remove`, after which the port is closed; the `$_shell` guard; then the
leftover checks of [Shutdown](#shutdown-and-cleanup), each first shown to see the thing while it
exists; then the same after closing the server's input mid-session and after `SIGKILL`;
`qnx_vm_stop`. `AGENTS.md` lists it with the other real-QNX checks.

With `QNX_MAC_MCP_E2E_RECORD=<dir>` the server runs `mcp/tests/mi/record-qnx-mac` as its qnx-mac, a
relay that writes each debug session's MI lines, both ways and in order, with the Mac's paths
replaced. `mcp/tests/mi/*.mi` are six such sessions recorded on QNX 8.0 (a launch run to its end,
a pause, an attach, a core file, a refused `$_shell`, end of input); a parser test reads every line
GDB wrote in them. The test stops its scratch VM before it starts and when it ends, a panic
included.

### Testing in the clients

| Client | Check | Who |
| --- | --- | --- |
| Claude Code | `mcp/tests/clients/claude-code.sh`: `claude -p --strict-mcp-config --mcp-config` with the built server, asking for `qnx_status` and a build and run of `examples/hello`; checks the answer and the server's log. Uses the account's tokens, so it runs only when asked | worker, here |
| Codex | `mcp/tests/clients/codex.sh`: `install --client codex` into a scratch `CODEX_HOME`, then `codex mcp list --json` (no model); then `codex exec` with `-c` overrides as above (tokens, only when asked) | worker, here |
| install for every client | Rust tests of `install` against scratch copies of each file, including a file with comments (refused), an existing foreign `qnx-mac` entry (refused without `--force`) and an existing own entry (replaced) | worker, here |
| Claude Desktop | The launch test in [What the implementation worker prepares](#what-the-implementation-worker-prepares-for-claude-desktop), then [the trial](#trying-it-in-claude-desktop) | worker here; owner by hand |
| VS Code (Copilot), Zed | The checklist below | owner, by hand |

The owner's checklist, per client: run `qnx-mac mcp install --client <name>`; start the client from
the **Dock** (not a terminal), so `PATH` is launchd's; ask it to "check qnx-mac with qnx_doctor",
"start the QNX VM", "build examples/hello/hello.cpp and run it on QNX", "debug tests/debug/threads.cpp:
stop in worker, show the stack and locals, step twice, continue to the end"; then quit the client and
check `docker ps` shows no `qnx-mac-debug-` container and `qnx-mac vm shell -- pidin` shows no
`pdebug`. For Claude Desktop, follow [the trial](#trying-it-in-claude-desktop) instead.

## Changes to bin/qnx-mac

All done on `agent/mcp-impl`, after `agent/fix-vm` (merged through `agent/tools-merged`), whose
JSON keeps every field and adds statuses 129/130/143 with `"error":"interrupted..."` and the output
so far, which this design relies on for cancellation, and `active_sessions` to `vm stop`:

1. **`qnx-mac mcp build|serve|install`**, as in [Shipping](#shipping-and-installing), with the usage
   text, README (in its "Coding agents" section, then with the [Supported now and Future support
   lists](#client-support), which have since moved here, and Rust in Requirements) and `skills/qnx-mac/SKILL.md` (a pointer to the
   MCP server). The implementation worker writes the README part when the server ships.
   `.gitignore` gets `mcp/target/`.
2. **Bounded run output.** `run --json` keeps all of the program's output in Perl's memory and prints
   it in one line, so a program that prints gigabytes exhausts the Mac's memory (fix-vm since moved
   the output to files, but the line still holds all of it). Add `--max-output <bytes>` (keep the
   first quarter and the last three quarters of each of `output`, `stdout` and `stderr`, and add
   `output_omitted_bytes`, `stdout_omitted_bytes`, `stderr_omitted_bytes`); the server passes its
   `max_output_bytes`. New fields only, so nothing else changes. *Done*: each field is cut as it is
   read from its file, at line ends within 4 KiB of the cut and never inside a UTF-8 character,
   with the line `[… <n> bytes left out by qnx-mac run --max-output …]` where the rest was, all
   within `<bytes>` (at least 256); the three fields are present, 0 when nothing was cut,
   whenever the option is given. `RunResult.pm` does the cutting for both back ends, which get the
   limit in `QNX_MAC_RUN_MAX_OUTPUT`.
3. **Ignore `SIGPIPE` in cleanup traps** (`run_cleanup`, `vm_start_cleanup`, `debug_cleanup`, and the
   Perl helpers' exits): with standard output closed, bash stops part-way through an EXIT trap that
   writes to it **[tested]**, which would skip the rest of the cleanup. *Done*: each of the three
   traps and `vm start`'s signal trap (`vm_interrupted`, which writes the JSON result, and whose
   failed write no longer ends it through `set -e`) ignores `SIGPIPE` first, and `watch-console.pl`
   and `vm-run.pl` ignore it while they print the result. Today's traps write only at the end, so
   what SIGPIPE cost was the status: an interrupted run or `vm start` with its standard output
   closed ended 141 instead of 143. `tests/run-host.sh` checks each case; `vm_start_cleanup` and
   `debug_cleanup` write nothing on the paths it reaches, so theirs are guards. The helpers take
   SIGPIPE as an interrupt instead (the audit found that ignoring it while printing the result
   turned `run --json prog | true` into Perl's "Unable to flush stdout" and status 1): a run whose
   reader is gone ends with 141, at the first failed write without `--json`, with the program
   stopped, or once the result can't be printed with it. The server reads `run` through a pipe it
   keeps open, so it never sees 141.
4. **Golden JSON for the server's tests**: `tests/cli.sh` and `tests/run-host.sh` write the JSON of
   `doctor`, `build`, `run` (one-shot and persistent, each exit status class), `vm start`, `vm stop`
   and `vm status` (each state) to `mcp/tests/golden/<command>-<case>.json`, and fail if a file
   changes without being committed (`git diff --exit-code`). *Done* by `tests/mcp-golden.sh` instead
   ([Implementation decisions](#implementation-decisions), 15): 27 files, including `run
   --max-output` in both modes, cut and not, runs interrupted with 143, 130 and 129, and an
   interrupted `vm start`.
5. Nothing else: `qnx-mac debug --interpreter mi2` already does what the server needs.
6. **Later, for Rust** (with `qnx-mac cargo`): `run` and `debug` took `--env NAME=VALUE`, which
   `env` passes; `qnx-mac cargo --json` prints the summary that `qnx_cargo_build` and
   `qnx_cargo_test` read, whose goldens are `cargo-build`, `cargo-test` and `cargo-refused` (30
   files in all).
7. **Later, for memory checks** (`run --memcheck`, UBSan): `memcheck` and `ubsan` in `run --json`
   (null in the existing goldens), `memcheck` in `cargo --json`, `ubsan_check` on `core show`'s
   threads; the goldens `run-persistent-memcheck` and `cargo-test-memcheck`.

## Dependencies

| Crate | Version | Features | Why |
| --- | --- | --- | --- |
| `rmcp` | `=3.13.0` | `server`, `macros`, `transport-io`, `skills-fs` (no defaults) | the official SDK; `skills-fs` serves the skill |
| `tokio` | `1.54.1` | `rt-multi-thread`, `macros`, `process`, `io-util`, `io-std`, `time`, `signal`, `sync`, `fs` | children, pipes, timers, signals |
| `tokio-util` | `0.7.20` | none | `CancellationToken` (rmcp's own) |
| `serde` | `1.0.229` | `derive` | parameters, outputs, qnx-mac's JSON |
| `serde_json` | `1.0.154` | `preserve_order` | the same; `install` keeps the order of config files |
| `schemars` | `1.2.3` | none | the tool schemas, the version rmcp uses |
| `thiserror` | `2.0.21` | none | typed errors (rust-style rule 8) |
| `anyhow` | `1.0.104` | none | `main.rs` and `install` (rule 10) |
| `tracing` | `0.1.44` | none | logs to standard error |
| `tracing-subscriber` | `0.3.23` | `fmt`, `std` (no `env-filter`: the level is parsed by hand, without regex) | the log writer |
| `rustix` | `1.1.6` | `process` | `kill_process_group` with `SIGTERM` or `SIGKILL`, without `unsafe` |

Dev-dependencies: `rmcp` with `client` and `transport-child-process`; `tempfile` `3.27.0`;
`proptest` `1.12.0`.

Session and job ids are 32 random bits read from `/dev/urandom`, written as 8 hex digits: no crate is
needed for them.

Versions are today's newest. All of them, with these features, built in one spike with Rust 1.99.1
and 1.92, passed clippy under the lint table, and did their job there: logs on standard error,
`kill_process_group` delivering `SIGTERM` to a child's group, `preserve_order` keeping key order
**[tested]**.

## Implementation decisions

Decided while implementing, where this design was silent or turned out wrong; each is also changed
in place above.

1. **Schemas are generated with every nested type in place** (`SchemaSettings::inline_subschemas`),
   rather than by marking each type `#[schemars(inline)]`: a type someone forgets to mark would
   otherwise add a `$ref`. rust-style rule 16 says so now; the schema test still walks every schema.
2. **The `-f` allowlist is stricter**: the design's list missed options that write or read files
   anywhere (`-foptimization-record-file=`, `-fsanitize-ignorelist=`, `-fmodule-map-file=`), so any
   `-f` value holding a path is refused too, as Clang keeps adding such options.
3. **Which limit a run waits on** (one-shot or persistent) is read from the persistent VM's state
   file instead of a `vm status` call, which would cost an SSH round trip per run.
4. **`starting` ends when the program is started**, not at its first stop, so the 180-second start
   deadline doesn't end a program that runs longer than that to its first breakpoint, and a program
   running to its first stop can be interrupted.
5. **Output that is cut gets a marker line** where the gap is, besides `omitted_bytes`.
6. **Builds queue**, two at a time with eight waiting, rather than being refused at once.
7. **A cancelled job that ended before qnx-mac reported anything** (a SIGTERM before its traps were
   set) is `cancelled` with an `error` saying so, not a failed operation; the client tests found
   this race.
8. **`qnx_debug_interrupt` on a program that isn't running** returns its state instead of a refusal,
   and `qnx_debug_resume` refuses a `location` for anything but `until`.
9. **Watchpoints** get their condition and ignore count through `-break-condition` and
   `-break-after`; one whose condition GDB refuses is deleted again, and a watchpoint can't be
   temporary or limited to a thread.
10. **Every debug tool's reply carries the session's state**, its own fields next to it, so that
    no program output between calls is lost.
11. **`qnx-mac mcp build` names its target directory** (`QNX_MAC_MCP_TARGET`, default `mcp/target`),
    so that a `CARGO_TARGET_DIR` set elsewhere doesn't hide the binary from `serve`.
12. **`install --client claude-code`** reads Claude Code's user configuration (`~/.claude.json`, or
    under `CLAUDE_CONFIG_DIR`) to tell its own entry from another, since `claude mcp add-json` refuses
    a name that exists: it removes its own entry and adds it again.
13. **rmcp's own log lines** (each request it receives, by method and id; its parameters only at
    `trace`, since rmcp 3.13.0) are shown only at `QNX_MAC_MCP_LOG=debug`;
    the start-up report and the server's events are at `info`. The protocol is logged when the
    client connects, since it isn't known at start.
14. **`_meta["anthropic/maxResultSizeChars"]` is 500,000** on `qnx_run`, `qnx_job_wait`,
    `qnx_job_cancel` and `qnx_vm_shell`, so that Claude Code shows a long result instead of saving
    it to a file.
15. **The goldens are written by a new script, `tests/mcp-golden.sh`**, rather than by
    `tests/cli.sh` and `tests/run-host.sh`, which were being changed on another branch; it copies
    `tests/run-host.sh`'s fakes. `qnx-mac mcp` is tested by `tests/mcp-cli.sh`.
16. **`run --max-output` cuts within the limit, marker line included**, so the server, which
    passes its own `max_output_bytes`, gets text it needn't cut again, and the marker it shows is
    qnx-mac's. Only when invalid UTF-8 makes the text longer (each bad byte becomes three bytes of
    U+FFFD) does the server cut again, with its own marker, and `omitted_bytes` adds the two.
17. **`--max-output` is at least 256**, room for the marker and some output on each side; its three
    `*_omitted_bytes` fields are present, 0 when nothing was cut, whenever it is given; the two
    back ends get it in `QNX_MAC_RUN_MAX_OUTPUT` rather than as one more positional argument.
18. **The Perl helpers ignore `SIGPIPE` only while they print the result**: a one-shot run whose
    output nobody reads still ends at its first write to the closed pipe, as before, and qnx-mac
    then reports it as its helper's failure.
19. **`qnx_vm_stop` reports `active_sessions`**, qnx-mac's count of the runs and debug sessions that
    stopping the VM ended, which fix-vm added to `vm stop --json`.
20. **Claude Desktop's launch test uses the environment the app passes on**, read from the app
    (`HOME`, `LOGNAME`, `PATH`, `SHELL`, `USER`), rather than everything launchd gives an app.
21. **An interrupt that doesn't stop the program is a failed operation** with the state and a new
    `note` field saying to call `qnx_debug_stop`, for the case fix-vscode found: after
    `-break-delete` and `-exec-continue` in a two-thread program, no `*stopped` came for 120 s.
    `qnx_debug_stop` still ends such a session within its 25 seconds (the client test
    `a_program_that_never_stops_is_reported_and_its_session_still_ends_in_time`), and a session
    nobody uses ends after its idle timeout.

## Decisions to confirm

The design picks these; the owner may want them otherwise.

1. **Tool names carry a `qnx_` prefix** although clients add the server's name (`mcp__qnx-mac__qnx_run`).
   Without it, names like `run` and `build` mean nothing in clients that list tools by name.
2. **No resources or prompts** in the first version (see [Features](#features)).
3. **Jobs instead of the tasks extension**, so long work works in every client the same way.
4. **The VM keeps running after the client exits.** It is persistent by design; a
   `--stop-vm-on-exit` option would be easy to add.
5. **Paths limited to roots**, by default the client's working directory. A Claude Desktop user must
   give `--root` at install time.
6. **A build-argument allowlist**, so `qnx_build` is for single programs; Makefile and CMake projects
   are built outside MCP.
7. **`qnx_vm_processes` uses the root shell internally** without the opt-in, with a fixed command.
8. **Built from source with cargo**, adding Rust 1.92 to the requirements for MCP users; no release
   binary or `.mcpb` bundle yet.
9. **`install` doesn't edit Zed's settings** and doesn't write Codex project files; it prints them.
10. **Runs in the persistent VM capped at 4 and sessions at 2** by default.

## Known limits

Gaps in rmcp 3.13.0's handling of JSON-RPC, seen with the server binary on standard input (each
`printf` is followed by a 2-second pause before the input closes, so that the server can answer;
`$Q` is `bin/qnx-mac` or `mcp/tests/fake-qnx-mac`). The server can't work around them without
taking over rmcp's transport, which it doesn't. Nothing is filed upstream from here. None matters to
the clients in [The clients](#the-clients), which send valid JSON-RPC and start with `initialize`
or a request.

rmcp 3.9.0 also ended the server when a notification came before anything else (a
`notifications/cancelled` before `server/discover`); 3.13.0 answers what follows **[tested]**.

1. **Malformed JSON gets no reply.** JSON-RPC 2.0 asks for a −32700 parse error with `"id": null`;
   rmcp drops the line and goes on:

   ```sh
   printf '%s\n' 'not json' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25",
     "capabilities":{},"clientInfo":{"name":"t","version":"1"}}}' | qnx-mac-mcp serve --qnx-mac "$Q"
   # only the initialize result, for id 1
   ```

2. **An "invalid request" reply has no `id`**, though the request had one that could be read:

   ```sh
   printf '%s\n' '{"jsonrpc":"2.0","id":7,"method":42}' | qnx-mac-mcp serve --qnx-mac "$Q"
   # {"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid request"}}   (no "id":7)
   ```

## Not verified

As of 2026-11-12. On real QNX 8.0 in the persistent VM, these pass:
- the end-to-end test (135 seconds), which now also checks a missing and a held attach, a memory
  read at an address starting with `-`, the exit 0.75 s after `SIGTERM` with a session open, and
  `kill -9` of QEMU under a running and a stopped session (both ended as `vm_gone` in 16 s, with
  no container left);
- `tests/vm-tests.sh`, `tests/target-tests.sh`, `tests/debug-tests.sh`, and
  `mcp/tests/clients/claude-code.sh --run` and `codex.sh`.

Checked by hand on QNX's GDB:
- which commands take `--`;
- `-break-delete 99` answering `^done`;
- a partial memory read;
- `run`'s status 141 and its output without a final newline, in both modes.

Not verified yet:

- the GDB/MI behaviour of `-exec-until`, `-var-set-format` (a hexadecimal evaluation) and
  `-stack-info-depth` (more frames than `max_frames`) against `pdebug`: the end-to-end test doesn't
  reach them, so only the fake, which answers as the GDB manual says, does (`-break-watch` was set
  by hand on QNX, and stopped nothing that was checked);
- `run --max-output` on real QNX: the server always passes it and the end-to-end runs used it, but
  only `tests/run-host.sh`'s fakes produce output long enough to be cut;
- Claude Desktop in the app: its protocol version, 60-second limit and environment are read from
  its bundled code (5.1231.2), and the launch test starts the server as that code would, but only
  the owner's trial runs it in the app.

From the design:

- Claude Desktop's protocol version, tool-call time limit and environment, now read from the app
  (see [The clients](#the-clients)); the trial settles them. (Cursor's 40-tool limit and time
  limit, for later, come from its forum.)
- VS Code's Copilot agent: its protocol version and time limit, and that it reads
  `~/.copilot/mcp-config.json` and starts project servers in the workspace directory, are from its
  documentation only.
- That clients other than Claude Code start project-scope servers in the project directory.
- How long a debug session takes to start (the 180-second budget is a guess with margin), and the
  GDB/MI behaviour of `-exec-until`, `-exec-finish`'s `return_value`, `-break-watch` and
  `-data-read-memory-bytes` against `pdebug`: the repository's tests cover breakpoints, run, stops,
  frames, variables, `-exec-next`, pauses and exit, not these.
- `pidin -F '%a %A'` output beyond what qnx-mac's cleanup relies on (a pid and the arguments per line).
