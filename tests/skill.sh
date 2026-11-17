#!/bin/bash
# Tests for the Agent Skill in skills/qnx-mac: its frontmatter against the Agent Skills specification,
# its length, and its links. Needs only macOS's tools (Ruby, if present, parses the frontmatter).
# Usage: tests/skill.sh. Exits 0 when every case passes.
set -uo pipefail
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
skill="$(cd "$root/skills/qnx-mac" && pwd -P)"
work="$(mktemp -d)"
work="$(cd "$work" && pwd -P)"
trap 'rm -rf "$work"' EXIT
failures=0
out="$work/out"
: >"$out"

# verdict <name>: the case passed if the previous command succeeded. A failure shows the end of $out.
verdict() {
  if [[ $? == 0 ]]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s\n' "$1"
    tail -15 "$out" | sed 's/^/       /'
    failures=$((failures + 1))
  fi
}

# ---------------------------------------------------------------------------------- the skill itself

frontmatter="$work/frontmatter"
awk 'NR == 1 && $0 == "---" { inside = 1; next } inside && $0 == "---" { exit } inside { print }' \
  "$skill/SKILL.md" >"$frontmatter"
field() { sed -n "s/^$1: //p" "$frontmatter"; }

[[ "$(field name)" == qnx-mac && "$(basename "$skill")" == qnx-mac ]]
verdict "SKILL.md: name is qnx-mac, as its folder is"

description="$(field description)"
length="$(printf '%s' "$description" | perl -CS -ne 'print length')"
echo "description: $length characters" >"$out"
[[ -n "$description" && $length -le 1024 && "$description" != *[\<\>]* ]]
verdict "SKILL.md: the description has 1 to 1024 characters and no angle brackets"

compatibility="$(field compatibility)"
[[ $(printf '%s' "$compatibility" | perl -CS -ne 'print length') -le 500 ]]
verdict "SKILL.md: compatibility has at most 500 characters"

# The keys the Agent Skills specification allows; a strict YAML parser must read the frontmatter
# (a ": " inside a plain description makes it invalid, though Claude Code's parser accepts it).
grep -Ev '^(name|description|license|compatibility|allowed-tools|metadata):|^  ' "$frontmatter" >"$out"
[[ ! -s "$out" ]]
verdict "SKILL.md: the frontmatter has only the specification's keys"
if command -v ruby >/dev/null; then
  ruby -ryaml -e 'd = YAML.safe_load(File.read(ARGV[0])); exit(d.is_a?(Hash) && d["name"] == "qnx-mac" && d["description"].is_a?(String) ? 0 : 1)' \
    "$frontmatter" >"$out" 2>&1
  verdict "SKILL.md: the frontmatter is valid YAML"
else
  echo "skip SKILL.md: the frontmatter is valid YAML (no ruby)"
fi

lines="$(wc -l <"$skill/SKILL.md" | tr -d ' ')"
echo "SKILL.md: $lines lines" >"$out"
[[ $lines -lt 500 ]]
verdict "SKILL.md: under 500 lines"

# Every link in the skill leads to a file in it, every reference is named in SKILL.md, and the
# references sit one level deep.
{
  for file in "$skill/SKILL.md" "$skill"/references/*.md; do
    dir="$(dirname "$file")"
    perl -ne 'while (/\]\(((?!https?:|#)[^)#]+)/g) { print "$1\n" }' "$file" | while read -r link; do
      [[ -e "$dir/$link" ]] || echo "$file: $link doesn't exist"
    done
  done
  for file in "$skill"/references/*.md; do
    grep -q "(references/$(basename "$file"))" "$skill/SKILL.md" || echo "SKILL.md doesn't name $(basename "$file")"
  done
  find "$skill" -mindepth 2 -type d
} >"$out"
[[ ! -s "$out" ]]
verdict "the skill's links resolve, SKILL.md names every reference, one level deep"

[[ "$(cd "$root/.claude/skills/qnx-mac" && pwd -P)" == "$skill" &&
  "$(cd "$root/.agents/skills/qnx-mac" && pwd -P)" == "$skill" ]]
verdict "the repository's .claude/skills and .agents/skills links lead to the skill"


if [[ $failures -gt 0 ]]; then
  echo "skill: $failures FAILED"
  exit 1
fi
echo "skill: PASS"
