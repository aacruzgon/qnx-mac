#!/bin/bash
# Host-only tests of qnx-mac installed the way the Homebrew formula installs it: a prefix shaped like
# Homebrew's (the version's Cellar folder, the opt link to it, bin/ and share/qnx-mac linked from the
# prefix) built in a temporary directory by doing what the formula's install does, never with brew
# and never in /opt/homebrew. Each case runs with a scratch HOME and QNX_MAC_HOME, fake docker, and
# target files of its own (a copy of the headers and links to the libraries, as tests/editor.sh
# makes them), so that nothing of the person's is written.
#
# Usage: tests/install.sh [<checkout>]. The checkout to install defaults to this one; another (an
# older commit's, from git archive) shows which cases fail without a change. Needs Homebrew's LLVM
# and the target files from qnx-mac setup. Exits 0 when every case passes.
set -uo pipefail
trap 'exit 130' INT
unset QNX_MAC_CORE_STORE QNX_MAC_MCP_TARGET QNX_MAC_COVERAGE

root="$(cd "$(dirname "$0")/.." && pwd -P)"
source_tree="$(cd "${1:-$root}" && pwd -P)" || exit 2
real_sysroot="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}"
[[ -d "$real_sysroot/target/qnx/usr/include" ]] ||
  { echo "install: no QNX target files in $real_sysroot: run qnx-mac setup"; exit 1; }
unset QNX_MAC_SYSROOT QNX_MAC_HOME

work="$(cd "$(mktemp -d)" && pwd -P)"
trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "${work:?}"' EXIT
failures=0
out="$work/out"

# verdict <name>: the case passed if the previous command succeeded. A failure shows the end of $out.
verdict() {
  if [[ $? == 0 ]]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s\n' "$1"
    tail -15 "$out" 2>/dev/null | sed 's/^/       /'
    failures=$((failures + 1))
  fi
}
is_json() { python3 -c 'import json, sys; json.load(sys.stdin)' <"$out" 2>/dev/null; }
# json_get <expression>: a Python expression on the JSON in $out, as j.
json_get() { python3 -c 'import json, sys; j = json.load(sys.stdin); v = eval(sys.argv[1]); print(" ".join(map(str, v)) if isinstance(v, tuple) else v)' "$@" <"$out" 2>/dev/null; }

# Target files of the test's own, as tests/editor.sh makes them: qnx-mac editor writes a .clangd at
# their root, which must never be the person's.
sysroot="$work/home/.qnx-mac/qnx800"
mkdir -p "$sysroot/target/qnx/usr"
cp -R "$real_sysroot/target/qnx/usr/include" "$sysroot/target/qnx/usr/"
ln -s "$real_sysroot/target/qnx/aarch64le" "$sysroot/target/qnx/aarch64le"
ln -s "$real_sysroot/gcc" "$sysroot/gcc"

fakebin="$work/fakebin"
mkdir -p "$fakebin" "$work/fake"
ln -s "$root/tests/fake-docker" "$fakebin/docker"

# ------------------------------------------------------------------------------- the installed layout

