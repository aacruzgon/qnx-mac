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
  # default, with the file FAKE_MCP_FILES names (client=path ...), and records the call in
  # $FAKE_DIR/mcp-calls.
  cat >"$keg/libexec/qnx-mac/qnx-mac-mcp" <<'STUB'
#!/bin/bash
if [[ "$1" == uninstall ]]; then
  echo "$*" >>"$FAKE_DIR/mcp-calls"
  state=absent
  for pair in ${FAKE_MCP:-}; do [[ "${pair%%=*}" != "$3" ]] || state="${pair#*=}"; done
  file=null
  for pair in ${FAKE_MCP_FILES:-}; do [[ "${pair%%=*}" != "$3" ]] || file="\"${pair#*=}\""; done
  [[ "$state" != would_remove || " $* " != *" --print "* ]] || true
  [[ " $* " == *" --print "* || "$state" != would_remove ]] || state=removed
  printf '{"ok":true,"client":"%s","scope":"user","state":"%s","file":%s,"command":null,"detail":"%s: %s"}\n' "$3" "$state" "$file" "$3" "$state"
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

brew_qnx_mac mcp serve --max-runs 2 >"$out" 2>&1 && grep -qF "stub-mcp serve --qnx-mac $opt/bin/qnx-mac --max-runs 2" "$out"
verdict "installed: mcp serve runs the prebuilt server, with no build, and gives it the opt path's qnx-mac"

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

# cargo --print-config's output goes into the person's .cargo/config.toml: every path in it is the
# opt path's (checked again after the upgrade below).
mkdir -p .cargo
brew_qnx_mac cargo --print-config >.cargo/config.toml 2>"$out" &&
  grep -qF "linker = \"$opt/bin/qnx-clang\"" .cargo/config.toml &&
  grep -qF "runner = [\"$opt/libexec/qnx-mac/cargo-runner\", \"--\"]" .cargo/config.toml &&
  grep -qF "CC_aarch64_unknown_qnx = \"$opt/bin/qnx-clang\"" .cargo/config.toml &&
  grep -qF "AR_aarch64_unknown_qnx = \"$opt/bin/qnx-ar\"" .cargo/config.toml &&
  cellar_free .cargo/config.toml
verdict "installed: cargo --print-config names the opt path, never the Cellar"
brew_qnx_mac cargo --coverage --print-config >"$work/coverage-config.toml" 2>"$out" &&
  grep -qF "rustc-workspace-wrapper = \"$opt/libexec/qnx-mac/coverage-rustc\"" "$work/coverage-config.toml" &&
  cellar_free "$work/coverage-config.toml"
verdict "installed: cargo --coverage --print-config names the opt path's coverage-rustc"

# A real MCP server, when one is built in this checkout, started before the upgrade below: its
# qnx_doctor must still run qnx-mac after the first version's folder is gone (mcp_session).
mcp_real=""
for candidate in "$root/mcp/target/release/qnx-mac-mcp" "$root/mcp/target/debug/qnx-mac-mcp"; do
  [[ -x "$candidate" ]] && { mcp_real="$candidate"; break; }
done

# An upgrade: a second version's folder, opt relinked to it, and the first one's folder removed, as
# brew upgrade and brew cleanup do. What the first version wrote still works.
upgrade() { make_prefix "$prefix" 9.9.9 && rm -rf "${keg:?}"; }
if [[ -n "$mcp_real" ]]; then
  # mcp_session: the server through opt's qnx-mac mcp serve; qnx_doctor, then the upgrade and brew
  # cleanup, then qnx_doctor again. Prints each call's text, one per line, as JSON strings.
  cp "$keg/libexec/qnx-mac/qnx-mac-mcp" "$work/mcp-stub"
  cp "$mcp_real" "$keg/libexec/qnx-mac/qnx-mac-mcp"
  export -f upgrade make_prefix
  export prefix keg source_tree
  env HOME="$work/home" QNX_MAC_HOME="$work/home/.qnx-mac" PATH="$fakebin:$prefix/bin:$PATH" FAKE_DIR="$work/fake" \
    python3 - "$prefix/bin/qnx-mac" >"$out" 2>"$out.err" <<'PY'
import json, subprocess, sys
server = subprocess.Popen([sys.argv[1], "mcp", "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
def call(n, method, params):
    server.stdin.write(json.dumps({"jsonrpc": "2.0", "id": n, "method": method, "params": params}) + "\n")
    server.stdin.flush()
    while True:
        reply = json.loads(server.stdout.readline())
        if reply.get("id") == n:
            return reply
call(1, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "install-test", "version": "0"}})
server.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
for n in (2, 3):
    if n == 3:
        subprocess.run(["bash", "-c", "upgrade"], check=True)
    result = call(n, "tools/call", {"name": "qnx_doctor", "arguments": {}})["result"]
    text = " ".join(c.get("text", "") for c in result.get("content", []))
    print(json.dumps({"error": result.get("isError", False), "text": text[:300]}))
