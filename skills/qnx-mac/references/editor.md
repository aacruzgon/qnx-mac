# Editors: clangd and VS Code

Editor or LSP diagnostics such as `'sys/neutrino.h' file not found`, `call to undeclared
function 'ChannelCreate'` or `incomplete type 'struct _pulse'` mean clangd is reading the code
with the Mac's target. They aren't build errors; the build's `diagnostics` are what count.

To fix them, run `qnx-mac editor` in the project once: it writes a `.clangd` with the drivers' QNX
flags. If a `.clangd` exists already, it refuses; pass `--force` only if the person agrees to
replace theirs. For CMake, configure with `-DCMAKE_EXPORT_COMPILE_COMMANDS=ON` into `build/`.

```sh
qnx-mac editor                 # .clangd in the current directory (or name the project's directory)
qnx-mac editor --vscode        # also .vscode/settings.json, extensions.json and launch.json
qnx-mac editor --print         # print the configuration, write nothing
```

If C++17 code still shows errors such as `no template named 'optional' in namespace 'std'`, the
editor runs Apple's clangd (`/usr/bin/clangd`, C++14 by default): point it at Homebrew's,
`/opt/homebrew/opt/llvm/bin/clangd`, as `qnx-mac editor`'s note says. For VS Code,
`qnx-mac editor --vscode` also writes `.vscode/settings.json` (Homebrew's clangd, and the
Microsoft C/C++ extension's IntelliSense off) unless the person has one of their own.

`qnx-mac editor` also writes a `.clangd` at the root of the target files, for the SDP's headers.
When it leaves that file as it is, it says why on a `qnx-mac: warning:` line and still exits 0 (the
project's `.clangd` still works), and `qnx-mac new --json` gives `editor.clangd_target: false` with
the warning in `editor.clangd_target_warning`:
- another qnx-mac checkout wrote it and still exists (the file names its `share/qnx-mac/include`):
  left unless `--force-target` (`--force` is for the project's `.clangd` only and leaves it). Never
  pass `--force-target` from a worktree or a scratch checkout that will be removed: the person's
  editors would lose the SDP's flags. Leave the warning to the person;
- a symbolic link is on that path (a `qnx800` or `QNX_MAC_HOME` that is a link, or one before a `..`
  in `QNX_MAC_SYSROOT`), except the person's own `~/.qnx-mac/qnx800` when that folder alone is one;
- it isn't qnx-mac's, or the target files aren't writable.

Never make a scratch `QNX_MAC_HOME`'s `qnx800` a link to the person's: give it a real `qnx800` folder
with links to `target/qnx/aarch64le` and `gcc` inside it, and set `QNX_MAC_SYSROOT` to it.

Other options: `--headers c|c++` (read `.h` files as C or C++; the default is C++ when the project
has C++ files), `--zed` (also `.zed/debug.json`, a debug configuration for Zed) and
`--program <path>` (the program the debug configurations name, relative to the project; default
`a.out`). A project made by `qnx-mac new` has these files already.
