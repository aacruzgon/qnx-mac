# Installing, updating and removing qnx-mac

Status: **implemented** (December 2026), with the owner's choices: a separate tap
`aacruzgon/homebrew-qnx-mac`, no `qnx-mac update`, builds from source with no bottles, `qnx-mac
uninstall`, first version 0.1.0. [As implemented](#as-implemented) says what differs from the
design below, which is kept as it was written (at `ad2be77`).

Today you clone the repository and run `bin/qnx-mac`. That is fine for a developer and awkward for
everyone else: the README's quick start starts with `git clone`, nothing says which version you have,
and nothing says how to remove the 6 GB qnx-mac leaves behind. This design adds a Homebrew tap,
versions and releases, and an `uninstall`, and argues against a `qnx-mac update`.

## Contents

- [As implemented](#as-implemented)
- [Sources and labels](#sources-and-labels)
- [What assumes a checkout](#what-assumes-a-checkout)
- [The layout spike](#the-layout-spike)
- [The Homebrew formula](#the-homebrew-formula)
- [The tap, private or public](#the-tap-private-or-public)
- [Versions and releases](#versions-and-releases)
- [Updating: no `qnx-mac update`](#updating-no-qnx-mac-update)
- [Uninstalling](#uninstalling)
- [Implementation](#implementation)
- [Tests](#tests)
- [Documentation changes](#documentation-changes)
- [Risks](#risks)
- [Decisions for the owner](#decisions-for-the-owner)
- [Not verified](#not-verified)

## As implemented

- **Layout.** `libexec/qnx-mac/layout.sh` (sourced by `config.sh`, and by `bin/qnx-mac` before it)
  holds `QNX_MAC_STABLE_ROOT`, `QNX_MAC_CONTAINER_DIR` and `QNX_MAC_SKILL_DIR`; none is read from the
  environment. A stable root is used only when it holds a `bin/qnx-mac`. Besides `editor`, `env` and
  `mcp install`, the writers the design missed use it too: `new`'s `cmake/qnx-mac.local.cmake`,
  `skill install`'s links, and the drivers' `-isystem` for qnx-mac's headers (in `.clangd` through
  `--print-compile-flags`, and in `-MD` dependency files). The MCP server keeps `--qnx-mac` as given
  (it took the real path, which is the Cellar's), finds the skill in `share/qnx-mac/skills`, and
  qnx_doctor's `mcp-binary` is `ok` for the installed server. `install.conf` also has
  `QNX_MAC_VERSION`, Homebrew's version, so that `--HEAD` says `HEAD-<commit>`.
- **Versions.** Before the first tag a checkout says `0.1.0-g<commit>`; `version --json` also has
  `release` (the `VERSION` file) and `dirty`.
- **Tools image label.** `qnx-mac.context` is the SHA-256 of the Dockerfile and the build arguments,
  not of all of `container/`: the build copies nothing else (a test checks), and the rest is mounted
  at run time, so hashing it would ask for rebuilds that change nothing. An image without the label
  is `ok` when the checkout's git history shows the Dockerfile last changed before the image was
  built, `warn` when after or when the Dockerfile has a local change, and `warn` as unknown without
  git (an installation), with `setup --sync-only`, which rebuilds those once.
- **Persistent VM.** There is no QMP socket (the owner kept `-monitor none`), so doctor compares the
  running QEMU's command line (`ps`) with what `vm start` runs now (`vm_qemu_args`), and the image
  fingerprint as `vm status` does.
- **Uninstall.** Also removes the skill's links. It refuses a `QNX_MAC_HOME` that is the home
  directory or above it, leaves a folder that holds files it didn't write, and lists editor files
  and other programs' MCP entries without removing them. Without a terminal, and with `--json`, it
  needs `--yes` or `--dry-run`. It exits 1 for anything it couldn't remove or that only the person
  can (Zed's entry, an MCP client whose command isn't on `PATH`) or couldn't check (the container
  runtime not running).
- **Formula.** `cargo install *std_cargo_args` into the build directory (Homebrew's style refuses
  `cargo build`), and a longer `test do` (the server's version, the container directory, the
  skill). The tap's README gives `brew trust --tap`; its CI runs on `macos-26`, the arm64 runner
  Homebrew 7.0.20's own tap template uses.
- **Tests** are `tests/install.sh` (the layout, versions, doctor's checks, uninstall) and
  `tests/release.sh`, rather than cases in `tests/cli.sh`; setup's label is in `tests/cli.sh`.
- Still not verified: everything inside real Homebrew (the formula installing, `brew style`, `brew
  audit`, `brew test`, `brew trust`, `brew upgrade` and `brew cleanup`), which the tap's CI and the
  owner's install do.

## Sources and labels

- **[tested]**: run on 2026-11-12 on this Mac (macOS 27.2.1, Homebrew 7.0.13, its portable Ruby, LLVM
  and lld 23.1.5, QEMU 11.1.3, OrbStack with Docker 29.8.2), with qnx-mac at `ad2be77`. Commands are
  given. Nothing was installed, tapped or upgraded.
- **[code]**: read from the repository at `ad2be77`.
- **[docs]**: Homebrew 7.0.13's own help (`brew trust --help`, `brew audit --help`, `brew style
  --help`, run here). Homebrew's [Formula Cookbook](https://docs.brew.sh/Formula-Cookbook), its
  [Tap Trust](https://docs.brew.sh/Tap-Trust) page and
  [Homebrew/brew#17326](https://github.com/homebrew/brew/issues/17326) were found by a web search on
  2026-11-12 and only their search summaries read; claims resting on them say **[search]**.
- **[untested]**: designed, not run.

What was run against Homebrew, all read-only except where noted:

| Command | Result |
| --- | --- |
| `brew info --json=v2 llvm lld qemu` | llvm 23.1.5 (keg-only), lld 23.1.5 (not keg-only, depends on llvm), qemu 11.1.3 |
| `ruby -c docs/design/spikes/qnx-mac.rb` (Homebrew's portable Ruby) | `Syntax OK` |
| `brew info --formula <path>`, `brew deps --formula <path>` | `Error: Homebrew requires formulae to be in a tap, rejecting: <path>` |
| `brew trust --help` | trust entries for "non-official tap formulae, casks or commands so Homebrew may load them", stored in `~/.homebrew/trust.json` |
| `brew audit --help` | printed the help, **and turned on Homebrew's developer mode** ("audit is a developer command, so Homebrew's developer mode has been automatically turned on"). Turned off again at once with `brew developer off`; `brew developer` then said "Developer mode is disabled". |
| `brew style` | not run: its RuboCop gems aren't installed here (`vendor/bundle/ruby/4.0.0` has none), and `brew style` would install them into Homebrew's own directory |

So the formula is checked only for Ruby syntax. `brew audit --strict --new` and `brew style` need it in
a tap ([Tests](#tests)).

## What assumes a checkout

[code, and the [layout spike](#the-layout-spike) for the ones marked tested]

| Assumption | Where | In an installed layout |
| --- | --- | --- |
| `root` is the directory above the real `bin/qnx-mac` (`readlink -f`) | `bin/qnx-mac:7`, `libexec/qnx-mac/qnx-gdb:16`; the drivers use `readlink -f` of themselves | works when the install keeps `bin/`, `libexec/qnx-mac/` and `share/qnx-mac/` side by side, as Homebrew's prefix does [tested] |
| `bin/qnx-clang` etc. are relative symlinks to `../libexec/qnx-mac/...` | `bin/` | work [tested] |
| `$root/container` is the tools image's build context and is mounted at `/opt/qnx-mac` in every container | `bin/qnx-mac:271`, `:471` | **breaks**: `container/` isn't a Homebrew directory. Setup, `debug`, `core show`, image builds and `container` all need it |
| The MCP server is built from `$root/mcp` into `$root/mcp/target` | `mcp_command` | **breaks**: no sources installed, and a Cellar directory is not for writing. The formula builds it; qnx-mac must find the built one |
| Paths written into the user's files name `$root` | `editor` (`.clangd`'s `-isystem .../share/qnx-mac/include`, `.vscode/launch.json` and `.zed/debug.json`'s `qnx-gdb`), `mcp install` (the client runs `$root/bin/qnx-mac mcp serve`), `env` | **go stale**: they name `.../Cellar/qnx-mac/<version>/...` [tested], which `brew cleanup` deletes after an upgrade |
| The CMake toolchain file finds `${CMAKE_CURRENT_LIST_DIR}/../../bin` | `share/qnx-mac/qnx-mac.toolchain.cmake:13` | works from the Cellar and from `$(brew --prefix)/share/qnx-mac` |
| The tools image is built once and never compared with `container/` | `setup` (`image_ready` only checks that it exists) | an upgrade that changes the `Dockerfile` keeps the old image (a checkout's `git pull` has the same gap) |
| `tests/`, `.claude/skills`, `.agents/skills` | the repository | not installed; the skill goes to `share/qnx-mac/skills` |
| `cargo` config for `qnx-mac cargo` names `$root/bin/qnx-clang` | `cargo_config` | fine: passed on each run, never saved |
| The VM image's fingerprint includes the snippets and the tools image's id | `vm_fingerprint` | fine: an upgrade that changes a snippet rebuilds the image at the next boot |

## The layout spike

[tested] A Homebrew-shaped prefix in the scratchpad, with no Homebrew involved: a copy of `bin`,
`libexec` and `share` in `Cellar/qnx-mac/0.1.0`, `opt/qnx-mac` linking to it, and `bin/*` and
`share/qnx-mac` linked from the prefix, as `brew link` does. With that prefix's `bin` first on `PATH`:

```text
$ qnx-mac build -O2 examples/hello/hello.c -o hello-brew
built .../hello-brew in 0.45s: QNX 8.0 AArch64, 9304 bytes, needs libc++.so.2,libm.so.3,libc.so.6,libgcc_s.so.1
$ qnx-mac env
export PATH=.../brew/Cellar/qnx-mac/0.1.0/bin:"$PATH"
export QNX_MAC_CMAKE_TOOLCHAIN=.../brew/Cellar/qnx-mac/0.1.0/share/qnx-mac/qnx-mac.toolchain.cmake
$ qnx-mac mcp serve
qnx-mac: the MCP server isn't built yet: run qnx-mac mcp build
$ cd proj && qnx-mac editor --vscode --force && grep -rho '.../Cellar/[^"]*' .vscode .clangd
.../brew/Cellar/qnx-mac/0.1.0/bin/qnx-gdb
.../brew/Cellar/qnx-mac/0.1.0/share/qnx-mac/include
```

With `QNX_MAC_HOME` empty, `qnx-mac doctor --json` exits 1 with `"ok":false`, and `qnx-clang
-dumpmachine` prints `aarch64-unknown-nto-qnx8.0.0` with no SDP, so both can go in the formula's
`test do` [tested].

## The Homebrew formula

The draft is [spikes/qnx-mac.rb](spikes/qnx-mac.rb) (Ruby syntax checked; the rest [untested]).

**Dependencies.**

- `llvm` and `lld`: qnx-mac's defaults are `/opt/homebrew/opt/llvm` and `/opt/homebrew/opt/lld`
  (`config.sh`), the formulae's `opt` paths, which survive upgrades. LLVM is keg-only, which is what
  qnx-mac wants: it never shadows Apple's clang.
- `qemu`.
- `rust` as a build dependency only, for the MCP server; users need no Rust unless they use `qnx-mac
  cargo`.
- `depends_on arch: :arm64` and `:macos`: qnx-mac is for Apple Silicon Macs.
- A Docker-compatible runtime can't be a dependency: OrbStack and Docker Desktop are casks, and a
  formula can't depend on a cask [search: Homebrew/brew#17326]. The `caveats` and `doctor` say so.
- Perl and `/bin/bash` 3.2 are macOS's own.

**What it installs** (the checkout's relative layout, so `root` resolves as it does today):

| From the repository | To | Notes |
| --- | --- | --- |
| `bin/*` | `bin/` | the command and its symlinks, linked into `$(brew --prefix)/bin` |
| `libexec/qnx-mac/*` | `libexec/qnx-mac/` | the drivers and helpers |
| `container/` | `libexec/qnx-mac/container/` | needs qnx-mac to look there ([Implementation](#implementation)) |
| `mcp/` built with `cargo build --release --locked` | `libexec/qnx-mac/qnx-mac-mcp` | needs qnx-mac to look there |
| `share/qnx-mac/*`, `skills/` | `share/qnx-mac/` | the toolchain file, the two headers, the agent skill |
| `examples/` | `share/qnx-mac/examples` | |
| — | `libexec/qnx-mac/install.conf` | written by the formula: `QNX_MAC_INSTALL=homebrew`, `QNX_MAC_STABLE_ROOT=<opt_prefix>` |

Nothing else is installed: no `tests/`, no `docs/` (the README is online), no `mcp/` sources.

**The MCP server** is built at install time, from source, since the tap has no bottles at first. It
takes about a minute, and cargo downloads the crates in `mcp/Cargo.lock` [untested in Homebrew;
`qnx-mac mcp build` does the same today]. `qnx-mac mcp build` in a Homebrew install says the server
came with the formula and does nothing; `serve` and `install` use `libexec/qnx-mac/qnx-mac-mcp`.
Bottles later would remove the build ([decision 3](#decisions-for-the-owner)).

**Stable paths.** `install.conf`'s `QNX_MAC_STABLE_ROOT` is what `editor`, `env` and `mcp install`
write into files, in place of `$root`: `/opt/homebrew/opt/qnx-mac/bin/qnx-gdb` keeps working after
`brew upgrade` and `brew cleanup`. In a checkout there is no `install.conf` and `$root` is used, as
today.

**`test do`**: `qnx-mac --version` contains the version; `qnx-clang -dumpmachine`; `qnx-mac doctor
--json` with an empty `QNX_MAC_HOME` exits 1 with valid JSON; the MCP server binary exists.

**`head`**: `brew install --HEAD qnx-mac` builds `main`.

## The tap, private or public

A tap is a Git repository with a `Formula/` directory. Homebrew 7.0.13 loads a third-party tap's
formulae only once they are trusted (`brew trust --help`: "Trust non-official tap formulae ... so
Homebrew may load them") [docs]; the Tap Trust page dates this from Homebrew 6 [search].

**Public** (before submission):

- A repository `aacruzgon/homebrew-qnx-mac` with `Formula/qnx-mac.rb`; the `homebrew-` prefix lets
  users write the short name:

  ```sh
  brew tap aacruzgon/qnx-mac
  brew trust --tap aacruzgon/qnx-mac
  brew install qnx-mac
  ```

- `url` is the release tag's GitHub archive and `sha256` its checksum.
- `brew audit --strict --new --tap aacruzgon/qnx-mac` and `brew style aacruzgon/qnx-mac` run in the
  tap's CI (GitHub Actions on `macos-15` arm64 runners or later), plus `brew install --build-from-source`
  and `brew test`.

**Private** (now):

- The tap must be tapped with its URL and the user's SSH key: `brew tap aacruzgon/qnx-mac
  git@github.com:aacruzgon/homebrew-qnx-mac.git` [untested].
- The source can't be an archive URL, which needs a login: use `url
  "git@github.com:aacruzgon/qnx-mac.git", tag: "v0.1.0", revision: "<commit>"`, which Homebrew's Git
  download strategy clones with the same SSH key [untested]. Switch to the archive URL when the
  repository goes public.
- Only people with read access to both repositories can install it. Judges, if the submission is
  judged while private, would need access.

The alternative is no second repository: put `Formula/qnx-mac.rb` in qnx-mac itself and tap it with
`brew tap aacruzgon/qnx-mac https://github.com/aacruzgon/qnx-mac` [untested]. Simpler to keep in
step, but the formula's `sha256` of a tag can't live in the commit that is tagged, so every release
needs a second commit on `main` ([decision 1](#decisions-for-the-owner)).

## Versions and releases

- **Version numbers**: semantic versioning, starting at `0.1.0`. While at `0.x`, a minor bump for
  anything that changes behaviour; a JSON field added is a minor bump, never a removal (AGENTS.md
  already forbids those).
- **One source**: a `VERSION` file at `share/qnx-mac/VERSION`. `mcp/Cargo.toml`'s `version` equals it
  (the server reports it in `initialize`); a test checks that they agree.
- **`--version`**: `qnx-mac --version` (and `qnx-mac version --json`):

  ```text
  qnx-mac 0.1.0 (Homebrew)
  qnx-mac 0.1.0-14-g3fa21c9-dirty (checkout /Users/you/qnx-mac)
  ```

  ```json
  {"version":"0.1.0","install":"homebrew","root":"/opt/homebrew/opt/qnx-mac","commit":null}
  ```

  In a checkout, `git -C "$root" describe --tags --dirty` when `$root/.git` exists, else the
  `VERSION` file. `doctor` prints the same line first, and `doctor --json` gains `version`.
- **Changelog**: `CHANGELOG.md` in [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/)
  form, with an `Unreleased` section that every pull request with a user-visible change adds to
  (the commit types `feat` and `fix` say which). Sections follow the README's vocabulary: Added,
  Changed, Fixed, Removed.
- **A release**: a pull request "chore(release): 0.1.0" that sets `VERSION`, `mcp/Cargo.toml` and
  `Cargo.lock`, and turns `Unreleased` into `0.1.0 - <date>`; merged as usual; then a signed tag
  `v0.1.0` (`git tag -s`) on the merge commit; a GitHub release from the tag with that changelog
  section; then the tap's formula gets the new `url`/`revision` and `sha256`.
- `tests/release.sh` checks that `VERSION`, `Cargo.toml`, the changelog's latest heading and
  `--version` agree, and that `CHANGELOG.md` has an `Unreleased` section. Run in the checks.

## Updating: no `qnx-mac update`

Recommendation: **no `update` command** ([decision 2](#decisions-for-the-owner)).

- Homebrew installs update with `brew upgrade qnx-mac`. A second updater would fight it.
- In a checkout, `git pull` is the update. qnx-mac already rebuilds what depends on its own files
  lazily: the VM image when its fingerprint changes [code], and `mcp serve` warns when the server is
  older than its sources [code]. A `qnx-mac update` would be `git pull --ff-only` plus a rebuild, with
  a dirty tree, a branch, or a fork to decide about: the person's own Git is better at that.
- What is missing after an update, in both kinds of install, is noticing what else has to happen. So
  `doctor` gains three checks, each with the command that fixes it:
  - **tools image**: `setup` labels the image with a hash of `container/`
    (`docker build --label qnx-mac.context=<sha256>`), and `doctor` compares it. A stale image needs
    `qnx-mac setup --sync-only`, which rebuilds the image when its label differs (building it needs
    no myQNX login; the SDP volume is kept);
  - **persistent VM**: running with an older QEMU command line (no QMP socket, [forward.md](forward.md))
    or a stale image (`vm status` already reports `image_stale`): `qnx-mac vm stop && qnx-mac vm start`;
  - **editor files**: a project's `.clangd` whose flags differ from `qnx-clang --print-compile-flags`:
    `qnx-mac editor --force` (AGENTS.md already asks users to do this when the driver gains a flag).
    `doctor` checks the current directory's only.

## Uninstalling

What qnx-mac leaves on a Mac, with this Mac's sizes [tested: `du -sh`, `docker system df -v`]:

| Item | Where | Size here | Removed by |
| --- | --- | --- | --- |
| Target files from the SDP | `~/.qnx-mac/qnx800` | 1.0 GB | `rm -rf` |
| VM images, one-shot and persistent, and their logs | `~/.qnx-mac/vm` | 536 MB | `qnx-mac vm stop`, then `rm -rf` |
| Cores (the user's data: program memory) | `~/.qnx-mac/cores` | 3.6 MB | `qnx-mac core rm --all`, or `rm -rf` |
| Setup log (output masked) | `~/.qnx-mac/logs` | 0 | `rm -rf` |
| The SDP and its license activation | Docker volume `qnx-mac-sdp` | 4.75 GB | `docker volume rm qnx-mac-sdp` |
| The tools image | `qnx-mac-tools:8.0` | 200 MB | `docker image rm qnx-mac-tools:8.0` |
| Serial port helpers, the persistent VM's QEMU | processes | | `qnx-mac vm stop` |
| MCP client entries | `~/.claude.json` (through `claude mcp`), `~/.codex/config.toml` (through `codex mcp`), `~/.copilot/mcp-config.json`, `~/Library/Application Support/Claude/claude_desktop_config.json`; Zed's entry was printed for the user to paste | | `claude mcp remove qnx-mac`, `codex mcp remove qnx-mac`, delete the `qnx-mac` key from the JSON files |
| Editor files in projects | `.clangd` (its first line is qnx-mac's marker), `.vscode/settings.json`, `launch.json`, `extensions.json`, `.zed/debug.json` | | by hand; qnx-mac doesn't know which projects |
| Build output | `mcp/target` in a checkout; `target/aarch64-unknown-qnx` in Rust projects | | `rm -rf`, or `cargo clean` |
| The program | Homebrew, or the checkout | | `brew uninstall qnx-mac` and `brew untap aacruzgon/qnx-mac`; or delete the checkout |

Homebrew formulae have no uninstall hook (casks have `zap`), so `brew uninstall` leaves all of the
above [untested: from memory of the Formula Cookbook, not re-read]. Hence a command:

```text
qnx-mac uninstall [--dry-run] [--json] [--yes] [--keep-sdp] [--keep-cores]
```

- Lists every item above that exists, with its size, then asks once before removing (`--yes` for
  scripts; `--dry-run` only lists). Never runs `brew` or deletes the checkout: it prints those last
  steps.
- Stops the VM and the serial helpers first.
- MCP entries: a new `qnx-mac-mcp uninstall --client <name>` removes the entry `install` wrote, only
  when it still runs a qnx-mac (`claude mcp remove`, `codex mcp remove`, or a JSON edit that keeps
  every other key, as `install` does).
- The SDP volume is removed last and separately confirmed, since reinstalling needs the myQNX login
  and a license activation. Whether removing it without deactivating the license in the Software
  Center uses up an activation is not known [untested]; `--keep-sdp` keeps it, and the prompt says
  to deactivate first if the license limits activations.
- Cores are listed with their total size and kept with `--keep-cores`.
- Editor files in projects are listed only for the current directory, with a sentence about the
  others.
- Exit status 0, 1 if anything couldn't be removed or checked (named), 2 for usage.
- What is qnx-mac's [tested: `tests/install.sh`, after an audit found `rm -rf` of folders holding
  the person's files]: a folder in `QNX_MAC_HOME` goes only when every entry in it is a name qnx-mac
  writes there (`UNINSTALL_OURS` in `bin/qnx-mac`: `qnx800`'s SDP tree, `vm`'s images, locks and
  logs and `persistent`'s, a core store's `.lock`, `.pull.*` and folders with `info.json`, `logs`,
  `coverage` with its `.lock`, `tools` with `.qnx-mac-slog.lock`, `serial/devices/*.lock`; every
  writer's names, each with its code, are `UHOME_WRITERS` in `tests/install.sh`); otherwise it is
  `manual`, with what is in the way. The walker's exit status decides, never its list of names (a
  name can be only newlines, which `$(...)` strips); the names are escaped for the note. Another
  item's folder inside one (a core store set inside `vm`) counts as in the way, named by its own
  path. The copies of clients' files that `mcp install` and `uninstall` kept
  (`<file>.qnx-mac-backup`, `<file>.qnx-mac-uninstall-backup`) are listed as the person's, never
  removed. The tools image and the SDP's volume, which every qnx-mac home shares, are offered only
  for a home qnx-mac recognises (the owner's decision, after `QNX_MAC_HOME=~/Projects qnx-mac
  uninstall --yes` removed them from an empty folder): `~/.qnx-mac` (as given or by real path), or
  a `QNX_MAC_HOME` with at least one of qnx-mac's folders that holds something and passes the
  allow-list; otherwise they are `kept`, with why, and not checked when docker can't be reached.
  `QNX_MAC_HOME` itself is listed for removal only when its real path ends in `/.qnx-mac` and
  nothing else will be left in it; a folder of the person's with another name is never removed,
  even empty. `recordings` (serial captures) are the person's: listed, never removed. An image
  that `QNX_MAC_IMAGE` names goes only with its default name or setup's `qnx-mac.context` label; a
  volume that `QNX_MAC_VOLUME` names only with its default name or the `qnx-mac.sdp=1` label that
  setup now gives a volume it creates (`docker volume create`, before any `docker run` would make
  it without). No `docker` on `PATH` is `unknown`, as a stopped runtime is.

## Implementation

`bin/qnx-mac` [untested]:

- `QNX_MAC_CONTAINER_DIR`: `$root/container` if it exists, else `$root/libexec/qnx-mac/container`;
  used in `in_container` and `setup`.
- The MCP binary: `$root/libexec/qnx-mac/qnx-mac-mcp` if it exists (no build, no stale check), else
  today's `$root/mcp/target/release/qnx-mac-mcp`.
- `install.conf` sourced by `config.sh` when present; `QNX_MAC_STABLE_ROOT` defaults to `$root`;
  `editor`, `env` and `mcp install` use it.
- `--version`, `version --json`, `doctor`'s version line and three new checks; `setup`'s image label.
- `uninstall`; `qnx-mac-mcp uninstall` in `mcp/src/install.rs`.
- `share/qnx-mac/VERSION`, `CHANGELOG.md`, `tests/release.sh`.

The tap: the formula from [spikes/qnx-mac.rb](spikes/qnx-mac.rb) with the real tag and checksum,
and a CI workflow.

## Tests

On the host [untested]:

- `tests/cli.sh`: an installed layout built in a temporary prefix, as in the [spike](#the-layout-spike)
  (Cellar copy, `opt` link, linked `bin`), with `container/` and a stub `qnx-mac-mcp` placed where the
  formula puts them: `build` works, `container` finds its directory (fake docker records the mount),
  `editor --vscode` and `env` write the `opt` path, never the Cellar's; `mcp serve` runs the stub.
  Each fails against today's code (the spike shows how).
- `--version` in a checkout (a temporary Git repository with a tag), with `-dirty`, and with
  `install.conf`; `version --json`.
- `doctor`'s new checks with fake docker (an image label that differs) and a stale `.clangd`.
- `uninstall --dry-run --json` lists exactly what exists in a temporary `QNX_MAC_HOME`, with fake
  docker for the volume and image; `--yes` removes them; `--keep-sdp`, `--keep-cores`.
- `mcp/`: `qnx-mac-mcp uninstall` per client, in scratch config files, keeping other keys.
- `tests/release.sh`.

In the tap's CI: `brew style`, `brew audit --strict --new`, `brew install --build-from-source`,
`brew test`. On the owner's Mac once: install from the tap into the real Homebrew, run the quick
start, `brew upgrade` to a second tag, check that `.vscode/launch.json` still works, `qnx-mac
uninstall`, `brew uninstall`.

## Documentation changes

- `README.md`: Requirements and Quick start lead with the tap (`brew tap`, `brew trust`, `brew
  install`), then the checkout for contributors; a section "Updating and removing" with the table
  above; `--version`.
- `skills/qnx-mac/SKILL.md`: `qnx-mac` is on `PATH` either way; `qnx-mac --version` to report bugs.
- `AGENTS.md`: the installed layout and the rule that paths written into users' files use
  `QNX_MAC_STABLE_ROOT`; the release steps; `VERSION`/`Cargo.toml`/`CHANGELOG.md` agree.
- `docs/mcp.md`: "Shipping and installing" covers the prebuilt server and `qnx-mac-mcp uninstall`.

## Risks

- **A formula that builds from source** needs Rust at install and network access for crates; slow
  (about a minute) but ordinary for a tap without bottles.
- **The Cellar path leak** is easy to reintroduce: any new code that writes `$root` into a user's file
  breaks after an upgrade. The layout test catches the known writers only.
- **The tools image** survives upgrades unless `doctor`'s label check exists; without it a changed
  `Dockerfile` silently doesn't apply.
- **`brew audit`** may object to a large `libexec/qnx-mac/container` or to `skills/` in `share/`; only
  running it in a tap tells.
- **Private repository**: installing depends on SSH access to two repositories; easy to get wrong for
  a judge.

## Decisions for the owner

1. **Tap**: a separate `aacruzgon/homebrew-qnx-mac` (recommended: short `brew tap` name, release
   commits stay in qnx-mac), or `Formula/` in qnx-mac itself.
2. **`qnx-mac update`**: none, with `doctor` saying what to do after an update (recommended); or a
   checkout-only `update` that runs `git pull --ff-only`.
3. **Bottles**: build from source at first (recommended), add bottles built in the tap's CI later.
4. **`qnx-mac uninstall`**: the command (recommended), or a README section only.
5. **First version number**: `0.1.0` at submission (recommended), or `1.0.0`.

## Not verified

- Everything inside Homebrew: the formula installing, `brew audit`, `brew style`, `brew test`, the
  tap, `brew trust`, the Git download strategy for a private repository, `brew upgrade` and
  `brew cleanup` removing the old Cellar directory.
- Whether removing the SDP volume uses up a license activation.
- `brew style` and `brew audit` weren't run because of what they change in the owner's Homebrew
  (gems, developer mode); a tap's CI is the place for them.
