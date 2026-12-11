# The Agent Skill: references, and `qnx-mac skill install`

Status: implemented on 2026-11-17. Size: **small** (a Perl helper, a test script, the skill split
into references, docs).

`skills/qnx-mac` teaches a coding agent to use qnx-mac. Two problems: its `SKILL.md` had grown to 509
lines and 39 KB, over the Agent Skills guidance of under 500 lines and 5,000 tokens, with every
feature's detail loaded on every task; and the README told people to install it with `ln -s` and
`mkdir -p` by hand, with nothing for Claude Desktop.

## Sources and labels

- **[tested]**: run on this Mac on 2026-11-17 (macOS 27.2, Codex CLI 0.167.2), in scratch home
  directories.
- **[docs]**: the [Agent Skills specification](https://agentskills.io/specification) and
  [best practices](https://agentskills.io/skill-creation/best-practices); OpenAI's
  [Build skills](https://learn.chatgpt.com/docs/build-skills) page (where the Codex docs lead);
  Claude's help pages [How to create custom skills](https://support.claude.com/en/articles/12512198-how-to-create-custom-skills)
  and [Use skills in Claude](https://support.claude.com/en/articles/12512180-use-skills-in-claude),
  all read on 2026-11-17.

## The skill's layout

`SKILL.md` keeps what an agent needs on every task: the frontmatter, finding the CLI, the setup
check, building, running and the run's JSON, the exit statuses, how a run works, and a table of the
references with when to read each. Each feature's detail moved into `references/<topic>.md`, one level
deep, grouped by what an agent loads together. Most moved unchanged, but three gained text that
`SKILL.md` never had, taken from `bin/qnx-mac`'s usage and the README and checked against them:
`log.md` a table of `qnx-mac log`'s options, more examples and its exit statuses; `editor.md` the
options `--headers`, `--zed` and `--program`; `rust.md` the `run` options that `qnx-mac cargo` passes
on, Rust tests under the heap checker, and `--print-config`.

| Reference | What |
| --- | --- |
| `rust.md` | `qnx-mac cargo`, its JSON, Rust tests under the heap checker |
| `debug-and-cores.md` | `qnx-mac debug`, and a crash's core file (`core show`, `core debug`): a crash leads to both |
| `memcheck.md` | `run --memcheck` and UBSan, with the `memcheck` and `ubsan` fields |
| `log.md` | `run --log` and `qnx-mac log` |
| `trace.md` | `qnx-mac trace` |
| `forward.md` | `qnx-mac vm forward` |
| `serial.md` | `qnx-mac vm serial` and recordings |
| `cmake-and-templates.md` | The CMake toolchain file and `qnx-mac new`: a new project is a CMake project |
| `editor.md` | `qnx-mac editor` and clangd's false errors |
| `mcp.md` | The MCP tools, for a client that has them instead of a shell |

Gotchas an agent would trip on before it knew to look (refused flags, `qnx-ar`, strict standards,
the editor's false errors) stay in `SKILL.md`, as the best practices advise. The run result's
`memcheck` and `log` rows keep one line each there, pointing at their reference. The check that
nothing was lost compared the old file with the new set by script: every backtick span (476), flag
(91), `qnx-mac` command (48) and code-block line (46) is in the new files, and of 248 sentences the
only ones not found verbatim are the three cross-references ("see ... below") that became links.

**[tested]** The old frontmatter wasn't valid: its description had 1115 characters, over the
specification's 1024, and its `` `qnx-mac new`: resource manager`` holds a `: ` that makes a strict
YAML parser (Ruby's) reject the frontmatter, though Claude Code's accepts it. The description now has
1020 characters, without `: `; it gained the crash, heap-checker and UBSan triggers and lost
`qnx-ar`, "natively" and `run --log` (`qnx-mac log` stays), which a later change added back, with
"kernel event traces", still at 1020 characters. Claude's help page gives 200 characters as the
description's maximum **[docs]**; the specification and Claude's own skill validator say 1024, and an
upload of this zip to claude.ai wasn't tried. So the zip carries a description of its own, 179
characters, in `share/qnx-mac/skill-zip-description.txt`: outside the skill's folder, so that it is
neither zipped as a file nor read as part of the skill, and written into the zipped `SKILL.md` only.
Claude Code and Codex, which read the folder through the links, keep the full description.

## Where agents read user skills

- **Claude Code**: `~/.claude/skills/<name>/SKILL.md`.
- **Codex** **[docs]**: the user scope is `$HOME/.agents/skills`, besides each repository's
  `.agents/skills` up to its root, `/etc/codex/skills` and its bundled skills; it follows symbolic
  links. **[tested]** The installed Codex CLI 0.167.2 has no `skills` subcommand
  (`codex --help`); its binary names the roots `user-agent-skills` (`.agents/skills`) and
  `codex-home-skills` (`$CODEX_HOME/skills`, by default `~/.codex/skills`, where its own
  `skill-installer` puts skills and its bundled ones live under `.system/`). The documentation names
  only `~/.agents/skills`, so that is where `--codex` links; nothing is written in `~/.codex`.
  **[tested]** With `HOME` and `CODEX_HOME` set to scratch directories, after
  `qnx-mac skill install --codex`, `codex debug prompt-input hello` lists the skill, its description and
  `qnx-mac/SKILL.md` under `~/.agents/skills`: Codex reads it through the link.
- **Other Agent Skills tools**: `~/.agents/skills` is the specification's shared user folder, so
  `--agents` is the same target as `--codex`.
- **Claude Desktop and claude.ai** **[docs]**: no skills folder. Claude Desktop 19.9903.1 moved the
  upload to Plugins → Add → Upload plugin, which takes "a skill from a .skill, .zip, or .md file" and
  adds it as a plugin of its own (named "Qnx mac", with a `.claude-plugin/plugin.json` it writes)
  **[tested: 2026-12-11, `qnx-mac.zip` uploaded and a test chat used the MCP server's `qnx_status`]**.
  Before that, Customize → Skills, **+**, **Create skill**, **Upload a skill** took a ZIP "containing
  your skill folder", whose name matches the skill's: `qnx-mac.zip` holding `qnx-mac/SKILL.md` and
  `qnx-mac/references/`, never the files at the zip's top. Skills there need code execution, so they run in Claude's sandbox, not on the Mac. Only
  Claude Desktop reaches the Mac, through a local MCP server or desktop extension: there the skill
  uses qnx-mac's MCP server (`qnx-mac mcp install --client claude-desktop`), which
  `references/mcp.md` describes. claude.ai in a browser can't reach a local stdio MCP server, so there
  the skill can explain and write code but not build or run it. That much is from the docs; an
  uploaded skill using the MCP server in Claude Desktop wasn't tried.

## The command

```sh
qnx-mac skill install [--claude] [--codex | --agents] [--zip <file>] [--force] [--json]
qnx-mac skill uninstall [--claude] [--codex | --agents] [--json]
qnx-mac skill status [--json]
```

`libexec/qnx-mac/skill-install.pl` does the work, with only macOS's Perl, `zip` and `unzip`.

**A link per target.** Each link is a symbolic link to the real path of this checkout's
`skills/qnx-mac`, so that the skill follows `git pull` and stays one copy. Before acting, each path
is inspected: `absent`, `linked` (it leads to this checkout's skill, whatever the link's text, as a
link to the repository's `.claude/skills/qnx-mac` does), `broken` (a link to nothing), `other` (a
link to something else) or `not_a_link` (a directory or file).

| State | `install` | `install --force` | `uninstall` |
| --- | --- | --- | --- |
| `absent` | makes the skills folder if needed, then the link | same | nothing |
| `linked` | nothing (`changed` false) | nothing | removes the link |
| `other`, `broken` | refuses, says where it leads | replaces the link (a new link renamed over it; what it led to is untouched), `previous` says where it led | leaves it, with a note |
| `not_a_link` | refuses: never replaced | refuses | leaves it |

A skills folder that is itself a link (to a dotfiles repository) is used through it, never
replaced. If it leads to this checkout's `skills/`, the skill counts as installed, and `uninstall`
says to remove that link by hand rather than touch the checkout.

**The zip.** `--zip <file>` holds only the skill's own files, `SKILL.md` and `references/*.md`,
named one by one: whatever else gathers in the folder (`.DS_Store`, an editor's backup, a zip
written there) stays out. That list rather than `git ls-files`, because it works the same in a copy
without `.git` (a release, the Homebrew layout) and takes a reference being written before it is
committed; `tests/skill.sh` checks that it equals what git tracks, so a new kind of file in the skill
fails a test rather than being left out silently. A symbolic link anywhere in the skill's folder is
refused, since the zip would hold what it leads to, and so is a path inside the folder, where the
zip would become part of the skill. The files are copied into a temporary folder, `SKILL.md` with the
short description in place of its own, each keeping its source's time so that the same skill gives
the same bytes, and zipped from there with `zip -X` (no extended attributes; `ZIPOPT` unset), so
every entry starts with `qnx-mac/`. A directory gets `qnx-mac.zip`; a missing folder is an error,
not created. It is written to a temporary file beside the target and renamed over it, so an
interrupted run leaves the old file. An existing zip of this skill, with exactly the entries `--zip`
would write and a `SKILL.md` named `qnx-mac`, is replaced (its text may be older); one with the same
bytes is left as it is (`changed` false); any other file needs `--force`, an older qnx-mac's zip
with other references and another skill's zip of a `qnx-mac/` folder included, as a directory at a
link's path is never replaced. `--zip` takes no value that starts with `-`, so that
`--zip --json` can't write a file named `--json`. The result's `note` says that the zip is a copy
that doesn't update itself.

**Errors.** `skill` runs before `config.sh`, whose `QNX_MAC_HOME` needs `HOME`, so that an unset
`HOME` gets the helper's own error (as JSON with `--json`); a relative `HOME`, one that doesn't
exist and one that is a file each get theirs. An option before the command (`skill --json install`)
is a usage error, as it is for `vm`, `core` and `vm forward`, which says where it goes, as JSON when
`--json` was given. A path the helper can't look at is `unknown`, with that target's `ok` false and
exit status 1.

**Results.** Each target is done whatever happened to the others. `--json` prints one object: `ok`,
`command`, `skill`, and `targets`, each with `target` (`claude`, `agents` or `zip`), `path`, `ok`,
`state` (`linked`, `absent`, `other`, `broken`, `not_a_link` or `unknown`; the zip's `written`,
`absent` or `other`), `changed`, `error` and `note`; a link's `link_target` and `previous`; the zip's
`replaced`, `bytes` and `files`. The exit status is 0, 1 when a target was refused or failed, 2 for a usage
error, like `vm forward` and `log`.

**The MCP server's copy.** The MCP server serves the same skill to clients that load skills from
servers (Claude Code 2.1.331 and later, [mcp.md](../mcp.md#the-skill-over-mcp)), and Claude Code
then lists the skill twice if the link is there too, `qnx-mac` and `<server>:qnx-mac`, since
SEP-2640 forbids a host to hide either. A server counts when its entry runs a
`<checkout>/bin/qnx-mac` as `mcp serve`, of this checkout or of another whose server serves skills
(it has `mcp/src/skills.rs` and the skill). `status` gives the Claude Code target `mcp_server`, the
first such entry that Claude Code uses when started in the current directory, or null, and
`mcp_servers_unused`, the others with the reason Claude Code won't use them. What Claude Code uses
follows its documentation (code.claude.com/docs/en/mcp, "Scope hierarchy and precedence", "Disable
a server without removing it", "Project server approvals and workspace trust", and the settings
reference's `disabledMcpjsonServers`, `enabledMcpjsonServers` and `enableAllProjectMcpServers`, read
2026-12-10):

- Three scopes, by name, the whole entry from the first: local
  (`projects.<root>.mcpServers` in `~/.claude.json`, or in `$CLAUDE_CONFIG_DIR/.claude.json`), then
  project (`.mcp.json`), then user (`mcpServers` in that file). A serving entry below one of the
  same name that doesn't serve is unused; below one that serves too, it is the same server, not
  listed. A `.mcp.json` entry hides the user scope's only once approved: a pending or rejected one
  hides nothing, so the user entry of that name is the one used.
- `projects.<root>.disabledMcpServers`, which `/mcp`'s toggle writes, turns a server off. Its
  documentation names user-configured servers; `status` applies it to every scope, so that it
  never says a server is used when it may not be. A local entry turned off still hides the user
  scope's.
- A `.mcp.json` server named in `disabledMcpjsonServers` in any settings file (the user's
  `settings.json` in `~/.claude` or `$CLAUDE_CONFIG_DIR`, or one of the project's below) is
  rejected. Otherwise it is used only once approved, by `enabledMcpjsonServers` or
  `enableAllProjectMcpServers`: in the user's settings, or in the project's once it is trusted,
  since an untrusted folder can't approve its own servers.

Where Claude Code looks for those, for the folder it is started in, isn't in its documentation, and
was checked with `claude mcp get` (Claude Code 2.1.345, 2026-12-10) in scratch homes, with git
repositories, a linked worktree, nested `.mcp.json` files and every placement of trust and approval
in 39 cases, all of which `status` now answers as Claude Code does:

- `<root>`, which keys the local servers and `disabledMcpServers`, is the top of the main checkout
  in a git working tree, a linked worktree's too (its `.git` file's `gitdir`, then that directory's
  `commondir`), and the folder itself outside one. So a local entry keyed by a subfolder or by a
  linked worktree's own top is never used there.
- The `.mcp.json` files are the folder's and every parent's, up to `/`, the nearest first for each
  name; one that isn't JSON is skipped.
- The project is trusted when `projects.<directory>.hasTrustDialogAccepted` is true for `<root>`,
  for the folder, or for a parent of it up to the top of its git working tree (outside one, only the
  folder itself).
- The project's settings are the folder's `.claude/settings.json`, and the
  `.claude/settings.local.json` of the folder and of `<root>`; a `<root>`'s `.claude/settings.json`
  doesn't count from a subfolder.

`status` looks in the same places, so it can be run from any folder of a project: what it reports is
what Claude Code started there would use. Not read: managed settings and policies, plugins and
claude.ai connectors (which match servers by endpoint, not name), `--mcp-config` and
`--strict-mcp-config`. It only reads those files: `claude mcp get` would start every server.

`~/.claude.json` holds every project Claude Code has opened and can be tens of MB, which `JSON::PP`
took 16 s to read whole at 62 MB; `status` scans it for the members it needs (`mcpServers` and the
projects of `<root>`, the folder and its parents in the working tree), skipping the others' values
without decoding them, and decodes only those (1.7 s at 62 MB, which `tests/skill.sh` bounds at
5 s). Perl ends a repeated group such as `(?:[^"\\]++|\\.)*+` after 65,534 repeats without failing
the match, so each pattern of the scan is repeated until it reaches the end JSON gives (a closing
quote or bracket) or stops moving, and a string one pass couldn't finish is read by a loop of its
own: a string of 100,000 escapes or a list of 40,000 items no longer stops the scan short. Should
the scan still fail, the whole file is decoded, so that a scan that gave up never reports no server.

With a server that Claude Code uses, the target's `note` says that the link isn't needed (no link),
or that Claude Code lists the skill twice and `uninstall --claude` keeps the server's (a link),
except for `claude -p` and cloud sessions, which don't load a server's skills; with only unused
ones, it names each and why. `install` writes what it wrote before: a person who uses `claude -p`
keeps the link.

## Decisions

- **The default target**, with no flag: both links. They cost nothing where the tool isn't installed,
  and the README already told people to make both. The zip only when asked: it is a file the person
  must upload, and it goes stale.
- **`--codex` and `--agents` are one target**, `~/.agents/skills`, the folder Codex documents, not
  `~/.codex/skills`.
- **Never a copy for the links.** A copy would go stale like the zip; a link follows the checkout.
- **`--force` replaces links only.** A directory or file named `qnx-mac` may be another skill or the
  person's edited copy; deleting it is the person's call.
- **`uninstall`** rather than `install --remove`, with `status` beside it, as `vm forward` has
  `add`, `list` and `rm`. It never takes `--zip` (an uploaded zip is removed in Claude) or `--force`.
- **`status` reports the MCP server's copy, `install` doesn't refuse for it.** Two copies are
  harmless and `claude -p` needs the link; the person chooses, with what `status` tells them.
- **No `--print`** (unlike `mcp install`): `status` shows what is there, and `install` says what it
  did.
- **Installed layout.** The Homebrew design ([install.md](install.md)) moves the skill to
  `share/qnx-mac/skills`; when it is built, the links should name Homebrew's `opt` path, not the
  versioned Cellar path that `brew cleanup` removes.

## Tests

`tests/skill.sh` (a few seconds) runs every case with `HOME` set to a scratch directory and a plain
environment, and checks at its end that the person's `~/.claude/skills`, `~/.agents/skills` and
`~/.codex/skills` list the same entries as at its start. It checks the frontmatter against the
specification (name, 1024 characters, no angle brackets, the allowed keys, valid YAML with Python's
PyYAML, else Ruby's, else a check of its own), the triggers the description must name, that
`SKILL.md` stays under 500 lines, names every reference, and that every link in the skill resolves;
then each row of the table above, `uninstall` of one target keeping the other, a link above the skill
kept, `status` creating nothing and reporting `unknown`, `status`'s `mcp_server` at each scope, under
`CLAUDE_CONFIG_DIR`, and none for another program, an entry that runs `mcp install`, a checkout whose
server predates the skill or a file that isn't JSON; each reason a server goes unused (a local entry
of the same name, `disabledMcpServers`, a `.mcp.json` server not approved, approved only by an
untrusted project, or rejected), a user entry used under a pending or rejected `.mcp.json` one and
hidden by an approved one or a local one turned off, a subfolder of a git working tree (its top's
local servers, a parent's `.mcp.json` and a nearer one's entry first, trust from a parent, which
settings files count) and of a linked worktree (the main checkout's local servers), a 62 MB
`~/.claude.json` read in under 5 seconds, valid JSON that one pass of a repeated Perl pattern can't
get through before the server (a string of 100,000 escapes, lists and objects of 40,000 members,
40,000 other projects), in a 62 MB file in under 5 seconds too,
the skill's size within Claude Code's limits for a server's skill, a skills folder that can't be
made, one that is a link, the zip's layout and contents (unzipped and compared with the skill and with what git
tracks), its short description (at most 200 characters, valid YAML) while the links keep the full
one, its idempotence and refusals (an unrelated zip, another `qnx-mac` zip with other files or
another name, a symbolic link, a path inside the skill), a copy of the skill with `.DS_Store`,
backups and a zip in it, usage errors, and a `HOME` that is unset, relative, missing or a file, each
run under the test's own folder. Run against `main`, 44 of the first version's 51 cases failed (the
7 others are guards, such as the person's folders being unchanged). Each of 17 mutations of the
helper, `bin/qnx-mac` and the description (among them the audit's M5, M7, M9, M11, M12 and M19)
fails at least one case.

## Not verified

- Uploading the zip to Claude Desktop or claude.ai, and the description's length limit there.