# make_prefix <prefix> <version>: what the formula's install does, into <prefix>/Cellar/qnx-mac/<version>,
# then what brew link does: opt/qnx-mac, bin/* and share/qnx-mac linked from the prefix. A stub stands
# in for the MCP server the formula builds; it prints its arguments.
make_prefix() {
  local prefix="$1" version="$2" keg
  keg="$prefix/Cellar/qnx-mac/$version"
  mkdir -p "$keg/bin" "$keg/libexec/qnx-mac" "$keg/share/qnx-mac" "$prefix/opt" "$prefix/bin" "$prefix/share"
  (
    cd "$source_tree" || exit 1
    cp -pR bin/ "$keg/bin/"
    cp -pR libexec/qnx-mac/ "$keg/libexec/qnx-mac/"
    cp -pR container "$keg/libexec/qnx-mac/container"
    cp -pR share/qnx-mac/ "$keg/share/qnx-mac/"
    cp -pR skills "$keg/share/qnx-mac/skills"
    cp -pR examples "$keg/share/qnx-mac/examples"
  ) || return 1
  printf '#!/bin/sh\necho "stub-mcp $*"\n' >"$keg/libexec/qnx-mac/qnx-mac-mcp"
  chmod +x "$keg/libexec/qnx-mac/qnx-mac-mcp"
  printf 'QNX_MAC_INSTALL=homebrew\nQNX_MAC_STABLE_ROOT=%s\nQNX_MAC_VERSION=%s\n' "$prefix/opt/qnx-mac" "$version" \
    >"$keg/libexec/qnx-mac/install.conf"
  ln -sfn "../Cellar/qnx-mac/$version" "$prefix/opt/qnx-mac"
  local tool
  for tool in "$keg"/bin/*; do
    ln -sfn "../Cellar/qnx-mac/$version/bin/${tool##*/}" "$prefix/bin/${tool##*/}"
  done
  ln -sfn "../Cellar/qnx-mac/$version/share/qnx-mac" "$prefix/share/qnx-mac"
}

prefix="$work/brew"
version="$(cat "$source_tree/share/qnx-mac/VERSION" 2>/dev/null || echo 0.1.0)"
make_prefix "$prefix" "$version"
keg="$prefix/Cellar/qnx-mac/$version"
opt="$prefix/opt/qnx-mac"

# brew <args>: the installed qnx-mac, as a user runs it from Homebrew's bin on PATH, with the scratch
# home, fake docker first on PATH, in the current directory.
brew_qnx_mac() {
  env HOME="$work/home" QNX_MAC_HOME="$work/home/.qnx-mac" PATH="$fakebin:$prefix/bin:$PATH" FAKE_DIR="$work/fake" \
    qnx-mac "$@"
}
# cellar_free <file>...: none of the files names the Cellar folder, which brew cleanup removes.
cellar_free() {
  if grep -l "Cellar" "$@" >"$out.cellar" 2>/dev/null; then
    { echo "these name the Cellar:"; cat "$out.cellar"; } >>"$out"
    return 1
  fi
}

mkdir -p "$work/project"
cd "$work/project" || exit 1
cp "$source_tree/examples/hello/hello.cpp" .

brew_qnx_mac build -O2 hello.cpp -o hello >"$out" 2>&1 && [[ "$(file hello)" == *'ELF 64-bit LSB pie executable, ARM aarch64'* ]]
verdict "installed: qnx-mac build works from Homebrew's bin"

(env PATH="$prefix/bin:$PATH" qnx-clang -dumpmachine) >"$out" 2>&1 && [[ "$(cat "$out")" == aarch64-unknown-nto-qnx8.0.0 ]]
verdict "installed: qnx-clang -dumpmachine, the formula's test"

: >"$work/fake/calls"
brew_qnx_mac container qcc --version >"$out" 2>&1 &&
  grep -qF "type=bind,\"src=$keg/libexec/qnx-mac/container\",\"dst=/opt/qnx-mac\",readonly" "$work/fake/calls"
verdict "installed: the container mounts libexec/qnx-mac/container at /opt/qnx-mac"

brew_qnx_mac editor --vscode --zed --force >"$out" 2>&1 &&
  grep -qF -- "- '$opt/share/qnx-mac/include'" .clangd && grep -qF "\"$opt/bin/qnx-gdb\"" .vscode/launch.json &&
  grep -qF "\"$opt/bin/qnx-gdb\"" .zed/debug.json && grep -qF -- "- '$opt/share/qnx-mac/include'" "$sysroot/.clangd" &&
  cellar_free .clangd .vscode/launch.json .zed/debug.json "$sysroot/.clangd"
verdict "installed: editor's .clangd, launch.json and debug.json name the opt path, never the Cellar"

