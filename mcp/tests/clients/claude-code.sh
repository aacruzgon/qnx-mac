#!/bin/bash
# Checks qnx-mac's MCP server in Claude Code: claude -p with only this server, asking it to use the
# tools, then checks its answer and the server's log. It spends the account's tokens, so it runs only
# with QNX_MAC_MCP_CLIENT_TESTS=1. With --run it also builds and runs examples/hello on QNX, which
# boots a VM unless the persistent one is running.
# Usage: QNX_MAC_MCP_CLIENT_TESTS=1 mcp/tests/clients/claude-code.sh [--run]
set -uo pipefail

root="$(cd "$(dirname "$0")/../../.." && pwd)"
[[ "${QNX_MAC_MCP_CLIENT_TESTS:-0}" == 1 ]] || { echo "skipped: set QNX_MAC_MCP_CLIENT_TESTS=1 (uses the account's tokens)"; exit 0; }
command -v claude >/dev/null || { echo "skipped: the claude command isn't installed"; exit 0; }
"$root/bin/qnx-mac" mcp build || exit 1
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
check() {
  if grep -q -- "$2" <<< "$3"; then echo "ok: $1"; else echo "FAIL: $1: no [$2] in:"; printf '%s\n' "$3" | sed 's/^/    /'; failures=$((failures + 1)); fi
}

# The configuration install writes for Claude Code, with the server's log kept.
cat > "$work/mcp.json" <<JSON
{"mcpServers": {"qnx-mac": {"type": "stdio", "command": "$work/serve",
  "args": [], "env": {"PATH": "$PATH"}}}}
JSON
printf '#!/bin/bash\nexec %q mcp serve --root %q 2>>%q\n' "$root/bin/qnx-mac" "$root" "$work/server.log" > "$work/serve"
chmod +x "$work/serve"

version="$(grep -m1 '^version' "$root/mcp/Cargo.toml" | sed 's/.*"\(.*\)"/\1/')"
# The answer asked for is only in the tool's result, so a match proves the tool was called.
prompt="Call the qnx_status tool of the qnx-mac server, then answer with one line: SERVER= followed by the server version it reports, then ROOTS= followed by how many root directories it lists."
if [[ "${1:-}" == --run ]]; then
  prompt="Use the qnx-mac tools: build examples/hello/hello.cpp into build/mcp-client/hello with qnx_build, run it on QNX with qnx_run (wait with qnx_job_wait while it is running), and answer with the program's first line of output only."
fi
answer="$(cd "$root" && claude -p "$prompt" --strict-mcp-config --mcp-config "$work/mcp.json" --allowedTools 'mcp__qnx-mac__*' </dev/null 2>&1)"
echo "claude said: $answer"
if [[ "${1:-}" == --run ]]; then
  check "the program's output came back" "Hello" "$answer"
else
  check "status was read" "SERVER=$version" "$answer"
  check "one root" "ROOTS=1" "$answer"
fi
log="$(cat "$work/server.log")"
check "the server started" "qnx-mac MCP server starting" "$log"
check "the client connected" "client connected\|per request" "$log"
check "the server shut down cleanly" "shut down; every child has exited" "$log"
[[ $failures -eq 0 ]] && echo "all passed"
exit $((failures > 0))
