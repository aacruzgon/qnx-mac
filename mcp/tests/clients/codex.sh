#!/bin/bash
# Checks qnx-mac's MCP server in the Codex CLI. First, with no model: qnx-mac mcp install --client
# codex into a scratch CODEX_HOME, read back with codex mcp list --json. Then, only with
# QNX_MAC_MCP_CLIENT_TESTS=1 (it spends the account's tokens): codex exec calling a tool.
# Usage: mcp/tests/clients/codex.sh
set -uo pipefail

root="$(cd "$(dirname "$0")/../../.." && pwd)"
command -v codex >/dev/null || { echo "skipped: the codex command isn't installed"; exit 0; }
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
check() {
  if grep -q -- "$2" <<< "$3"; then echo "ok: $1"; else echo "FAIL: $1: no [$2] in:"; printf '%s\n' "$3" | sed 's/^/    /'; failures=$((failures + 1)); fi
}

mkdir -p "$work/codex"
out="$(cd "$root" && CODEX_HOME="$work/codex" "$root/bin/qnx-mac" mcp install --client codex --root "$root" 2>&1)"
check "install ran codex mcp add" "Added global MCP server 'qnx-mac'" "$out"
list="$(CODEX_HOME="$work/codex" codex mcp list --json 2>&1)"
entry="$(perl -MJSON::PP -e 'local $/; my ($s) = grep { $_->{name} eq "qnx-mac" } @{JSON::PP->new->decode(<STDIN>)};
  my $t = $s->{transport}; print join("\n", $t->{command}, @{$t->{args}}, "PATH=" . $t->{env}{PATH})' <<< "$list")"
check "the command is bin/qnx-mac" "^$root/bin/qnx-mac$" "$entry"
check "it runs mcp serve with the root" "^--root$" "$entry"
check "a PATH with launchd's directories" "^PATH=.*/usr/bin:/bin:/usr/sbin:/sbin$" "$entry"
out="$(cd "$root" && CODEX_HOME="$work/codex" "$root/bin/qnx-mac" mcp install --client codex --root "$root" 2>&1)"
check "a second install replaces its own entry" "Added global MCP server 'qnx-mac'" "$out"

if [[ "${QNX_MAC_MCP_CLIENT_TESTS:-0}" == 1 ]]; then
  # The person's own Codex home, which has their sign-in, with the server given by -c overrides
  # only: nothing is written there.
  version="$(grep -m1 '^version' "$root/mcp/Cargo.toml" | sed 's/.*"\(.*\)"/\1/')"
  answer="$(cd "$root" && codex exec -s read-only --skip-git-repo-check \
    -c "mcp_servers.qnx-mac.command=\"$root/bin/qnx-mac\"" \
    -c "mcp_servers.qnx-mac.args=[\"mcp\", \"serve\", \"--root\", \"$root\"]" \
    -c 'mcp_servers.qnx-mac.default_tools_approval_mode="approve"' \
    "Call the qnx_status tool of the qnx-mac MCP server and answer with one line: SERVER= followed by the server version it reports." </dev/null 2>&1)"
  echo "codex said: $(tail -3 <<< "$answer")"
  check "codex called qnx_status and read its result" "SERVER=$version" "$answer"
else
  echo "skipped codex exec: set QNX_MAC_MCP_CLIENT_TESTS=1 (uses the account's tokens)"
fi
[[ $failures -eq 0 ]] && echo "all passed"
exit $((failures > 0))