brew_qnx_mac env >"$out" 2>&1 && grep -qF "export PATH=$opt/bin:" "$out" &&
  grep -qF "QNX_MAC_CMAKE_TOOLCHAIN=$opt/share/qnx-mac/qnx-mac.toolchain.cmake" "$out" && cellar_free "$out"
verdict "installed: env prints the opt path"

brew_qnx_mac mcp serve --max-runs 2 >"$out" 2>&1 && grep -qF "stub-mcp serve --qnx-mac $keg/bin/qnx-mac --max-runs 2" "$out"
verdict "installed: mcp serve runs the prebuilt server, with no build"

brew_qnx_mac mcp build >"$out" 2>&1 && grep -q 'came with this installation' "$out" && [[ ! -e "$keg/mcp" ]]
verdict "installed: mcp build says the server came with the installation, and builds nothing"

brew_qnx_mac mcp install --client claude-code --print >"$out" 2>&1 &&
  grep -qF "stub-mcp install --qnx-mac $opt/bin/qnx-mac --client claude-code --print" "$out"
verdict "installed: mcp install gives the server the opt path's qnx-mac, for the client's entry"

brew_qnx_mac new --no-configure --no-editor c probe "$work/new-project" >"$out" 2>&1 &&
  grep -qF "\"$opt/share/qnx-mac/qnx-mac.toolchain.cmake\"" "$work/new-project/cmake/qnx-mac.local.cmake" &&
  grep -qx "qnx_mac=$version" "$work/new-project/.qnx-mac-template" &&
  cellar_free "$work/new-project/cmake/qnx-mac.local.cmake"
verdict "installed: new's cmake/qnx-mac.local.cmake names the opt path's toolchain file"

brew_qnx_mac skill install --claude >"$out" 2>&1 &&
  [[ "$(readlink "$work/home/.claude/skills/qnx-mac")" == "$opt/share/qnx-mac/skills/qnx-mac" ]] &&
  brew_qnx_mac skill status --json >"$out" 2>&1 && [[ "$(json_get 'j["targets"][0]["state"]')" == linked ]]
verdict "installed: skill install links the skill by the opt path"

brew_qnx_mac skill install --zip "$work/skill.zip" >"$out" 2>&1 && [[ "$(unzip -l "$work/skill.zip")" == *' qnx-mac/SKILL.md'* ]]
verdict "installed: skill install --zip finds the skill in share/qnx-mac/skills"

# An upgrade: a second version's folder, opt relinked to it, and the first one's folder removed, as
# brew upgrade and brew cleanup do. What the first version wrote still works.
make_prefix "$prefix" 9.9.9 && rm -rf "${keg:?}"
gdb_path="$(sed -n 's|^ *"miDebuggerPath": "\(.*\)",$|\1|p' .vscode/launch.json | head -1)"
echo "miDebuggerPath: $gdb_path" >"$out"
[[ -n "$gdb_path" && -x "$gdb_path" ]] &&
  [[ -d "$opt/share/qnx-mac/include" && -e "$work/home/.claude/skills/qnx-mac/SKILL.md" ]] &&
  [[ -f "$(sed -n 's|^set(_qnx_mac_toolchain "\(.*\)")$|\1|p' "$work/new-project/cmake/qnx-mac.local.cmake")" ]]
verdict "installed: after an upgrade and brew cleanup, the paths written before still lead to qnx-mac"
keg="$prefix/Cellar/qnx-mac/9.9.9"

# The formula's test: doctor --json with an empty QNX_MAC_HOME exits 1 with valid JSON.
env HOME="$work/home" QNX_MAC_HOME="$work/empty-home" PATH="$fakebin:$prefix/bin:$PATH" FAKE_DIR="$work/fake" FAKE_IMAGE=0 \
  qnx-mac doctor --json >"$out" 2>/dev/null
