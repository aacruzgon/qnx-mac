#!/bin/bash
# Checks that qnx-mac's version is the same everywhere it is written: share/qnx-mac/VERSION, the MCP
# server's mcp/Cargo.toml and its entry in mcp/Cargo.lock, CHANGELOG.md's latest release, and what
# qnx-mac --version says; and that CHANGELOG.md keeps the Keep a Changelog form with an Unreleased
# section first. A tagged commit's tag must be its VERSION. Usage: tests/release.sh [<checkout>].
# Exits 0 when every check passes. A second or two, no network, nothing written.
set -uo pipefail
trap 'exit 130' INT

root="$(cd "${1:-$(dirname "$0")/..}" && pwd -P)" || exit 2
failures=0
check() {
  if [[ "$2" == "$3" ]]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: %s, expected %s\n' "$1" "${2:-(nothing)}" "${3:-(nothing)}"
    failures=$((failures + 1))
  fi
}

version="$(cat "$root/share/qnx-mac/VERSION" 2>/dev/null)"
semver='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
check "share/qnx-mac/VERSION is one line, a version x.y.z" "$([[ "$version" =~ $semver && "$(wc -l <"$root/share/qnx-mac/VERSION" | tr -d ' ')" == 1 ]] && echo yes)" yes

cargo_version="$(sed -n '/^\[package\]/,/^\[/s/^version = "\(.*\)"$/\1/p' "$root/mcp/Cargo.toml" | head -1)"
check "mcp/Cargo.toml's version is VERSION's" "$cargo_version" "$version"
lock_version="$(awk '/^name = "qnx-mac-mcp"$/ { getline; sub(/^version = "/, ""); sub(/"$/, ""); print; exit }' "$root/mcp/Cargo.lock")"
check "mcp/Cargo.lock's qnx-mac-mcp is VERSION's" "$lock_version" "$version"

changelog="$root/CHANGELOG.md"
[[ -f "$changelog" ]] || { echo "FAIL no CHANGELOG.md"; exit 1; }
headings="$(grep '^## ' "$changelog")"
check "CHANGELOG.md's first section is ## [Unreleased]" "$(head -1 <<<"$headings")" "## [Unreleased]"
check "CHANGELOG.md names Keep a Changelog 1.1.0" "$(grep -c 'keepachangelog.com/en/1.1.0/' "$changelog")" 1
# Every other section is a release: ## [x.y.z] - YYYY-MM-DD, newest first.
bad="$(tail -n +2 <<<"$headings" | grep -Ev '^## \[(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\] - [0-9]{4}-[0-9]{2}-[0-9]{2}$' || true)"
check "CHANGELOG.md's other sections are ## [x.y.z] - YYYY-MM-DD" "$bad" ""
latest="$(sed -n 's/^## \[\([0-9][0-9.]*\)\] - .*/\1/p' "$changelog" | head -1)"
# Before the first release there is none: VERSION is then the version being prepared.
check "CHANGELOG.md's latest release is VERSION's" "${latest:-$version}" "$version"
sorted="$(sed -n 's/^## \[\([0-9][0-9.]*\)\] - .*/\1/p' "$changelog" | sort -t. -k1,1nr -k2,2nr -k3,3nr)"
check "CHANGELOG.md's releases are newest first" "$(sed -n 's/^## \[\([0-9][0-9.]*\)\] - .*/\1/p' "$changelog")" "$sorted"
# Each section's heading is a link, with its reference at the end.
missing=""
while IFS= read -r name; do
  grep -qi "^\[$name\]: https://" "$changelog" || missing+="$name "
done < <(sed -n 's/^## \[\([^]]*\)\].*/\1/p' "$changelog")
check "CHANGELOG.md has a link for each section" "$missing" ""

# What qnx-mac says: its release is VERSION, and on a v* tag its version is the tag's. (Between tags a
# checkout's version is what git describe says of the last tag, which a release pull request changes.)
json="$("$root/bin/qnx-mac" version --json 2>/dev/null)"
release="$(python3 -c 'import json, sys; print(json.load(sys.stdin)["release"])' <<<"$json" 2>/dev/null)"
check "qnx-mac version --json's release is VERSION's" "$release" "$version"
version_text="$(python3 -c 'import json, sys; print(json.load(sys.stdin)["version"])' <<<"$json" 2>/dev/null)"
check "qnx-mac --version says version --json's version" "$("$root/bin/qnx-mac" --version 2>/dev/null | cut -d' ' -f2)" "$version_text"
if [[ -e "$root/.git" ]] && tag="$(git -C "$root" describe --tags --exact-match --match 'v[0-9]*' HEAD 2>/dev/null)"; then
  check "the commit's tag $tag is VERSION's" "${tag#v}" "$version"
fi

echo
if [[ $failures -eq 0 ]]; then
  echo "release: all passed"
else
  echo "release: $failures failed"
  exit 1
fi
