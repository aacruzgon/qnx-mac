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
unset QNX_MAC_CORE_STORE QNX_MAC_MCP_TARGET QNX_MAC_COVERAGE CLAUDE_CONFIG_DIR CODEX_HOME COPILOT_HOME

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
  # uninstall --client <c> [--print] --json answers from FAKE_MCP (client=state ...), absent by
  # default, and records the call in $FAKE_DIR/mcp-calls.
  cat >"$keg/libexec/qnx-mac/qnx-mac-mcp" <<'STUB'
#!/bin/bash
if [[ "$1" == uninstall ]]; then
  echo "$*" >>"$FAKE_DIR/mcp-calls"
  state=absent
  for pair in ${FAKE_MCP:-}; do [[ "${pair%%=*}" != "$3" ]] || state="${pair#*=}"; done
  [[ "$state" != would_remove || " $* " != *" --print "* ]] || true
  [[ " $* " == *" --print "* || "$state" != would_remove ]] || state=removed
  printf '{"ok":true,"client":"%s","scope":"user","state":"%s","file":null,"command":null,"detail":"%s: %s"}\n' "$3" "$state" "$3" "$state"
  exit 0
fi
echo "stub-mcp $*"
STUB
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

# -------------------------------------------------------------------------------------------- uninstall

# A home with everything qnx-mac leaves, in a scratch HOME. Only fake docker and the stub server: the
# PATH has neither the person's claude nor codex, nor their docker.
# uhome <case>: makes it, in $work/<case>; sets $u (its HOME) and $uq (its QNX_MAC_HOME).
uhome() {
  u="$work/$1/home" uq="$work/$1/home/.qnx-mac"
  mkdir -p "$uq/qnx800/target/qnx/usr/include" "$uq/qnx800/gcc" "$uq/vm/image" "$uq/cores/prog-1" "$uq/logs" \
    "$uq/coverage/runtime/23.1.5" "$uq/coverage/src" "$uq/tools" "$work/$1/fake" "$work/$1/cwd"
  echo h >"$uq/qnx800/target/qnx/usr/include/x.h"
  : >"$uq/vm/vm.lock"
  echo '{}' >"$uq/cores/prog-1/info.json"
  : >"$uq/logs/setup.log"
  : >"$uq/coverage/runtime/23.1.5/libclang_rt.profile.a"
  : >"$uq/tools/qnx-mac-slog-0123456789abcdef"
  uq_case="$work/$1"
  env HOME="$u" PATH="$prefix/bin:/usr/bin:/bin" qnx-mac skill install --claude >/dev/null 2>&1
}
# un <args>: the installed qnx-mac uninstall in the case's home and directory, without a terminal.
un() {
  (cd "$uq_case/cwd" && env HOME="$u" QNX_MAC_HOME="$uq" PATH="$fakebin:$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    FAKE_DIR="$uq_case/fake" qnx-mac uninstall "$@" </dev/null >"$out" 2>"$out.err")
}
items() { json_get '" ".join(sorted(i["kind"] + ":" + i["state"] for i in j["items"]))'; }

uhome dry
FAKE_MCP="claude-desktop=would_remove codex=foreign" un --dry-run --json && is_json &&
  [[ "$(items)" == "cores:would_remove coverage:would_remove image:would_remove logs:would_remove mcp-entry:left mcp-entry:would_remove skill-link:would_remove target-files:would_remove tools:would_remove vm:would_remove volume:would_remove" ]] &&
  [[ "$(json_get 'j["next"]')" == "['brew uninstall qnx-mac', 'brew untap aacruzgon/qnx-mac']" ]] &&
  [[ -d "$uq/qnx800" && -d "$uq/cores" && -L "$u/.claude/skills/qnx-mac" ]] &&
  ! grep -q ' rm ' "$uq_case/fake/calls" && ! grep -qv -- '--print' "$uq_case/fake/mcp-calls"
verdict "uninstall --dry-run --json lists exactly what is there, and removes nothing"
FAKE_MCP="claude-desktop=would_remove" un --dry-run
grep -q 'would_remove.*the target files copied from the SDP' "$out" && grep -q 'brew uninstall qnx-mac && brew untap aacruzgon/qnx-mac' "$out"
verdict "uninstall --dry-run's text says what it would remove and how to remove qnx-mac itself"

un
[[ $? == 2 ]] && grep -q 'give --yes' "$out.err" && [[ -d "$uq/qnx800" ]]
verdict "uninstall without a terminal or --yes: 2, nothing removed"
un --json
[[ $? == 2 && -d "$uq/qnx800" ]]
verdict "uninstall --json without --yes: 2, nothing removed"
un --bogus
[[ $? == 2 ]] && grep -q 'unknown uninstall option: --bogus' "$out.err"
verdict "uninstall --bogus: a usage error"

: >"$uq_case/fake/mcp-calls"
FAKE_MCP="claude-desktop=would_remove" un --yes --keep-sdp --keep-cores --json && is_json &&
  [[ "$(items)" == "cores:kept coverage:removed image:removed logs:removed mcp-entry:removed skill-link:removed target-files:removed tools:removed vm:removed volume:kept" ]] &&
  [[ "$(ls -A "$uq")" == cores && -f "$uq/cores/prog-1/info.json" && ! -e "$u/.claude/skills/qnx-mac" ]] &&
  grep -q '^docker image rm sha256:fakeimage0123$' "$uq_case/fake/calls" && ! grep -q 'volume rm' "$uq_case/fake/calls" &&
  grep -qx 'uninstall --client claude-desktop --json' "$uq_case/fake/mcp-calls"
verdict "uninstall --yes --keep-sdp --keep-cores: removes the rest, keeps the volume and the cores"

uhome all
un --yes --json
[[ $? == 0 && ! -e "$uq" ]] && grep -q '^docker volume rm qnx-mac-sdp$' "$uq_case/fake/calls" &&
  [[ "$(json_get '[i["state"] for i in j["items"] if i["kind"] == "volume"][0]')" == removed ]]
verdict "uninstall --yes: the volume too, and the empty QNX_MAC_HOME"
un --json --yes && [[ "$(json_get 'len([i for i in j["items"] if i["state"] != "left"])')" == 2 ]]
verdict "uninstall again: only what is still there (the image and volume, which fake docker keeps)"

uhome foreign
echo mine >"$uq/logs/notes.txt"
mkdir -p "$uq_case/cwd/.vscode"
printf '# Written by qnx-mac editor for clangd\n' >"$uq_case/cwd/.clangd"
FAKE_MCP="zed=manual" un --yes --json
[[ $? == 1 && -f "$uq/logs/notes.txt" ]] &&
  [[ "$(json_get '[i["state"] for i in j["items"] if i["kind"] == "logs"][0]')" == left ]] &&
  [[ "$(json_get '[i["state"] for i in j["items"] if i["kind"] == "editor-files"][0]')" == left && -f "$uq_case/cwd/.clangd" ]] &&
  [[ "$(json_get '[i["state"] for i in j["items"] if i["target"] == "zed"][0]')" == manual ]]
verdict "uninstall leaves a folder with someone else's files, and editor files; a manual entry gives 1"

FAKE_RM=1 un --yes --json --keep-cores
[[ $? == 1 ]] && [[ "$(json_get '[i["state"] for i in j["items"] if i["kind"] == "image"][0]')" == failed ]]
verdict "uninstall: what docker couldn't remove is failed, and gives 1"

uhome self
(cd "$uq_case/cwd" && env HOME="$u" QNX_MAC_HOME="$u" PATH="$fakebin:$prefix/bin:/usr/bin:/bin" FAKE_DIR="$uq_case/fake" \
  qnx-mac uninstall --yes >"$out" 2>&1)
[[ $? == 1 && -d "$uq/qnx800" ]] && grep -q 'the home directory or above it' "$out"
verdict "uninstall refuses a QNX_MAC_HOME that is the home directory"

uhome asked
(cd "$uq_case/cwd" && { sleep 1; printf 'n\n'; sleep 1; } | env HOME="$u" QNX_MAC_HOME="$uq" PATH="$fakebin:$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  FAKE_DIR="$uq_case/fake" script -q /dev/null qnx-mac uninstall >"$out" 2>&1)
grep -q 'Remove what is marked planned' "$out" && grep -q 'nothing removed' "$out" && [[ -d "$uq/qnx800" && -d "$uq/vm" ]] &&
  ! grep -q ' rm ' "$uq_case/fake/calls"
verdict "uninstall asks at a terminal, and no removes nothing"
(cd "$uq_case/cwd" && { sleep 1; printf 'y\n'; sleep 1; printf 'n\n'; sleep 1; } | env HOME="$u" QNX_MAC_HOME="$uq" PATH="$fakebin:$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  FAKE_DIR="$uq_case/fake" script -q /dev/null qnx-mac uninstall >"$out" 2>&1)
grep -q "Remove the SDP's volume" "$out" && [[ ! -e "$uq/qnx800" ]] && ! grep -q 'volume rm' "$uq_case/fake/calls" &&
  grep -q 'kept, as you answered' "$out"
verdict "uninstall at a terminal: yes, then no for the SDP's volume, keeps the volume"

# A checkout's last step is deleting it, which uninstall only says.
uhome checkout
(cd "$uq_case/cwd" && env HOME="$u" QNX_MAC_HOME="$uq" PATH="$fakebin:/usr/bin:/bin:/usr/sbin:/sbin" FAKE_DIR="$uq_case/fake" \
  "$work/checkout/bin/qnx-mac" uninstall --dry-run >"$out" 2>&1)
grep -qF "by deleting this checkout: rm -rf $work/checkout" "$out" && [[ -d "$work/checkout/bin" ]]
verdict "checkout: uninstall says to delete the checkout, and doesn't"

cd "$root" || exit 1
echo
if [[ $failures -eq 0 ]]; then
  echo "install: all passed"
else
  echo "install: $failures failed"
  exit 1
fi