[[ $? == 1 ]] && is_json && [[ "$(json_get 'j["ok"]')" == False ]]
verdict "installed: doctor --json with an empty QNX_MAC_HOME exits 1 with valid JSON (the formula's test)"

# --------------------------------------------------------------------------------------------- versions

[[ "$(env PATH="$prefix/bin:$PATH" qnx-mac --version 2>&1)" == "qnx-mac 9.9.9 (Homebrew)" ]]
verdict "installed: --version is the package's, with Homebrew"

env PATH="$prefix/bin:$PATH" qnx-mac version --json >"$out" 2>&1 && is_json &&
  [[ "$(json_get 'j["version"], j["install"], j["root"], j["commit"], j["dirty"]')" == "9.9.9 homebrew $opt None False" ]]
verdict "installed: version --json: version, install, the opt path as root, no commit"

env HOME="$work/home" QNX_MAC_HOME="$work/empty-home" PATH="$fakebin:$prefix/bin:$PATH" FAKE_DIR="$work/fake" FAKE_IMAGE=0 \
  qnx-mac doctor >"$out" 2>&1
[[ "$(head -1 "$out")" == "qnx-mac 9.9.9 (Homebrew)" ]]
verdict "installed: doctor's first line is the version"
env HOME="$work/home" QNX_MAC_HOME="$work/empty-home" PATH="$fakebin:$prefix/bin:$PATH" FAKE_DIR="$work/fake" FAKE_IMAGE=0 \
  qnx-mac doctor --json >"$out" 2>/dev/null
[[ "$(json_get 'j["version"]')" == 9.9.9 ]]
verdict "installed: doctor --json's version"

# A checkout: a git repository of qnx-mac's files, with and without a tag, clean and dirty.
gitq() { git -C "$work/checkout" -c user.name=qnx-mac-test -c user.email=test@example.invalid -c commit.gpgsign=false \
  -c tag.gpgsign=false "$@" >/dev/null 2>&1; }
mkdir -p "$work/checkout"
(cd "$source_tree" && cp -pR bin libexec share "$work/checkout/") && rm -f "$work/checkout/libexec/qnx-mac/install.conf"
gitq init -q && gitq add -A && gitq commit -q -m one
checkout_version() { "$work/checkout/bin/qnx-mac" --version 2>&1; }
short="$(git -C "$work/checkout" rev-parse --short=7 HEAD)"
[[ "$(checkout_version)" == "qnx-mac $version-g$short (checkout $work/checkout)" ]]
verdict "checkout: before any tag, --version is the release and the commit"
gitq tag -a v0.1.0 -m 0.1.0
[[ "$(checkout_version)" == "qnx-mac 0.1.0 (checkout $work/checkout)" ]]
verdict "checkout: on a tag, --version is the tag's version"
echo >>"$work/checkout/share/qnx-mac/VERSION.note" && gitq add -A && gitq commit -q -m two
short="$(git -C "$work/checkout" rev-parse --short HEAD)"
[[ "$(checkout_version)" == "qnx-mac 0.1.0-1-g$short (checkout $work/checkout)" ]]
verdict "checkout: after the tag, --version is what git describe says"
echo changed >>"$work/checkout/share/qnx-mac/VERSION.note"
"$work/checkout/bin/qnx-mac" version --json >"$out" 2>&1
[[ "$(checkout_version)" == "qnx-mac 0.1.0-1-g$short-dirty (checkout $work/checkout)" ]] && is_json &&
  [[ "$(json_get 'j["version"], j["release"], j["install"], j["commit"] == sys.argv[2], j["dirty"]' "$(git -C "$work/checkout" rev-parse HEAD)")" == \
    "0.1.0-1-g$short-dirty $version checkout True True" ]]
verdict "checkout: with a change, -dirty, and version --json's commit and dirty"

cd "$root" || exit 1
echo
if [[ $failures -eq 0 ]]; then
  echo "install: all passed"
else
  echo "install: $failures failed"
  exit 1
fi