# The skill, read again from disk at each request, from the opt path.
skill = call(4, "resources/read", {"uri": "skill://qnx-mac/SKILL.md"})["result"]["contents"][0]["text"]
print(json.dumps({"skill": skill.startswith("---")}))
server.stdin.close()
server.wait(timeout=30)
PY
  status=$?
  cat "$out.err" >>"$out"
  [[ $status == 0 && "$(sed -n 2p "$out")" == *'\"version\":\"9.9.9\"'* && "$(sed -n 3p "$out")" == '{"skill": true}' ]] &&
    ! grep -q "Couldn't run" "$out" && grep -qF "folder=$opt/share/qnx-mac/skills/qnx-mac" "$out.err" &&
    ! grep -q "can't be served now" "$out.err"
  verdict "installed: an MCP server started before an upgrade and brew cleanup still runs qnx_doctor and serves the skill"
  cp "$work/mcp-stub" "$prefix/Cellar/qnx-mac/9.9.9/libexec/qnx-mac/qnx-mac-mcp"
else
  echo "skip installed: an MCP server across an upgrade (no built server in $root/mcp/target: qnx-mac mcp build)"
  upgrade
fi
gdb_path="$(sed -n 's|^ *"miDebuggerPath": "\(.*\)",$|\1|p' .vscode/launch.json | head -1)"
echo "miDebuggerPath: $gdb_path" >"$out"
[[ -n "$gdb_path" && -x "$gdb_path" ]] &&
  [[ -d "$opt/share/qnx-mac/include" && -e "$work/home/.claude/skills/qnx-mac/SKILL.md" ]] &&
  [[ -f "$(sed -n 's|^set(_qnx_mac_toolchain "\(.*\)")$|\1|p' "$work/new-project/cmake/qnx-mac.local.cmake")" ]]
