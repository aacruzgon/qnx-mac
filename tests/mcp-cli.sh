#!/bin/bash
# Host-only tests for `qnx-mac mcp build|serve|install`, with a fake cargo and a fake server binary,
# so neither Rust nor the real server is needed. The server itself is tested in mcp/ with cargo test.
# Usage: tests/mcp-cli.sh. Exits 0 when every case passes.
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
qnx_mac="$root/bin/qnx-mac"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}

# The fake cargo records its arguments and builds a fake server: a script that records how it was
# run, writes one line to standard error and nothing to standard output.
mkdir -p "$work/bin" "$work/empty-home"
cat > "$work/bin/cargo" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" > "$FAKE_DIR/cargo-args"
echo "   Compiling qnx-mac-mcp (fake)" >&2
echo "a line cargo writes to standard output"
[[ "${FAKE_CARGO_STATUS:-0}" == 0 ]] || exit "$FAKE_CARGO_STATUS"
while [[ $# -gt 0 && "$1" != --target-dir ]]; do shift; done
mkdir -p "$2/release"
cat > "$2/release/qnx-mac-mcp" <<'SERVER'
#!/bin/bash
printf '%s\n' "$@" > "$FAKE_DIR/server-args"
echo "fake server ran" >&2
SERVER
chmod +x "$2/release/qnx-mac-mcp"
EOF
chmod +x "$work/bin/cargo"
export FAKE_DIR="$work" QNX_MAC_MCP_TARGET="$work/target"
binary="$work/target/release/qnx-mac-mcp"

# serve never builds: without a binary it says how to build one, on standard error only.
PATH="$work/bin:/usr/bin:/bin" "$qnx_mac" mcp serve >"$work/out" 2>"$work/err" </dev/null
check "serve without a binary: exit 1" 1 "$?"
check "serve without a binary: says how to build" 1 "$(grep -c 'run qnx-mac mcp build' "$work/err")"
check "serve without a binary: nothing on standard output" "" "$(cat "$work/out")"
check "serve without a binary: cargo not run" no "$([[ -e "$work/cargo-args" ]] && echo yes || echo no)"

# build without cargo says what to install.
HOME="$work/empty-home" PATH="/usr/bin:/bin" "$qnx_mac" mcp build >"$work/out" 2>"$work/err"
check "build without cargo: exit 1" 1 "$?"
check "build without cargo: names Rust 1.92" 1 "$(grep -c 'Rust 1.92 or later: brew install rust, or install rustup' "$work/err")"

# build runs cargo on the crate, locked, into the target directory.
PATH="$work/bin:/usr/bin:/bin" "$qnx_mac" mcp build >"$work/out" 2>"$work/err"
check "build: exit 0" 0 "$?"
check "build: cargo's arguments" "build --release --locked --manifest-path $root/mcp/Cargo.toml --target-dir $work/target" \
  "$(paste -sd' ' - < "$work/cargo-args")"
check "build: nothing on standard output" "" "$(cat "$work/out")"
check "build: cargo's messages on standard error" 1 "$(grep -c 'Compiling qnx-mac-mcp' "$work/err")"
FAKE_CARGO_STATUS=101 PATH="$work/bin:/usr/bin:/bin" "$qnx_mac" mcp build >"$work/out" 2>"$work/err"
check "a failed build: exit 1" 1 "$?"
check "a failed build: says so" 1 "$(grep -c 'building the MCP server failed' "$work/err")"
PATH="$work/bin:/usr/bin:/bin" "$qnx_mac" mcp build extra >/dev/null 2>"$work/err"
check "build takes no arguments" 1 "$?"

# serve runs the binary with this checkout's qnx-mac and the options given, arguments intact.
rm -f "$work/cargo-args"
touch "$binary"
PATH="$work/bin:/usr/bin:/bin" "$qnx_mac" mcp serve --root "$work/a dir" --allow-vm-shell >"$work/out" 2>"$work/err" </dev/null
check "serve: exit 0" 0 "$?"
check "serve: the server's arguments" "$(printf '%s\n' serve --qnx-mac "$root/bin/qnx-mac" --root "$work/a dir" --allow-vm-shell)" \
  "$(cat "$work/server-args")"
check "serve: no build" no "$([[ -e "$work/cargo-args" ]] && echo yes || echo no)"
check "serve: no staleness warning for a fresh binary" 0 "$(grep -c 'older than its sources' "$work/err")"
check "serve: nothing on standard output" "" "$(cat "$work/out")"

# A binary older than its sources: serve warns and runs it anyway; install rebuilds first.
touch -t 200001010000 "$binary"
PATH="$work/bin:/usr/bin:/bin" "$qnx_mac" mcp serve >"$work/out" 2>"$work/err" </dev/null
check "a stale binary: serve still runs it" 1 "$(grep -c 'fake server ran' "$work/err")"
check "a stale binary: serve warns" 1 "$(grep -c 'older than its sources; run qnx-mac mcp build' "$work/err")"
check "a stale binary: serve doesn't build" no "$([[ -e "$work/cargo-args" ]] && echo yes || echo no)"
PATH="$work/bin:/usr/bin:/bin" "$qnx_mac" mcp install --client zed --print >"$work/out" 2>"$work/err"
check "a stale binary: install builds first" yes "$([[ -e "$work/cargo-args" ]] && echo yes || echo no)"
check "install: the server's arguments" "$(printf '%s\n' install --qnx-mac "$root/bin/qnx-mac" --client zed --print)" \
  "$(cat "$work/server-args")"
rm -f "$work/cargo-args"
PATH="$work/bin:/usr/bin:/bin" "$qnx_mac" mcp install --client codex >"$work/out" 2>"$work/err"
check "a fresh binary: install doesn't build" no "$([[ -e "$work/cargo-args" ]] && echo yes || echo no)"
rm -rf "$work/target"
PATH="$work/bin:/usr/bin:/bin" "$qnx_mac" mcp install --client codex >"$work/out" 2>"$work/err"
check "no binary: install builds first" yes "$([[ -e "$work/cargo-args" ]] && echo yes || echo no)"

# install checks its arguments before it builds, as the server's parser does: every value the
# server takes is accepted and passed on as given, and the first one out of mcp/src/limits.rs's range
# is refused without a build. The limits are read from the source, so the two can't drift apart.
sessions_limit="$(sed -n 's/^pub const SESSIONS_LIMIT: usize = \([0-9]*\);/\1/p' "$root/mcp/src/limits.rs")"
runs_limit="$(sed -n 's/^pub const RUNS_LIMIT: usize = \([0-9]*\);/\1/p' "$root/mcp/src/limits.rs")"
check "the limits are in limits.rs" yes "$([[ -n "$sessions_limit" && -n "$runs_limit" ]] && echo yes || echo no)"
rm -rf "$work/target" "$work/cargo-args" "$work/server-args"
accepted=(--client vscode --scope project --root "$work" --allow-vm-shell --allow-gdb-console --allow-serial
  --max-sessions "$sessions_limit" --max-runs "$runs_limit" --session-idle-timeout 24h --print --force)
PATH="$work/bin:/usr/bin:/bin" "$qnx_mac" mcp install "${accepted[@]}" >"$work/out" 2>"$work/err"
check "install: every option the server takes is accepted" "$(printf '%s\n' install --qnx-mac "$root/bin/qnx-mac" "${accepted[@]}")" \
  "$(cat "$work/server-args" 2>/dev/null)"
for case in "--max-sessions $((sessions_limit + 1))" "--max-runs $((runs_limit + 1))" "--max-sessions 0" \
  "--session-idle-timeout 86401s" "--session-idle-timeout 0m" "--session-idle-timeout 5"; do
  rm -rf "$work/target" "$work/cargo-args"
  # shellcheck disable=SC2086  # split on purpose
  PATH="$work/bin:/usr/bin:/bin" "$qnx_mac" mcp install --client zed $case >"$work/out" 2>"$work/err"
  check "install $case: exit 2" 2 "$?"
  check "install $case: not built" no "$([[ -e "$work/cargo-args" ]] && echo yes || echo no)"
  check "install $case: says why" 1 "$(grep -c "^qnx-mac: ${case%% *} " "$work/err")"
done

"$qnx_mac" mcp bogus >/dev/null 2>"$work/err"
check "an unknown mcp command: exit 2" 2 "$?"
check "an unknown mcp command: usage" 1 "$(grep -c '^  qnx-mac mcp install --client' "$work/err")"

if [[ $failures -gt 0 ]]; then
  echo "$failures failed"
  exit 1
fi
echo "all passed"