verdict "installed: after an upgrade and brew cleanup, the paths written before still lead to qnx-mac"
for tool in "$(sed -n 's|^linker = "\(.*\)"$|\1|p' .cargo/config.toml)" \
  "$(sed -n 's|^runner = \["\([^"]*\)".*|\1|p' .cargo/config.toml)"; do
  echo "cargo config: $tool" >>"$out"
  [[ -n "$tool" && -x "$tool" ]] || false
done
verdict "installed: after an upgrade and brew cleanup, cargo --print-config's linker and runner are there"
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
(cd "$source_tree" && cp -pR bin libexec share container "$work/checkout/") && rm -f "$work/checkout/libexec/qnx-mac/install.conf"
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

# ---------------------------------------------------------------------------------- doctor's update checks

# dr <qnx-mac> [VAR=value...]: doctor --json in the scratch home, from the project directory, with fake
# docker and a fake ps first on PATH; $out holds the JSON.
dr() {
  local qnx_mac="$1"
  shift
  (cd "$work/project" && env HOME="$work/home" QNX_MAC_HOME="$work/home/.qnx-mac" PATH="$fakebin:$prefix/bin:$PATH" \
    FAKE_DIR="$work/fake" "$@" "$qnx_mac" doctor --json >"$out" 2>/dev/null)
}
check_of() { json_get "[(c[\"status\"], c[\"detail\"], c.get(\"fix\", \"\")) for c in j[\"checks\"] if c[\"name\"] == \"$1\"][0]"; }
context="$({ printf 'HOST_UID=%s HOST_GID=%s\n' "$(id -u)" "$(id -g)"; cat "$source_tree/container/Dockerfile"; } | shasum -a 256 | cut -d' ' -f1)"

# The image's build reads nothing from container/ but the Dockerfile, which the label hashes.
! grep -qiE '^[[:space:]]*(COPY|ADD)[[:space:]]' "$source_tree/container/Dockerfile"
verdict "the Dockerfile copies no file into the image, so its label hashes all the build reads"

dr qnx-mac FAKE_IMAGE_LABEL="$context"
[[ "$(check_of tools-image)" == "ok qnx-mac-tools:8.0, built from this qnx-mac's Dockerfile " ]]
verdict "doctor: an image labelled with this Dockerfile's hash is ok"
dr qnx-mac FAKE_IMAGE_LABEL=0123
[[ "$(check_of tools-image)" == "warn qnx-mac-tools:8.0 was built from another version of qnx-mac's Dockerfile qnx-mac setup --sync-only"* ]] &&
  [[ "$(json_get 'j["ok"]')" == True ]]
verdict "doctor: an image labelled with another hash: warn, setup --sync-only, doctor still ok"
dr qnx-mac
[[ "$(check_of tools-image)" == "warn qnx-mac-tools:8.0 was built by a qnx-mac older than 0.1.0, which didn't label its images"*"setup --sync-only"* ]]
verdict "doctor, installed: an image without a label can't be dated: warn, setup --sync-only"
dr "$work/checkout/bin/qnx-mac" FAKE_IMAGE_CREATED=2099-01-01T00:00:00Z
[[ "$(check_of tools-image)" == "ok qnx-mac-tools:8.0, built after the Dockerfile last changed ($(date +%Y-%m-%d)) " ]]
verdict "doctor, checkout: an unlabelled image built after the Dockerfile's last commit is ok, no fix"
dr "$work/checkout/bin/qnx-mac" FAKE_IMAGE_CREATED=2026-01-01T09:00:00.5-05:00
[[ "$(check_of tools-image)" == "warn qnx-mac-tools:8.0 is older than the last change to qnx-mac's Dockerfile"*"setup --sync-only"* ]]
verdict "doctor, checkout: an unlabelled image older than the Dockerfile's last commit: warn"
echo '# changed' >>"$work/checkout/container/Dockerfile"
dr "$work/checkout/bin/qnx-mac" FAKE_IMAGE_CREATED=2099-01-01T00:00:00Z
[[ "$(check_of tools-image)" == "warn"* ]]
verdict "doctor, checkout: a Dockerfile changed in the working tree makes an unlabelled image stale"
gitq checkout -- container/Dockerfile

# The persistent VM: a process that ps calls QEMU, with the command line the test chooses.
cat >"$fakebin/ps" <<'PS'
#!/bin/bash
# ps for doctor's VM check: the command line of FAKE_PS_PID is FAKE_PS_COMMAND.
if [[ -n "${FAKE_PS_PID:-}" && " $* " == *" -p $FAKE_PS_PID "* && " $* " == *command=* ]]; then
  if [[ " $* " == *lstart=,command=* ]]; then
    printf '%s %s\n' "$(LC_ALL=C /bin/ps -p "$FAKE_PS_PID" -o lstart=)" "$FAKE_PS_COMMAND"
  else
    printf '%s\n' "$FAKE_PS_COMMAND"
  fi
  exit 0
fi
exec /bin/ps "$@"
PS
chmod +x "$fakebin/ps"
sleep 120 &
vm_pid=$!
vmdir="$work/home/.qnx-mac/vm/persistent"
mkdir -p "$vmdir"
printf 'state=running\npid=%s\nstarted=%s\nssh_port=2222\n' "$vm_pid" "$(LC_ALL=C ps -p "$vm_pid" -o lstart=)" >"$vmdir/state"
# What vm start runs now, from qnx-mac's own function.
now_command="$(env HOME="$work/home" QNX_MAC_HOME="$work/home/.qnx-mac" PATH="$fakebin:$PATH" FAKE_DIR="$work/fake" \
  bash -c 'source "$1"; vm_qemu_args 2222; printf "qemu-system-aarch64 %s" "${VM_QEMU_ARGS[*]}"' _ "$opt/bin/qnx-mac")"
fingerprint="$(env HOME="$work/home" QNX_MAC_HOME="$work/home/.qnx-mac" PATH="$fakebin:$PATH" FAKE_DIR="$work/fake" \
  bash -c 'source "$1"; vm_fingerprint' _ "$opt/bin/qnx-mac")"
echo "$fingerprint" >"$vmdir/image-fingerprint"
dr qnx-mac FAKE_PS_PID="$vm_pid" FAKE_PS_COMMAND="$now_command"
[[ "$(check_of persistent-vm)" == "ok running (process $vm_pid), up to date " ]]
verdict "doctor: a persistent VM started with this qnx-mac's QEMU options and image is ok"
dr qnx-mac FAKE_PS_PID="$vm_pid" FAKE_PS_COMMAND="${now_command/-monitor none/-qmp unix:qmp.sock,server=on,wait=off -monitor none}"
[[ "$(check_of persistent-vm)" == "warn running, but started by an earlier qnx-mac with other QEMU options (process $vm_pid) qnx-mac vm stop && qnx-mac vm start" ]]
verdict "doctor: a persistent VM started with other QEMU options: warn, vm stop and vm start"
echo old >"$vmdir/image-fingerprint"
dr qnx-mac FAKE_PS_PID="$vm_pid" FAKE_PS_COMMAND="$now_command"
[[ "$(check_of persistent-vm)" == "warn running, with an image that is out of date qnx-mac vm stop && qnx-mac vm start (rebuilds it)" ]]
verdict "doctor: a persistent VM whose image is out of date: warn"
kill "$vm_pid" 2>/dev/null
wait "$vm_pid" 2>/dev/null
rm -rf "${vmdir:?}"
dr qnx-mac
[[ "$(check_of persistent-vm)" == "ok not running " ]]
verdict "doctor: no persistent VM is ok"

# The project's .clangd, which editor wrote above with the opt path.
dr qnx-mac
[[ "$(check_of editor-files)" == "ok ./.clangd has the drivers' flags " ]]
verdict "doctor: the current directory's .clangd with the drivers' flags is ok"
cp "$work/project/.clangd" "$work/clangd.saved"
sed -i '' "s|$opt/share/qnx-mac/include|$keg/share/qnx-mac/include|" "$work/project/.clangd"
dr qnx-mac
[[ "$(check_of editor-files)" == "warn ./.clangd doesn't have the flags this qnx-mac's drivers compile with"*"qnx-mac editor --force"* ]]
verdict "doctor: a .clangd that names another qnx-mac's headers: warn, editor --force"
echo 'CompileFlags: {Add: [-DMINE]}' >"$work/project/.clangd"
dr qnx-mac
[[ "$(json_get 'len([c for c in j["checks"] if c["name"] == "editor-files"])')" == 0 ]]
verdict "doctor: a .clangd that qnx-mac didn't write isn't checked"
mv "$work/clangd.saved" "$work/project/.clangd"

# -------------------------------------------------------------------------------------------- uninstall

# Every name qnx-mac writes in its home, one per line: the file (in QNX_MAC_HOME), then the writer's
# file and a piece of its code that makes the name, tab-separated. uhome builds its home from this
# list, and the first case below checks that each writer still has that code, so a name a writer adds
# or renames is a failure here until this list (and UNINSTALL_OURS in bin/qnx-mac) has it. Not here:
# setup.XXXXXX (setup's copy of the installer, which its trap removes), recordings (the person's).
# shellcheck disable=SC2016  # the writers' code, as it is written
UHOME_WRITERS='qnx800/.clangd	bin/qnx-mac	"$QNX_MAC_SYSROOT/.clangd"
qnx800/target/qnx/usr/include/x.h	container/sync-target.sh	"$QNX_TARGET/usr/include" /out/target/qnx/usr/
qnx800/target/qnx/aarch64le/lib/libc.so	container/sync-target.sh	"$QNX_TARGET/aarch64le/lib" /out/target/qnx/aarch64le/
qnx800/target/qnx/aarch64le/usr/lib/libm.so	container/sync-target.sh	"$QNX_TARGET/aarch64le/usr/lib" /out/target/qnx/aarch64le/usr/
qnx800/target/qnx/etc/qversion	container/sync-target.sh	"$QNX_TARGET/etc/qversion" /out/target/qnx/etc/
qnx800/gcc/crtbegin.o	container/sync-target.sh	"$gcc_dir"/crtbegin.o
qnx800/gcc/crtend.o	container/sync-target.sh	"$gcc_dir"/crtend.o
qnx800/gcc/libgcc.a	container/sync-target.sh	"$gcc_dir"/libgcc.a
qnx800/gcc/libgcc_eh.a	container/sync-target.sh	"$gcc_dir"/libgcc_eh.a
vm/vm.lock	bin/qnx-mac	exec 9>>"$vm/vm.lock"
vm/vm.lock.owner	bin/qnx-mac	> "$vm/vm.lock.owner"
vm/oneshot-qemu	bin/qnx-mac	> "$vm/oneshot-qemu"
vm/console.log	bin/qnx-mac	: > "$vm/console.log"
vm/qemu.log	bin/qnx-mac	>"$vm/qemu.log"
vm/image-build.log	bin/qnx-mac	run_wait --log "$vm/image-build.log"
vm/core-run	bin/qnx-mac	core_run_file "$vm/core-run"
vm/watch-result	bin/qnx-mac	"$vm/watch-result"
vm/output/stdout	bin/qnx-mac	mkdir "$vm/output"
vm/payload/.qnx-mac-run	bin/qnx-mac	> "$vm/payload/.qnx-mac-run"
vm/image/local/options	bin/qnx-mac	mkdir -p "$vm/payload" "$vm/image/local/snippets"
vm/image-files/snippets/system_files.custom	bin/qnx-mac	mkdir -p "$1/image-files/snippets"
vm/core.AbC123/core	libexec/qnx-mac/watch-console.pl	tempdir('\''core.XXXXXX'\'', DIR => File::Basename::dirname($log)
vm/cargo-runner.lock	libexec/qnx-mac/cargo-runner	exec 8>>"$QNX_MAC_HOME/vm/cargo-runner.lock"
vm/trace.lock	bin/qnx-mac	exec 8>>"$VM_HOME/trace.lock"
vm/trace.lock.owner	bin/qnx-mac	> "$VM_HOME/trace.lock.owner"
vm/persistent/state	bin/qnx-mac	VM_STATE="$VM_P/state"
vm/persistent/state.4242	bin/qnx-mac	$VM_STATE.$$
vm/persistent/id_ed25519	bin/qnx-mac	VM_KEY="$VM_P/id_ed25519"
vm/persistent/id_ed25519.pub	bin/qnx-mac	$VM_KEY.pub
vm/persistent/known_hosts	bin/qnx-mac	VM_KNOWN_HOSTS="$VM_P/known_hosts"
vm/persistent/console.log	bin/qnx-mac	"$VM_P/console.log"
vm/persistent/qemu.log	bin/qnx-mac	"$VM_P/qemu.log"
vm/persistent/image-build.log	bin/qnx-mac	"$VM_P/image-build.log"
vm/persistent/image-fingerprint	bin/qnx-mac	"$VM_P/image-fingerprint"
vm/persistent/image-tools-id	bin/qnx-mac	"$VM_P/image-tools-id"
vm/persistent/image/output/ifs.bin	bin/qnx-mac	"$VM_P/image/output/ifs.bin"
vm/persistent/image-files/snippets/post_start.custom	bin/qnx-mac	image_manifest "$VM_HOME" persistent/image-files
vm/persistent/control/fwd.master	libexec/qnx-mac/vm-forward.pl	my $master_file = "$control/fwd.master";
vm/persistent/serial/2.lock	libexec/qnx-mac/serial-bridge.pl	my $serial_dir = "$vm_dir/serial";
vm/persistent/forwards	libexec/qnx-mac/vm-forward.pl	my $list_file = '\''forwards'\'';
vm/persistent/forwards.lock	libexec/qnx-mac/vm-forward.pl	take_lock('\''forwards.lock'\''
vm/persistent/forwards.4242.tmp	libexec/qnx-mac/vm-forward.pl	my $tmp = "$list_file.$$.tmp";
vm/persistent/run.4242.AbC123/core-run	bin/qnx-mac	mktemp -d "$VM_P/run.$$.XXXXXX"
vm/persistent/debug.AbC123/known_hosts	bin/qnx-mac	mktemp -d "$VM_P/debug.XXXXXX"
cores/.lock	libexec/qnx-mac/CoreStore.pm	"$self->{dir}/.lock"
cores/.pull.AbC123	bin/qnx-mac	mktemp "$CORE_STORE/.pull.XXXXXX"
cores/prog-20261213-000000-42/info.json	libexec/qnx-mac/CoreStore.pm	"$dir/info.json"
cores/prog-20261213-000000-42/core	libexec/qnx-mac/CoreStore.pm	"$dir/core"
cores/prog-20261213-000000-42/program/prog	libexec/qnx-mac/CoreStore.pm	"$dir/program/$base_name"
logs/setup.log	bin/qnx-mac	log="$QNX_MAC_HOME/logs/setup.log"
coverage/.lock	libexec/qnx-mac/coverage-runtime	"$base/.lock"
coverage/runtime/21.1.5/libclang_rt.profile.a	libexec/qnx-mac/coverage-runtime	out="$base/runtime/$version"
coverage/runtime/.build.4242/out/obj/x.o	libexec/qnx-mac/coverage-runtime	work="$base/runtime/.build.$$"
coverage/src/llvmorg-21.1.5/.qnx-mac-fetched	libexec/qnx-mac/coverage-runtime	"$base/src/$tag/.qnx-mac-fetched"
tools/.qnx-mac-slog.lock	bin/qnx-mac	"$dir/.qnx-mac-slog.lock"
tools/qnx-mac-slog-0123456789abcdef	bin/qnx-mac	out="$QNX_MAC_HOME/tools/qnx-mac-slog-$key"
tools/qnx-mac-slog-fedcba9876543210.4242	bin/qnx-mac	-o "$out.$$"
serial/devices/cu.usbserial-1.lock	libexec/qnx-mac/serial-bridge.pl	return "$devices_dir/$name.lock";'

# Each writer still has the code the list names.
missing=""
while IFS=$'\t' read -r path writer code; do
  grep -qF -- "$code" "$root/$writer" || missing+="$path: $writer has no $code"$'\n'
done <<<"$UHOME_WRITERS"
[[ -z "$missing" ]] || printf '%s' "$missing" >"$out"
[[ -z "$missing" ]]
verdict "uninstall's test home has every name qnx-mac's writers make there"

# A home with everything qnx-mac leaves, in a scratch HOME. Only fake docker and the stub server: the
# PATH has neither the person's claude nor codex, nor their docker.
# uhome <case>: makes it, in $work/<case>; sets $u (its HOME) and $uq (its QNX_MAC_HOME).
uhome() {
  u="$work/$1/home" uq="$work/$1/home/.qnx-mac"
  mkdir -p "$work/$1/fake" "$work/$1/cwd"
  local path writer code
  while IFS=$'\t' read -r path writer code; do
    mkdir -p "$(dirname "$uq/$path")" && echo "$writer" >"$uq/$path"
  done <<<"$UHOME_WRITERS"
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
  [[ "$(items)" == "cores:would_remove coverage:would_remove home:would_remove image:would_remove logs:would_remove mcp-entry:left mcp-entry:would_remove serial:would_remove skill-link:would_remove target-files:would_remove tools:would_remove vm:would_remove volume:would_remove" ]] &&
  [[ "$(json_get 'j["next"]')" == "['brew uninstall qnx-mac', 'brew untap aacruzgon/qnx-mac']" ]] &&
  [[ -d "$uq/qnx800" && -d "$uq/cores" && -L "$u/.claude/skills/qnx-mac" ]] &&
  ! grep -q ' rm ' "$uq_case/fake/calls" && ! grep -qv -- '--print' "$uq_case/fake/mcp-calls"
verdict "uninstall --dry-run --json lists exactly what is there, and removes nothing"
FAKE_MCP="claude-desktop=would_remove" un --dry-run
grep -q 'would_remove.*the target files copied from the SDP' "$out" && grep -q 'brew uninstall qnx-mac && brew untap aacruzgon/qnx-mac' "$out"
verdict "uninstall --dry-run's text says what it would remove and how to remove qnx-mac itself"
# Every row's description starts in the same column, would_remove's and left's alike.
[[ "$(grep -E '^  (would_remove|left) ' "$out" | sed -E 's/^(  [a-z_]+ +).*/\1/' | awk '{ print length }' | sort -u)" == 15 ]]
verdict "uninstall --dry-run's rows line up"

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
  [[ "$(items)" == "cores:kept coverage:removed home:left image:removed logs:removed mcp-entry:removed serial:removed skill-link:removed target-files:removed tools:removed vm:removed volume:kept" ]] &&
  [[ "$(ls -A "$uq")" == cores && -f "$uq/cores/prog-20261213-000000-42/info.json" && ! -e "$u/.claude/skills/qnx-mac" ]] &&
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
  [[ "$(json_get '[i["state"] for i in j["items"] if i["kind"] == "logs"][0]')" == manual ]] &&
  [[ "$(json_get '[i["state"] for i in j["items"] if i["kind"] == "editor-files"][0]')" == left && -f "$uq_case/cwd/.clangd" ]] &&
  [[ "$(json_get '[i["state"] for i in j["items"] if i["target"] == "zed"][0]')" == manual ]]
verdict "uninstall leaves a folder with someone else's files, and editor files; a manual entry gives 1"

# The person's own files in qnx-mac's folders: each folder stays whole, named with what is in the
# way, and the run gives 1; nothing of the person's goes.
uhome own
echo notes >"$uq/qnx800/NOTES.txt"
echo thesis >"$uq/vm/thesis.tex"
mkdir -p "$uq/cores/.git" && echo ref >"$uq/cores/.git/HEAD"
mkdir -p "$uq/vm/persistent" && echo mine >"$uq/vm/persistent/notes.md"
state_of() { json_get "[i[\"state\"] + \" \" + (i[\"note\"] or \"\") for i in j[\"items\"] if i[\"kind\"] == \"$1\"][0]"; }
un --yes --json
[[ $? == 1 && -f "$uq/qnx800/NOTES.txt" && -f "$uq/qnx800/target/qnx/usr/include/x.h" && -f "$uq/vm/thesis.tex" &&
  -f "$uq/cores/.git/HEAD" && -f "$uq/cores/prog-20261213-000000-42/info.json" && -f "$uq/vm/persistent/notes.md" ]] &&
  [[ "$(state_of target-files)" == "manual "*NOTES.txt* && "$(state_of vm)" == "manual "*persistent/notes.md* ]] &&
  [[ "$(state_of vm)" == *thesis.tex* && "$(state_of cores)" == "manual "*.git* ]] &&
  [[ "$(state_of logs)" == "removed "* && "$(state_of home)" == "left "*qnx800* && -d "$uq" ]]
verdict "uninstall leaves qnx800, vm and cores that hold the person's files, names them, and gives 1"

# Names made of newlines, or ending in one (runtime\n looks like coverage's runtime), are names like
# any other: each folder that holds one stays whole and is named, with the newlines escaped.
uhome newline
nl=$'\n'
mkdir "$uq/vm/$nl" "$uq/logs/$nl$nl" "$uq/coverage/runtime$nl" "$uq/$nl"
echo thesis >"$uq/vm/$nl/thesis.tex"
echo notes >"$uq/logs/$nl$nl/notes.txt"
echo data >"$uq/coverage/runtime$nl/data.txt"
echo top >"$uq/$nl/top.txt"
un --dry-run --json
[[ $? == 1 && "$(state_of vm)" == 'manual '*'\n'* && "$(state_of logs)" == 'manual '*'\n\n'* &&
  "$(state_of coverage)" == 'manual '*'runtime\n'* && "$(state_of home)" == 'left '*'\n'* ]]
verdict "uninstall --dry-run: folders that hold names made of newlines, or ending in one, are manual"
un --yes --json
[[ $? == 1 && "$(cat "$uq/vm/$nl/thesis.tex" "$uq/logs/$nl$nl/notes.txt" "$uq/coverage/runtime$nl/data.txt" "$uq/$nl/top.txt")" == "thesis${nl}notes${nl}data${nl}top" ]] &&
  [[ "$(state_of vm)" == manual* && "$(state_of logs)" == manual* && "$(state_of coverage)" == manual* && "$(state_of home)" == left* ]] &&
  [[ -f "$uq/vm/vm.lock" && -f "$uq/logs/setup.log" && -f "$uq/coverage/.lock" ]]
verdict "uninstall --yes: folders that hold names made of newlines, or ending in one, stay whole"

# Links in qnx-mac's folders to the person's files and folders, read-only ones among them: uninstall
# removes the links and never follows them (what they lead to keeps its contents, modes and change
# times). A writable folder with a read-only file in it is one a removal that followed links could
# empty.
uhome links
mine="$uq_case/mine"
mkdir -p "$mine/d1" "$mine/d2/sub" "$mine/d3"
echo one >"$mine/d1/file" && echo two >"$mine/d2/sub/file" && echo three >"$mine/d3/qversion"
echo four >"$mine/f1" && echo five >"$mine/f2"
chmod 444 "$mine/d1/file" "$mine/d2/sub/file" "$mine/f1" "$mine/f2" && chmod 555 "$mine/d2/sub" "$mine/d2"
rm -rf "${uq:?}/vm/image" "${uq:?}/vm/persistent/serial" "${uq:?}/qnx800/target/qnx/etc" \
  "${uq:?}/cores/prog-20261213-000000-42/core" "${uq:?}/tools/qnx-mac-slog-0123456789abcdef"
ln -s "$mine/d1" "$uq/vm/image"
ln -s "$mine/d2" "$uq/vm/persistent/serial"
ln -s "$mine/d3" "$uq/qnx800/target/qnx/etc"
ln -s "$mine/f1" "$uq/cores/prog-20261213-000000-42/core"
ln -s "$mine/f2" "$uq/tools/qnx-mac-slog-0123456789abcdef"
# mine_state: every path under mine with its mode and change time, and every file's checksum.
mine_state() { (cd "$mine" && find . -print0 | sort -z | xargs -0 stat -f '%N %p %.9Fc' && find . -type f -print0 | sort -z | xargs -0 shasum); }
mine_before="$(mine_state)"
un --yes --json
[[ $? == 0 && ! -e "$uq" && "$(mine_state)" == "$mine_before" && -n "$mine_before" ]] &&
  [[ "$(json_get '" ".join(sorted(i["kind"] for i in j["items"] if i["state"] == "removed"))')" == "cores coverage home image logs serial skill-link target-files tools vm volume" ]]
verdict "uninstall removes links in qnx-mac's folders, never what they lead to"
chmod -R u+w "$mine"

# A QNX_MAC_HOME that is a folder of the person's: qnx-mac's folders in it go, the folder stays.
uhome work
work_home="$u/Work"
mv "$uq" "$work_home" && echo mine >"$work_home/plan.txt" && mkdir -p "$u/Projects"
(cd "$uq_case/cwd" && env HOME="$u" QNX_MAC_HOME="$work_home" PATH="$fakebin:$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  FAKE_DIR="$uq_case/fake" qnx-mac uninstall --yes --json --keep-sdp </dev/null >"$out" 2>"$out.err")
[[ $? == 0 && -f "$work_home/plan.txt" && ! -e "$work_home/qnx800" && ! -e "$work_home/vm" ]] &&
  [[ "$(state_of home)" == "left "*".qnx-mac"* && "$(state_of image)" == removed* ]] &&
  grep -q '^docker image rm ' "$uq_case/fake/calls"
verdict "uninstall with QNX_MAC_HOME a folder of the person's: removes qnx-mac's folders and the tools image, keeps the folder"
rm -f "$work_home/plan.txt"
(cd "$uq_case/cwd" && env HOME="$u" QNX_MAC_HOME="$work_home" PATH="$fakebin:$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  FAKE_DIR="$uq_case/fake" qnx-mac uninstall --yes --json --keep-sdp </dev/null >"$out" 2>"$out.err")
[[ $? == 0 && -d "$work_home" ]] &&
  (cd "$uq_case/cwd" && env HOME="$u" QNX_MAC_HOME="$u/Projects" PATH="$fakebin:$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    FAKE_DIR="$uq_case/fake" qnx-mac uninstall --yes --json --keep-sdp </dev/null >"$out" 2>"$out.err") &&
  [[ -d "$u/Projects" && "$(state_of home)" == left* ]]
verdict "uninstall never removes an empty QNX_MAC_HOME that isn't named .qnx-mac"

# The tools image and the SDP's volume are every qnx-mac home's: a QNX_MAC_HOME that is neither
# ~/.qnx-mac nor holds qnx-mac's folders (an empty folder, the one above once emptied) keeps them,
# with why, even without --keep-sdp; so does one whose only qnx-mac folder holds the person's files.
: >"$uq_case/fake/calls"
mkdir -p "$u/Mixed/logs" && echo mine >"$u/Mixed/logs/notes.txt"
kept_all=true
for other in Projects Work Mixed; do
  (cd "$uq_case/cwd" && env HOME="$u" QNX_MAC_HOME="$u/$other" PATH="$fakebin:$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    FAKE_DIR="$uq_case/fake" qnx-mac uninstall --yes --json </dev/null >"$out" 2>"$out.err")
  status=$?
  [[ "$other" == Mixed && $status == 1 || $status == 0 ]] &&
    [[ "$(state_of image)" == "kept every qnx-mac home shares it, and $u/$other isn't one qnx-mac recognises"* ]] &&
    [[ "$(state_of volume)" == "kept every qnx-mac home shares it"*"QNX_MAC_HOME unset"* ]] || { kept_all=false; break; }
done
[[ "$kept_all" == true ]] && ! grep -q ' rm ' "$uq_case/fake/calls" && [[ -f "$u/Mixed/logs/notes.txt" ]]
verdict "uninstall with a QNX_MAC_HOME it doesn't recognise keeps the tools image and the SDP's volume, and says why"
(cd "$uq_case/cwd" && env HOME="$u" QNX_MAC_HOME="$u/Projects" PATH="$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  FAKE_DIR="$uq_case/fake" qnx-mac uninstall --dry-run --json </dev/null >"$out" 2>"$out.err")
[[ $? == 0 && "$(state_of docker)" == "kept not checked: every qnx-mac home shares them"* ]]
verdict "uninstall with a QNX_MAC_HOME it doesn't recognise and no docker: the image and volume are kept, not unknown"

# The core store inside vm: it goes (or stays) as the core store, and vm, which holds it, stays.
uhome nested
store="$uq/vm/persistent/run.1/cores"
mkdir -p "$store/prog-2" && echo '{}' >"$store/prog-2/info.json"
(cd "$uq_case/cwd" && env HOME="$u" QNX_MAC_HOME="$uq" QNX_MAC_CORE_STORE="$store" \
  PATH="$fakebin:$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" FAKE_DIR="$uq_case/fake" \
  qnx-mac uninstall --yes --json --keep-cores </dev/null >"$out" 2>"$out.err")
[[ $? == 1 && -f "$store/prog-2/info.json" && -d "$uq/vm/image" ]] &&
  [[ "$(state_of cores)" == kept* && "$(state_of vm)" == "manual "*"holds persistent/run.1/cores (the core store, QNX_MAC_CORE_STORE)"* ]]
verdict "uninstall with the core store inside vm: --keep-cores keeps it, and says vm stays because of it, by its path"

# A ~/.qnx-mac that is a link: qnx-mac's folders in the folder it leads to go, the link and the folder
# stay, and the list says why.
uhome linkhome
mkdir -p "$u/disk" && mv "$uq" "$u/disk/.qnx-mac" && ln -s "$u/disk/.qnx-mac" "$uq"
un --yes --json
[[ $? == 0 && -L "$uq" && -d "$u/disk/.qnx-mac" && ! -e "$u/disk/.qnx-mac/vm" ]] &&
  [[ "$(state_of home)" == "left it is a link (to $u/disk/.qnx-mac)"* ]]
verdict "uninstall with ~/.qnx-mac a link: removes qnx-mac's folders, keeps the link, and says it is one"

# The copies of a client's configuration that mcp install and an earlier uninstall kept beside it (the
# file a link leads to): listed as the person's, never removed.
uhome backups
mkdir -p "$u/cfg/real" && echo '{}' >"$u/cfg/real/desktop.json" && ln -s "$u/cfg/real/desktop.json" "$u/cfg/desktop.json"
echo before >"$u/cfg/real/desktop.json.qnx-mac-backup" && echo last >"$u/cfg/real/desktop.json.qnx-mac-uninstall-backup"
FAKE_MCP="claude-desktop=would_remove" FAKE_MCP_FILES="claude-desktop=$u/cfg/desktop.json" un --yes --json
[[ $? == 0 && "$(cat "$u/cfg/real/desktop.json.qnx-mac-backup" "$u/cfg/real/desktop.json.qnx-mac-uninstall-backup")" == "before${nl}last" ]] &&
  [[ "$(json_get '" ".join(sorted(i["state"] + ":" + i["target"] for i in j["items"] if i["kind"] == "mcp-backup"))')" == \
    "left:$u/cfg/real/desktop.json.qnx-mac-backup left:$u/cfg/real/desktop.json.qnx-mac-uninstall-backup" ]] &&
  [[ "$(state_of mcp-backup)" == *"never removes it"* ]] &&
  [[ "$(json_get '[i["note"] for i in j["items"] if i["kind"] == "mcp-entry"][0]')" == *"kept as $u/cfg/real/desktop.json.qnx-mac-uninstall-backup"* ]]
verdict "uninstall lists the copies mcp install and uninstall kept of a client's file, and keeps them"

# Serial recordings are the person's: listed, never removed; the serial devices' locks go.
uhome serial
mkdir -p "$uq/recordings" "$uq/serial/devices" && : >"$uq/recordings/board.pcapng" && : >"$uq/serial/devices/cu.x.lock"
un --yes --json
[[ $? == 0 && -f "$uq/recordings/board.pcapng" && ! -e "$uq/serial" ]] &&
  [[ "$(state_of recordings)" == left* && "$(state_of serial)" == removed* && "$(state_of home)" == "left "*recordings* ]]
verdict "uninstall keeps serial recordings and removes the serial devices' locks"

# No docker command on PATH: the image and the volume can't be checked, and that is said.
uhome nodocker
(cd "$uq_case/cwd" && env HOME="$u" QNX_MAC_HOME="$uq" PATH="$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  FAKE_DIR="$uq_case/fake" qnx-mac uninstall --dry-run --json </dev/null >"$out" 2>"$out.err")
[[ $? == 1 ]] && is_json && [[ "$(state_of docker)" == "unknown "* ]] &&
  [[ "$(json_get '[i["description"] for i in j["items"] if i["kind"] == "docker"][0]')" == *"no docker command on PATH"* ]]
verdict "uninstall without docker on PATH: the image and volume are unknown, and it exits 1"

# QNX_MAC_IMAGE and QNX_MAC_VOLUME set to someone else's: left, unless setup made them (labels).
uhome named
(cd "$uq_case/cwd" && env HOME="$u" QNX_MAC_HOME="$uq" QNX_MAC_IMAGE=ubuntu:24.04 QNX_MAC_VOLUME=data \
  PATH="$fakebin:$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" FAKE_DIR="$uq_case/fake" \
  qnx-mac uninstall --yes --json </dev/null >"$out" 2>"$out.err")
[[ $? == 0 && "$(state_of image)" == left* && "$(state_of volume)" == left* ]] &&
  ! grep -q 'image rm' "$uq_case/fake/calls" && ! grep -q 'volume rm' "$uq_case/fake/calls"
verdict "uninstall leaves an image and a volume that QNX_MAC_IMAGE and QNX_MAC_VOLUME name but setup didn't make"
uhome labelled
(cd "$uq_case/cwd" && env HOME="$u" QNX_MAC_HOME="$uq" QNX_MAC_IMAGE=tools:mine QNX_MAC_VOLUME=sdp-mine \
  FAKE_IMAGE_LABEL=0123 FAKE_VOLUME_LABEL=1 PATH="$fakebin:$prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin" FAKE_DIR="$uq_case/fake" \
  qnx-mac uninstall --dry-run --json </dev/null >"$out" 2>"$out.err")
[[ $? == 0 && "$(state_of image)" == would_remove* && "$(state_of volume)" == would_remove* ]]
verdict "uninstall removes a renamed image and volume that carry setup's labels"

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
