#!/bin/bash
# Tests for the Agent Skill in skills/qnx-mac and for qnx-mac skill install, uninstall and status.
# Every case runs with a scratch HOME of its own, so the person's ~/.claude/skills, ~/.agents/skills
# and ~/.codex are never written; the test checks at its end that their listings didn't change.
# Needs only macOS's tools (zip, unzip, python3 for JSON; Ruby, if present, parses the frontmatter).
# Usage: tests/skill.sh [path/to/qnx-mac]. Exits 0 when every case passes.
set -uo pipefail
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
qnx_mac="${1:-$root/bin/qnx-mac}"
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
is_json() { python3 -c 'import json, sys; json.load(sys.stdin)' <"$out" 2>/dev/null; }
# json <python expression on d>: prints it for the JSON in $out.
json() { python3 -c 'import json, sys; d = json.load(sys.stdin); print(eval(sys.argv[1]))' "$1" <"$out" 2>/dev/null; }
# target <name> <field>: a field of one target in the JSON in $out.
target() { json "[t for t in d['targets'] if t['target'] == '$1'][0]['$2']"; }

# What is in the person's own skills folders (each entry's name, type and link target, not times,
# which their agents change), before: compared at the end.
real_listing() {
  perl -e 'for my $dir (@ARGV) {
    print "== $dir\n";
    opendir(my $d, $dir) or do { print "absent\n"; next };
    for (sort readdir $d) { my $p = "$dir/$_"; print "$_ ", (-l $p ? "-> " . readlink($p) : -d $p ? "dir" : "file"), "\n" }
  }' "$HOME/.claude/skills" "$HOME/.agents/skills" "$HOME/.codex/skills"
}
real_before="$(real_listing)"

# skill_cmd <case> [args...]: runs qnx-mac skill with HOME=$work/<case>/home, in $work/<case>, with
# only a plain PATH in the environment. Sets $status; the output is in $out.
skill_cmd() {
  case="$work/$1"
  shift
  mkdir -p "$case/home"
  (cd "$case" && env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$case/home" /bin/bash "$qnx_mac" skill "$@") >"$out" 2>&1
  status=$?
}
linked_here() { [[ -L "$1" && "$(cd "$1" && pwd -P)" == "$skill" ]]; }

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

# What people ask for in their own words: each of these is what someone might say.
missing=""
for trigger in natively qnx-ar "\`run --log\`" 'kernel event traces' "\`qnx-mac trace\`" UBSan; do
  [[ "$description" == *"$trigger"* ]] || missing="$missing $trigger"
done
echo "missing:$missing" >"$out"
[[ -z "$missing" ]]
verdict "SKILL.md: the description names natively, qnx-ar, run --log and kernel event traces"

compatibility="$(field compatibility)"
[[ $(printf '%s' "$compatibility" | perl -CS -ne 'print length') -le 500 ]]
verdict "SKILL.md: compatibility has at most 500 characters"

# The keys the Agent Skills specification allows; a strict YAML parser must read the frontmatter
# (a ": " inside a plain description makes it invalid, though Claude Code's parser accepts it).
grep -Ev '^(name|description|license|compatibility|allowed-tools|metadata):|^  ' "$frontmatter" >"$out"
[[ ! -s "$out" ]]
verdict "SKILL.md: the frontmatter has only the specification's keys"
# yaml_check <frontmatter file> <description>: a strict YAML parser reads the frontmatter, with
# name qnx-mac and that description. Python's yaml.safe_load if PyYAML is there, else Ruby's
# YAML.safe_load, else a check of our own that each line is a plain "key: value" whose value YAML
# reads as that text (no ": ", no " #", no indicator first).
yaml_check() {
  if python3 -c 'import yaml' 2>/dev/null; then
    python3 -c 'import sys, yaml; d = yaml.safe_load(open(sys.argv[1])); sys.exit(0 if isinstance(d, dict) and d.get("name") == "qnx-mac" and d.get("description") == sys.argv[2] else 1)' "$1" "$2"
  elif command -v ruby >/dev/null; then
    ruby -ryaml -e 'd = YAML.safe_load(File.read(ARGV[0], encoding: "UTF-8")); exit(d.is_a?(Hash) && d["name"] == "qnx-mac" && d["description"] == ARGV[1].dup.force_encoding("UTF-8") ? 0 : 1)' "$1" "$2"
  else
    perl -ne 'next if /^  /; exit 1 unless /^[a-z-]+: (.*)$/ && $1 !~ /: | #|^[-?:,\[\]{}#&*!|>\x27"%@`]/' "$1" &&
      grep -qxF "description: $2" "$1"
  fi
}
yaml_check "$frontmatter" "$description" >"$out" 2>&1
verdict "SKILL.md: the frontmatter is valid YAML"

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

# Claude Code's documented limits for a server's skill that Anthropic scans (some connectors'): 100 KB
# per text file and 400 KB per skill. qnx-mac's server isn't scanned, but the skill keeps within them.
sizes="$(find "$skill" -type f -exec stat -f '%z %N' {} +)"
echo "$sizes" >"$out"
[[ -n "$sizes" ]] && perl -e 'my $total = 0; while (<STDIN>) { my ($size) = /^(\d+)/; exit 1 if $size > 100 * 1024; $total += $size }
  exit($total > 400 * 1024 ? 1 : 0)' <<<"$sizes"
verdict "the skill stays within Claude Code's limits for a server's skill: 100 KB a file, 400 KB in all"

[[ "$(cd "$root/.claude/skills/qnx-mac" && pwd -P)" == "$skill" &&
  "$(cd "$root/.agents/skills/qnx-mac" && pwd -P)" == "$skill" ]]
verdict "the repository's .claude/skills and .agents/skills links lead to the skill"

# ------------------------------------------------------------------------------------------ install

skill_cmd fresh install --json
home="$case/home"
[[ $status == 0 ]] && is_json && [[ "$(json "d['ok']")" == True && "$(json "len(d['targets'])")" == 2 ]] &&
  linked_here "$home/.claude/skills/qnx-mac" && linked_here "$home/.agents/skills/qnx-mac" &&
  [[ "$(readlink "$home/.claude/skills/qnx-mac")" == "$skill" ]] &&
  [[ "$(target claude state)" == linked && "$(target claude changed)" == True ]] &&
  [[ "$(target agents state)" == linked && "$(target agents changed)" == True ]]
verdict "install: by default, links both skills folders, which it creates, to the checkout's skill"

grep -qxF "description: $description" "$home/.claude/skills/qnx-mac/SKILL.md" &&
  grep -qxF "description: $description" "$home/.agents/skills/qnx-mac/SKILL.md" && [[ $length -gt 200 ]]
verdict "install: the linked skill has the full description, not the zip's short one"

skill_cmd fresh install --json
[[ $status == 0 ]] && [[ "$(target claude changed)" == False && "$(target agents changed)" == False ]] &&
  linked_here "$home/.claude/skills/qnx-mac" && linked_here "$home/.agents/skills/qnx-mac"
verdict "install: running it again changes nothing"

skill_cmd fresh install
[[ $status == 0 ]] && grep -q 'already linked ~/.claude/skills/qnx-mac' "$out"
verdict "install: the text says it was already linked"

skill_cmd claude-only install --claude
[[ $status == 0 ]] && linked_here "$case/home/.claude/skills/qnx-mac" && [[ ! -e "$case/home/.agents" ]]
verdict "install --claude: only Claude Code's link"

skill_cmd codex-only install --codex --json
[[ $status == 0 ]] && linked_here "$case/home/.agents/skills/qnx-mac" && [[ ! -e "$case/home/.claude" ]] &&
  [[ "$(json "[t['target'] for t in d['targets']]")" == "['agents']" ]]
verdict "install --codex: only the Agent Skills link, in ~/.agents/skills"

# A directory of that name (another skill, or a copy) is never replaced, even with --force; the other
# target is still installed.
mkdir -p "$work/directory/home/.claude/skills/qnx-mac"
echo mine >"$work/directory/home/.claude/skills/qnx-mac/SKILL.md"
skill_cmd directory install --force --json
home="$case/home"
[[ $status == 1 ]] && is_json && [[ "$(json "d['ok']")" == False && "$(target claude state)" == not_a_link ]] &&
  [[ "$(target claude error)" == *"never replaces it"* ]] &&
  [[ -d "$home/.claude/skills/qnx-mac" && ! -L "$home/.claude/skills/qnx-mac" ]] &&
  [[ "$(cat "$home/.claude/skills/qnx-mac/SKILL.md")" == mine ]] && linked_here "$home/.agents/skills/qnx-mac"
verdict "install: a directory named qnx-mac is never replaced, even with --force; the other link is made"

skill_cmd directory install --claude
[[ $status == 1 ]] && grep -q 'is a directory, not a link' "$out"
verdict "install: the text says why it refused the directory"

# A link to another skill (another checkout, say) needs --force.
mkdir -p "$work/other/elsewhere/qnx-mac" "$work/other/home/.agents/skills"
ln -s "$work/other/elsewhere/qnx-mac" "$work/other/home/.agents/skills/qnx-mac"
skill_cmd other install --codex --json
home="$case/home"
[[ $status == 1 && "$(target agents state)" == other ]] && [[ "$(target agents error)" == *--force* ]] &&
  [[ "$(readlink "$home/.agents/skills/qnx-mac")" == "$work/other/elsewhere/qnx-mac" ]]
verdict "install: a link to another skill is left alone without --force"

skill_cmd other install --codex --force --json
[[ $status == 0 && "$(target agents changed)" == True ]] &&
  [[ "$(target agents previous)" == "$work/other/elsewhere/qnx-mac" ]] && linked_here "$home/.agents/skills/qnx-mac" &&
  [[ -d "$work/other/elsewhere/qnx-mac" ]]
verdict "install --force: replaces the link (not what it led to), and says where it led"

mkdir -p "$work/broken/home/.claude/skills"
ln -s "$work/broken/moved-checkout/skills/qnx-mac" "$work/broken/home/.claude/skills/qnx-mac"
skill_cmd broken install --claude --json
[[ $status == 1 && "$(target claude state)" == broken ]] && [[ "$(target claude error)" == *"doesn't exist any more"* ]]
verdict "install: a dangling link is reported as broken and needs --force"
skill_cmd broken install --claude --force
[[ $status == 0 ]] && linked_here "$case/home/.claude/skills/qnx-mac"
verdict "install --force: replaces a dangling link"

# A skills folder that can't be made: ~/.agents is a file.
mkdir -p "$work/blocked/home"
echo not-a-folder >"$work/blocked/home/.agents"
skill_cmd blocked install --json
[[ $status == 1 ]] && is_json && [[ "$(target agents ok)" == False && "$(target agents error)" == *"couldn't create"* ]] &&
  linked_here "$case/home/.claude/skills/qnx-mac" && [[ "$(cat "$case/home/.agents")" == not-a-folder ]]
verdict "install: a skills folder that can't be made fails that target only"

# A skills folder that is itself a link (to a dotfiles repository, say) is used through the link.
mkdir -p "$work/dotfiles/home/.claude" "$work/dotfiles/repo/claude-skills"
ln -s "$work/dotfiles/repo/claude-skills" "$work/dotfiles/home/.claude/skills"
skill_cmd dotfiles install --claude
[[ $status == 0 ]] && linked_here "$work/dotfiles/repo/claude-skills/qnx-mac" && [[ -L "$work/dotfiles/home/.claude/skills" ]]
verdict "install: a skills folder that is a link is followed, not replaced"

# ---------------------------------------------------------------------------------------- uninstall

# One target at a time: the other link stays.
skill_cmd one-target install
skill_cmd one-target uninstall --claude --json
home="$case/home"
[[ $status == 0 && "$(json "[t['target'] for t in d['targets']]")" == "['claude']" ]] &&
  [[ ! -L "$home/.claude/skills/qnx-mac" ]] && linked_here "$home/.agents/skills/qnx-mac"
verdict "uninstall --claude: removes only Claude Code's link"
skill_cmd one-target install --claude
skill_cmd one-target uninstall --codex --json
[[ $status == 0 && "$(json "[t['target'] for t in d['targets']]")" == "['agents']" ]] &&
  [[ ! -L "$home/.agents/skills/qnx-mac" ]] && linked_here "$home/.claude/skills/qnx-mac"
verdict "uninstall --codex: removes only the Agent Skills link"

skill_cmd fresh uninstall --json
home="$case/home"
[[ $status == 0 && "$(target claude changed)" == True && "$(target agents changed)" == True ]] &&
  [[ "$(target claude previous)" == "$skill" ]] &&
  [[ ! -e "$home/.claude/skills/qnx-mac" && ! -L "$home/.claude/skills/qnx-mac" ]] &&
  [[ ! -L "$home/.agents/skills/qnx-mac" && -d "$home/.claude/skills" && -d "$skill" ]]
verdict "uninstall: removes both links, keeps the skills folders and the skill"

skill_cmd fresh uninstall --json
[[ $status == 0 && "$(target claude state)" == absent && "$(target claude changed)" == False ]]
verdict "uninstall: running it again changes nothing"

skill_cmd other uninstall --json
[[ $status == 0 ]] && [[ ! -L "$case/home/.agents/skills/qnx-mac" ]]
verdict "uninstall: removes a link this checkout made"

ln -s "$work/other/elsewhere/qnx-mac" "$work/other/home/.agents/skills/qnx-mac"
skill_cmd other uninstall --codex --json
[[ $status == 0 && "$(target agents state)" == other && "$(target agents changed)" == False ]] &&
  [[ "$(target agents note)" == *"left alone"* ]] &&
  [[ "$(readlink "$case/home/.agents/skills/qnx-mac")" == "$work/other/elsewhere/qnx-mac" ]]
verdict "uninstall: leaves a link to another skill alone"

skill_cmd directory uninstall --claude --json
[[ $status == 0 && "$(target claude state)" == not_a_link ]] &&
  [[ "$(cat "$case/home/.claude/skills/qnx-mac/SKILL.md")" == mine ]]
verdict "uninstall: leaves a directory named qnx-mac alone"

# A link through the repository's own .claude/skills link still leads to this checkout's skill.
mkdir -p "$work/via-repo/home/.claude/skills"
ln -s "$root/.claude/skills/qnx-mac" "$work/via-repo/home/.claude/skills/qnx-mac"
skill_cmd via-repo status --json
[[ "$(target claude state)" == linked ]]
verdict "status: a link through the repository's .claude/skills counts as this checkout's"
skill_cmd via-repo uninstall --claude
[[ $status == 0 && ! -L "$case/home/.claude/skills/qnx-mac" && -L "$root/.claude/skills/qnx-mac" ]]
verdict "uninstall: removes it, and only the user's link"

# The skills folder is this checkout's skills/ (a link above the skill): installed, but uninstall
# can't remove a link that isn't there, and says so.
mkdir -p "$work/parent/home/.agents"
ln -s "$root/skills" "$work/parent/home/.agents/skills"
skill_cmd parent uninstall --codex --json
[[ $status == 1 && "$(target agents ok)" == False ]] && [[ "$(target agents error)" == *"remove that link yourself"* ]] &&
  [[ -f "$root/skills/qnx-mac/SKILL.md" ]]
verdict "uninstall: never removes the checkout's own skill folder"
[[ -L "$work/parent/home/.agents/skills" && "$(readlink "$work/parent/home/.agents/skills")" == "$root/skills" ]]
verdict "uninstall: leaves the person's own link above the skill (~/.agents/skills) in place"

# ------------------------------------------------------------------------------------------- status

skill_cmd status-empty status --json
[[ $status == 0 && "$(target claude state)" == absent && "$(target agents state)" == absent ]] &&
  [[ -z "$(ls -A "$case/home")" ]]
verdict "status: in an empty home, reports absent and creates nothing"
skill_cmd status-empty status --json
[[ -z "$(ls -A "$case/home")" ]]
verdict "status: run twice, still creates nothing"

mkdir -p "$work/mixed/home/.claude/skills" "$work/mixed/home/.agents/skills"
ln -s "$work/nowhere" "$work/mixed/home/.claude/skills/qnx-mac"
echo file >"$work/mixed/home/.agents/skills/qnx-mac"
skill_cmd mixed status --json
[[ $status == 0 && "$(target claude state)" == broken && "$(target agents state)" == not_a_link ]] &&
  [[ "$(target claude link_target)" == "$work/nowhere" ]]
verdict "status: reports a broken link and a file, and changes nothing"
skill_cmd fresh status
[[ $status == 0 ]] && grep -q 'not installed: ~/.claude/skills/qnx-mac' "$out"
verdict "status: says what isn't installed"

# An MCP server in Claude Code's configuration that serves the skill: status says so on the Claude
# Code target, whichever scope holds it, and nothing for another program or a broken file.
# claude_config <file> <command> [scope key]: writes a Claude Code configuration whose entry
# qnx-mac runs <command> mcp serve, at the top (user scope) or under projects.<key> (local scope).
claude_config() {
  python3 - "$@" <<'PY'
import json, sys
path, command = sys.argv[1], sys.argv[2]
servers = {"qnx-mac": {"type": "stdio", "command": command, "args": ["mcp", "serve"], "env": {}}}
config = {"numStartups": 3}
if len(sys.argv) > 3:
    config["projects"] = {sys.argv[3]: {"mcpServers": servers}}
else:
    config["mcpServers"] = servers
json.dump(config, open(path, "w"))
PY
}
mkdir -p "$work/mcp-twice/home/.claude/skills"
ln -s "$skill" "$work/mcp-twice/home/.claude/skills/qnx-mac"
claude_config "$work/mcp-twice/home/.claude.json" "$root/bin/qnx-mac"
skill_cmd mcp-twice status --json
[[ $status == 0 && "$(target claude state)" == linked ]] &&
  [[ "$(target claude mcp_server)" == "{'name': 'qnx-mac', 'scope': 'user', 'config': '$case/home/.claude.json', 'command': '$root/bin/qnx-mac'}" ]] &&
  [[ "$(target claude note)" == *"lists this skill twice, as qnx-mac and as qnx-mac:qnx-mac"*"qnx-mac skill uninstall --claude"* ]] &&
  [[ "$(target agents mcp_server)" == None && "$(target agents note)" == None ]]
verdict "status: with the link and a user-scope MCP server, says Claude Code lists the skill twice"
skill_cmd mcp-twice status
[[ $status == 0 ]] && grep -q "^Claude Code: installed: ~/.claude/skills/qnx-mac -> .*; Claude Code lists this skill twice" "$out" &&
  grep -q "^Codex and Agent Skills tools: not installed: ~/.agents/skills/qnx-mac\$" "$out"
verdict "status: says so in its text too, on Claude Code's line only"
mkdir -p "$work/mcp-only/home"
claude_config "$work/mcp-only/home/.claude.json" "$root/bin/qnx-mac"
skill_cmd mcp-only status --json
[[ $status == 0 && "$(target claude state)" == absent ]] &&
  [[ "$(target claude note)" == "not needed: Claude Code gets this skill as qnx-mac:qnx-mac from the MCP server qnx-mac in Claude Code's user configuration (~/.claude.json), except in claude -p and cloud sessions" ]]
verdict "status: without the link, says the MCP server gives Claude Code the skill"
mkdir -p "$work/mcp-local/home"
claude_config "$work/mcp-local/home/.claude.json" "$root/bin/qnx-mac" "$work/mcp-local"
skill_cmd mcp-local status --json
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'local'"* ]]
verdict "status: finds a local-scope server, for the current directory"
mkdir -p "$work/mcp-project/home/.claude"
claude_config "$work/mcp-project/.mcp.json" "$root/bin/qnx-mac"
echo '{"enabledMcpjsonServers": ["qnx-mac"]}' >"$work/mcp-project/home/.claude/settings.json"
skill_cmd mcp-project status --json
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'project', 'config': '$work/mcp-project/.mcp.json'"* ]]
verdict "status: finds a project-scope server in .mcp.json, approved in the user's settings"
mkdir -p "$work/mcp-dir/home" "$work/mcp-dir/config"
claude_config "$work/mcp-dir/config/.claude.json" "$root/bin/qnx-mac"
(cd "$work/mcp-dir" && env -i PATH=/usr/bin:/bin HOME="$work/mcp-dir/home" CLAUDE_CONFIG_DIR="$work/mcp-dir/config" \
  /bin/bash "$qnx_mac" skill status --json) >"$out" 2>&1
[[ $? == 0 && "$(target claude mcp_server)" == *"'config': '$work/mcp-dir/config/.claude.json'"* ]]
verdict "status: reads Claude Code's configuration under CLAUDE_CONFIG_DIR"
# Another qnx-mac checkout whose server predates the skill, another program, a file that isn't JSON.
mkdir -p "$work/old-checkout/bin" "$work/old-checkout/skills/qnx-mac" "$work/mcp-other/home"
printf '#!/bin/sh\n' >"$work/old-checkout/bin/qnx-mac"
: >"$work/old-checkout/skills/qnx-mac/SKILL.md"
claude_config "$work/mcp-other/home/.claude.json" "$work/old-checkout/bin/qnx-mac"
skill_cmd mcp-other status --json
[[ $status == 0 && "$(target claude mcp_server)" == None && "$(target claude note)" == None ]]
verdict "status: a checkout whose server doesn't serve the skill counts for nothing"
claude_config "$work/mcp-other/home/.claude.json" /usr/bin/true
skill_cmd mcp-other status --json
[[ $status == 0 && "$(target claude mcp_server)" == None ]]
verdict "status: another program as the server counts for nothing"
echo '{"mcpServers": ' >"$work/mcp-other/home/.claude.json"
skill_cmd mcp-other status --json
[[ $status == 0 && "$(target claude mcp_server)" == None ]]
verdict "status: a configuration that isn't JSON is ignored"

# Whether Claude Code uses the server (code.claude.com/docs/en/mcp): local, then project, then user
# scope by name; projects.<project>.disabledMcpServers; disabledMcpjsonServers in any settings file;
# a .mcp.json server only once approved, from a project's settings only once the project is trusted.
# mcp_json <file> <JSON>: writes <JSON> to <file>, with @S@ for an entry that runs this checkout's
# server and @P@ for the case's directory.
mcp_json() {
  mkdir -p "$(dirname "$1")"
  S="{\"type\": \"stdio\", \"command\": \"$root/bin/qnx-mac\", \"args\": [\"mcp\", \"serve\"], \"env\": {}}" P="$case" \
    perl -e 'my $t = shift; $t =~ s/\@S\@/$ENV{S}/g; $t =~ s/\@P\@/$ENV{P}/g; print "$t\n"' "$2" >"$1"
}
unused() { json "[u['$1'] for u in [t for t in d['targets'] if t['target'] == 'claude'][0]['mcp_servers_unused']]"; }
case="$work/mcp-shadow"
mcp_json "$case/home/.claude.json" '{"mcpServers": {"qnx-mac": @S@}, "projects": {"@P@": {"mcpServers": {"qnx-mac": {"command": "/usr/bin/true", "args": []}}}}}'
skill_cmd mcp-shadow status --json
[[ $status == 0 && "$(target claude mcp_server)" == None && "$(unused scope)" == "['user']" ]] &&
  [[ "$(unused reason)" == "[\"Claude Code uses the local scope's qnx-mac instead, which doesn't serve the skill\"]" ]] &&
  [[ "$(target claude note)" == "the MCP server qnx-mac in Claude Code's user configuration (~/.claude.json) serves this skill, but Claude Code won't use it here: "* ]]
verdict "status: a user-scope server that a local entry of the same name overrides isn't used"
case="$work/mcp-both"
mcp_json "$case/home/.claude.json" '{"mcpServers": {"qnx-mac": @S@}, "projects": {"@P@": {"mcpServers": {"qnx-mac": @S@}}}}'
skill_cmd mcp-both status --json
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'local'"* && "$(unused scope)" == "[]" ]]
verdict "status: the same server in two scopes is the higher one's, used once"
case="$work/mcp-disabled"
mcp_json "$case/home/.claude.json" '{"mcpServers": {"qnx-mac": @S@}, "projects": {"@P@": {"disabledMcpServers": ["qnx-mac"]}}}'
skill_cmd mcp-disabled status --json
[[ $status == 0 && "$(target claude mcp_server)" == None ]] &&
  [[ "$(unused reason)" == "['turned off for this project in /mcp (disabledMcpServers in ~/.claude.json)']" ]]
verdict "status: a server turned off for the project (disabledMcpServers) isn't used"
mcp_json "$case/home/.claude.json" '{"mcpServers": {"qnx-mac": @S@}, "projects": {"@P@": {"disabledMcpServers": ["other"]}, "/elsewhere": {"disabledMcpServers": ["qnx-mac"]}}}'
skill_cmd mcp-disabled status --json
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'user'"* ]]
verdict "status: another server turned off, or this one in another project, doesn't count"
case="$work/mcp-pending"
mcp_json "$case/.mcp.json" '{"mcpServers": {"qnx-mac": @S@}}'
skill_cmd mcp-pending status --json
[[ $status == 0 && "$(target claude mcp_server)" == None ]] &&
  [[ "$(unused reason)" == "['not approved yet: claude asks to approve it when it starts here']" ]]
verdict "status: a .mcp.json server not approved yet isn't used"
# Approvals in the project's own settings count only once the project is trusted.
mcp_json "$case/.claude/settings.local.json" '{"enableAllProjectMcpServers": true}'
mcp_json "$case/.claude/settings.json" '{"enabledMcpjsonServers": ["qnx-mac"]}'
skill_cmd mcp-pending status --json
[[ $status == 0 && "$(target claude mcp_server)" == None ]]
verdict "status: approvals in an untrusted project's settings don't count"
mcp_json "$case/home/.claude.json" '{"projects": {"@P@": {"hasTrustDialogAccepted": true}}}'
skill_cmd mcp-pending status --json
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'project'"* ]]
verdict "status: approvals in a trusted project's settings count"
mcp_json "$case/.claude/settings.json" '{"enabledMcpjsonServers": ["qnx-mac"], "disabledMcpjsonServers": ["qnx-mac"]}'
skill_cmd mcp-pending status --json
[[ $status == 0 && "$(target claude mcp_server)" == None ]] &&
  [[ "$(unused reason)" == "['rejected by disabledMcpjsonServers in $case/.claude/settings.json']" ]]
verdict "status: a .mcp.json server that disabledMcpjsonServers rejects isn't used, approved or not"
# Only an approved .mcp.json entry hides the user scope's (Claude Code 2.1.345, claude mcp get): a
# pending or rejected one doesn't, a local one turned off in /mcp does.
case="$work/mcp-unapproved"
mcp_json "$case/home/.claude.json" '{"mcpServers": {"qnx-mac": @S@}, "projects": {"@P@": {"hasTrustDialogAccepted": true}}}'
mcp_json "$case/.mcp.json" '{"mcpServers": {"qnx-mac": @S@}}'
skill_cmd mcp-unapproved status --json
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'user'"* && "$(unused scope)" == "['project']" ]] &&
  [[ "$(unused reason)" == "['not approved yet: claude asks to approve it when it starts here']" ]]
verdict "status: a user-scope server under a pending .mcp.json entry of the same name is used"
mcp_json "$case/.mcp.json" '{"mcpServers": {"qnx-mac": {"command": "/usr/bin/true", "args": []}}}'
skill_cmd mcp-unapproved status --json
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'user'"* && "$(unused scope)" == "[]" ]]
verdict "status: a pending .mcp.json entry that doesn't serve the skill hides nothing"
mcp_json "$case/home/.claude/settings.json" '{"disabledMcpjsonServers": ["qnx-mac"]}'
skill_cmd mcp-unapproved status --json
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'user'"* && "$(unused scope)" == "[]" ]]
verdict "status: nor does a rejected one"
mcp_json "$case/home/.claude/settings.json" '{"enabledMcpjsonServers": ["qnx-mac"]}'
skill_cmd mcp-unapproved status --json
[[ $status == 0 && "$(target claude mcp_server)" == None && "$(unused scope)" == "['user']" ]] &&
  [[ "$(unused reason)" == "[\"Claude Code uses the project scope's qnx-mac instead, which doesn't serve the skill\"]" ]]
verdict "status: an approved one does"
rm -f "$case/.mcp.json" "$case/home/.claude/settings.json"
mcp_json "$case/home/.claude.json" '{"mcpServers": {"qnx-mac": @S@}, "projects": {"@P@": {"mcpServers": {"qnx-mac": {"command": "/usr/bin/true"}}, "disabledMcpServers": ["qnx-mac"]}}}'
skill_cmd mcp-unapproved status --json
[[ $status == 0 && "$(target claude mcp_server)" == None && "$(unused scope)" == "['user']" ]]
verdict "status: a local entry turned off in /mcp still hides the user scope's"

# From a subfolder, Claude Code 2.1.345 (claude mcp get) keys local servers by the main checkout's top
# in a git working tree (a linked worktree's too), else by the folder itself; reads the .mcp.json of
# the folder and of every parent, the nearest first; trusts the project when the folder, a parent up
# to the working tree's top, or that key is trusted; and reads the folder's .claude/settings.json and
# the .claude/settings.local.json of the folder and of that key. The tests make .git by hand.
# status_in <case> <folder>: skill status --json from $work/<case>/<folder>, HOME $work/<case>/home.
status_in() {
  case="$work/$1"
  (cd "$case/$2" && env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$case/home" /bin/bash "$qnx_mac" skill status --json) >"$out" 2>&1
  status=$?
}
case="$work/mcp-sub"
mkdir -p "$case/.git" "$case/src/deep"
mcp_json "$case/home/.claude.json" '{"projects": {"@P@": {"mcpServers": {"qnx-mac": @S@}}, "@P@/src": {"mcpServers": {"qnx-mac": {"command": "/usr/bin/true"}}}}}'
status_in mcp-sub src/deep
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'local'"* && "$(unused scope)" == "[]" ]]
verdict "status: in a git working tree's subfolder, the local servers of its top"
mv "$case/.git" "$case/not-git"
status_in mcp-sub src
[[ $status == 0 && "$(target claude mcp_server)" == None ]]
verdict "status: outside one, the subfolder's own"
case="$work/mcp-sub-json"
mkdir -p "$case/.git" "$case/src/deep"
mcp_json "$case/home/.claude/settings.json" '{"enabledMcpjsonServers": ["qnx-mac"]}'
mcp_json "$case/.mcp.json" '{"mcpServers": {"qnx-mac": @S@}}'
status_in mcp-sub-json src/deep
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'project', 'config': '$case/.mcp.json'"* ]]
verdict "status: a parent's .mcp.json"
mcp_json "$case/src/.mcp.json" '{"mcpServers": {"qnx-mac": {"command": "/usr/bin/true"}}}'
status_in mcp-sub-json src/deep
[[ $status == 0 && "$(target claude mcp_server)" == None && "$(unused scope)" == "['project']" ]] &&
  [[ "$(unused config)" == "['$case/.mcp.json']" ]]
verdict "status: a nearer .mcp.json's entry of the same name first"
echo '{"mcpServers": ' >"$case/src/.mcp.json"
status_in mcp-sub-json src/deep
[[ $status == 0 && "$(target claude mcp_server)" == *"'config': '$case/.mcp.json'"* ]]
verdict "status: a .mcp.json that isn't JSON is skipped"
case="$work/mcp-sub-trust"
mkdir -p "$case/.git" "$case/src/deep"
mcp_json "$case/.mcp.json" '{"mcpServers": {"qnx-mac": @S@}}'
mcp_json "$case/home/.claude.json" '{"projects": {"@P@/src": {"hasTrustDialogAccepted": true}}}'
mcp_json "$case/.claude/settings.local.json" '{"enabledMcpjsonServers": ["qnx-mac"]}'
status_in mcp-sub-trust src/deep
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'project'"* ]]
verdict "status: trusted from a parent in the working tree, approved in its top's settings.local.json"
mv "$case/.claude/settings.local.json" "$case/.claude/settings.json"
status_in mcp-sub-trust src/deep
[[ $status == 0 && "$(target claude mcp_server)" == None ]] &&
  [[ "$(unused reason)" == "['not approved yet: claude asks to approve it when it starts here']" ]]
verdict "status: not approved by the top's settings.json, from a subfolder"
mv "$case/.claude/settings.json" "$case/src/deep/.claude-settings.json"
mkdir -p "$case/src/deep/.claude"
mv "$case/src/deep/.claude-settings.json" "$case/src/deep/.claude/settings.json"
status_in mcp-sub-trust src/deep
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'project'"* ]]
verdict "status: approved by the folder's own settings.json"
mv "$case/.git" "$case/not-git"
status_in mcp-sub-trust src/deep
[[ $status == 0 && "$(target claude mcp_server)" == None ]]
verdict "status: outside a git working tree, only the folder's own trust counts"
case="$work/mcp-worktree"
mkdir -p "$case/main/.git/worktrees/wt" "$case/wt/src"
echo "gitdir: $case/main/.git/worktrees/wt" >"$case/wt/.git"
echo "../.." >"$case/main/.git/worktrees/wt/commondir"
mcp_json "$case/home/.claude.json" '{"projects": {"@P@/main": {"mcpServers": {"qnx-mac": @S@}}, "@P@/wt": {"mcpServers": {"qnx-mac": {"command": "/usr/bin/true"}}}}}'
status_in mcp-worktree wt/src
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'local'"* && "$(unused scope)" == "[]" ]]
verdict "status: in a linked worktree, the local servers of the main checkout"
case="$work/mcp-install-args"
mcp_json "$case/home/.claude.json" '{"mcpServers": {"qnx-mac": {"command": "'"$root"'/bin/qnx-mac", "args": ["mcp", "install"]}}}'
skill_cmd mcp-install-args status --json
[[ $status == 0 && "$(target claude mcp_server)" == None && "$(unused name)" == "[]" ]]
verdict "status: a qnx-mac entry that runs mcp install, not mcp serve, counts for nothing"
# The notes for a link that isn't this checkout's, and for a path status can't look at.
case="$work/mcp-other-link"
mkdir -p "$case/home/.claude/skills" "$case/elsewhere"
ln -s "$case/elsewhere" "$case/home/.claude/skills/qnx-mac"
mcp_json "$case/home/.claude.json" '{"mcpServers": {"qnx-mac": @S@}}'
skill_cmd mcp-other-link status --json
[[ $status == 0 && "$(target claude state)" == other ]] &&
  [[ "$(target claude note)" == *"; Claude Code lists the skill this link leads to as qnx-mac, and this checkout's as qnx-mac:qnx-mac from the MCP server"* ]]
verdict "status: with another skill's link, says which skill each name is"
case="$work/mcp-unknown"
mkdir -p "$case/home/.claude/skills"
mcp_json "$case/home/.claude.json" '{"mcpServers": {"qnx-mac": @S@}}'
chmod 000 "$case/home/.claude/skills"
skill_cmd mcp-unknown status --json
chmod 755 "$case/home/.claude/skills"
[[ $status == 1 && "$(target claude state)" == unknown && "$(target claude mcp_server)" == *"'scope': 'user'"* ]] &&
  [[ "$(target claude note)" == "Claude Code gets this skill as qnx-mac:qnx-mac from the MCP server qnx-mac in Claude Code's user configuration (~/.claude.json); whether it lists another as qnx-mac here couldn't be checked" ]]
verdict "status: a path it can't look at still says what the MCP server gives"

# ~/.claude.json holds every project Claude Code has opened: about 50 MB of other projects, whose
# strings hold brackets and escaped quotes, before the server. status reads only what it needs.
case="$work/mcp-large"
mkdir -p "$case/home"
S="{\"command\": \"$root/bin/qnx-mac\", \"args\": [\"mcp\", \"serve\"]}" perl -e '
  my $item = "{\"display\":\"" . ("x" x 120) . " \\\"q\\\" {[]} ]\",\"pastedContents\":{},\"n\":[1,2.5,-3e2,true,null]}";
  my $project = "{\"history\":[" . join(",", ($item) x 40) . "],\"allowedTools\":[],\"lastCost\":1.5}";
  print "{\"numStartups\": 3, \"projects\": {";
  print join(",", map { "\"/Users/someone/p$_\":$project" } 1 .. 8000);
  print "}, \"mcpServers\": {\"qnx-mac\": $ENV{S}}}\n"' >"$case/home/.claude.json"
size=$(stat -f %z "$case/home/.claude.json")
started=$(perl -MTime::HiRes=time -e 'printf "%.2f", time')
skill_cmd mcp-large status --json
took=$(perl -MTime::HiRes=time -e 'printf "%.2f", time - $ARGV[0]' "$started")
[[ $status == 0 && $size -gt 40000000 && "$(target claude mcp_server)" == *"'scope': 'user'"* ]] &&
  perl -e 'exit($ARGV[0] < 5 ? 0 : 1)' "$took"
verdict "status: a ~/.claude.json of $((size / 1000000)) MB is read in under 5 seconds ($took s)"
# Valid JSON that a single pass of a repeated pattern can't get through (Perl stops one after 65,534
# repeats): before the server, a string of 100,000 escapes, one of 40,000 escaped quotes, a list of
# 40,000 items, 40,000 other projects. Each read right, and the large file with all of them still
# within the bound: scanned, not decoded whole.
# long_json <file> <members>: writes a ~/.claude.json with the Perl expression <members> (a list of
# "name":value texts, with $S for this checkout's server entry) before mcpServers and the local
# project's entry.
long_json() {
  mkdir -p "$(dirname "$1")"
  S="{\"command\": \"$root/bin/qnx-mac\", \"args\": [\"mcp\", \"serve\"]}" P="$case" perl -e '
    my $S = $ENV{S};
    my @members = eval $ARGV[0];
    die $@ if $@;
    print "{", join(",", @members), ", \"mcpServers\": {\"qnx-mac\": $S}}\n"' "$2" >"$1"
}
case="$work/mcp-long"
# shellcheck disable=SC2016 # Perl expressions, expanded by Perl
for members in \
  "a string of 100,000 escapes@@"'"\"cachedChangelog\": \"" . ("line\\n" x 100000) . "\""' \
  "a string of 40,000 escaped quotes@@"'"\"tips\": \"" . ("a\\\"" x 40000) . "\""' \
  "a list of 40,000 strings@@"'"\"history\": [" . join(",", ("\"x\"") x 40000) . "]"' \
  "an object of 40,000 numbers@@"'"\"counts\": {" . join(",", map { "\"k$_\": $_" } 1 .. 40000) . "}"'; do
  long_json "$case/home/.claude.json" "${members#*@@}"
  skill_cmd mcp-long status --json
  [[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'user'"* ]]
  verdict "status: finds the server after ${members%%@@*}"
done
# shellcheck disable=SC2016
long_json "$case/home/.claude.json" '"\"projects\": {" . join(",", map { "\"/p$_\": $_" } 1 .. 40000)
  . ", \"$ENV{P}\": {\"mcpServers\": {\"qnx-mac\": $S}}}"'
skill_cmd mcp-long status --json
[[ $status == 0 && "$(target claude mcp_server)" == *"'scope': 'local'"* ]]
verdict "status: finds the local server after 40,000 other projects"
# shellcheck disable=SC2016
LARGE="$work/mcp-large/home/.claude.json" long_json "$case/home/.claude.json" '
  "\"other\": " . do { local (@ARGV, $/) = $ENV{LARGE}; <> },
  "\"a\": \"" . ("line\\n" x 100000) . "\"", "\"b\": [" . join(",", ("\"x\"") x 40000) . "]"'
size=$(stat -f %z "$case/home/.claude.json")
started=$(perl -MTime::HiRes=time -e 'printf "%.2f", time')
skill_cmd mcp-long status --json
took=$(perl -MTime::HiRes=time -e 'printf "%.2f", time - $ARGV[0]' "$started")
[[ $status == 0 && $size -gt 40000000 && "$(target claude mcp_server)" == *"'scope': 'user'"* ]] && perl -e 'exit($ARGV[0] < 5 ? 0 : 1)' "$took"
verdict "status: a large ~/.claude.json with those in it is still scanned in under 5 seconds ($took s)"

skill_cmd mcp-twice install --json
[[ $status == 0 ]] && is_json && [[ "$(json "'mcp_server' in d['targets'][0]")" == False ]]
verdict "install: its JSON is as before, without mcp_server"

# A path it can't look at (a skills folder it may not read): unknown, ok false, exit 1.
mkdir -p "$work/unreadable/home/.claude/skills"
chmod 000 "$work/unreadable/home/.claude/skills"
skill_cmd unreadable status --json
chmod 755 "$work/unreadable/home/.claude/skills"
[[ $status == 1 && "$(target claude state)" == unknown && "$(target claude ok)" == False ]] &&
  [[ "$(target claude error)" == *"Permission denied"* && "$(target agents state)" == absent ]]
verdict "status: a path it can't look at is unknown, and exits 1"

# ---------------------------------------------------------------------------------------------- zip

mkdir -p "$work/zip/out"
skill_cmd zip install --zip out --json
zip="$case/out/qnx-mac.zip"
[[ $status == 0 && -f "$zip" && "$(target zip path)" == "$zip" && "$(target zip changed)" == True ]] &&
  [[ "$(json "[t['target'] for t in d['targets']]")" == "['zip']" && ! -e "$case/home/.claude" ]] &&
  [[ "$(target zip note)" == *"doesn't update itself"* ]]
verdict "install --zip <directory>: writes qnx-mac.zip there, and only the zip"

unzip -Z1 "$zip" >"$out"
! grep -v '^qnx-mac/' "$out" && grep -qx 'qnx-mac/SKILL.md' "$out" && grep -qx 'qnx-mac/references/rust.md' "$out" &&
  ! grep -q '/\.' "$out" &&
  [[ "$(grep -c '\.md$' "$out")" == "$(find "$skill" -name '*.md' | wc -l | tr -d ' ')" ]]
verdict "install --zip: the skill's folder is at the zip's top, with SKILL.md and every reference"

mkdir -p "$work/unzipped"
# Each zipped file but SKILL.md is the skill's, byte for byte (which files: the git check below).
(cd "$work/unzipped" && unzip -q "$zip") && (cd "$work/unzipped/qnx-mac" && find . -type f ! -name SKILL.md) >"$work/zipped" &&
  [[ -s "$work/zipped" ]] && while read -r file; do
    cmp "$skill/$file" "$work/unzipped/qnx-mac/$file" || echo "differs: $file"
  done <"$work/zipped" >"$out" && [[ ! -s "$out" ]]
verdict "install --zip: the zip holds the skill's references exactly"

# The zip's SKILL.md is the skill's with the short description (Claude's upload asks for at most 200
# characters), kept outside the skill's folder so that it is neither zipped nor loaded with the skill.
short="$(cat "$root/share/qnx-mac/skill-zip-description.txt")"
zipped_md="$work/unzipped/qnx-mac/SKILL.md"
awk 'NR == 1 && $0 == "---" { inside = 1; next } inside && $0 == "---" { exit } inside { print }' "$zipped_md" >"$work/zip-frontmatter"
zip_description="$(sed -n 's/^description: //p' "$work/zip-frontmatter")"
zip_length="$(printf '%s' "$zip_description" | perl -CS -ne 'print length')"
echo "zip's description: $zip_length characters: $zip_description" >"$out"
[[ "$zip_description" == "$short" && $zip_length -ge 1 && $zip_length -le 200 && "$zip_description" != *[\<\>]* ]]
verdict "install --zip: the zip's description is the short one, at most 200 characters, no angle brackets"
yaml_check "$work/zip-frontmatter" "$short" >"$out" 2>&1
verdict "install --zip: the zip's frontmatter is valid YAML, named qnx-mac, with the short description"
diff <(grep -v '^description: ' "$skill/SKILL.md") <(grep -v '^description: ' "$zipped_md") >"$out" &&
  [[ "$(grep -c '^description: ' "$zipped_md")" == 1 ]]
verdict "install --zip: the zip's SKILL.md differs from the skill's only in its description"
grep -qxF "description: $description" "$skill/SKILL.md"
verdict "install --zip: the skill's own SKILL.md keeps the full description"

# The zip holds the skill's own files, those git tracks, and nothing else.
if tracked="$(git -C "$root" ls-files -- skills/qnx-mac 2>/dev/null)" && [[ -n "$tracked" ]]; then
  diff <(printf '%s\n' "$tracked" | sed 's|^skills/||' | sort) <(unzip -Z1 "$zip" | grep -v '/$' | sort) >"$out"
  verdict "install --zip: the zip holds exactly the skill's files that git tracks"
else
  echo "skip install --zip: the zip holds exactly the skill's tracked files (no git checkout)"
fi

skill_cmd zip install --zip out/qnx-mac.zip --json
[[ $status == 0 && "$(target zip changed)" == False ]]
verdict "install --zip: running it again changes nothing"

# A zip of the skill that differs (an older one) is replaced without --force.
cp "$zipped_md" "$work/zip-skill.md"
(cd "$work/unzipped" && echo old >>qnx-mac/SKILL.md && rm -f "$zip" && zip -q -r "$zip" qnx-mac)
skill_cmd zip install --zip "$work/zip/out/" --json
[[ $status == 0 && "$(target zip changed)" == True && "$(target zip replaced)" == True ]] &&
  unzip -p "$zip" qnx-mac/SKILL.md | cmp -s - "$work/zip-skill.md"
verdict "install --zip: replaces an older zip of the skill, given an absolute directory path"

echo "my notes" >"$work/zip/out/notes.zip"
skill_cmd zip install --zip out/notes.zip --json
[[ $status == 1 && "$(target zip ok)" == False ]] && [[ "$(target zip error)" == *"--force"* ]] &&
  [[ "$(cat "$work/zip/out/notes.zip")" == "my notes" ]]
verdict "install --zip: another file at that path is left alone without --force"
skill_cmd zip install --zip out/notes.zip --force --json
[[ $status == 0 && "$(target zip replaced)" == True ]] && grep -qx qnx-mac/SKILL.md <<<"$(unzip -Z1 "$work/zip/out/notes.zip")"
verdict "install --zip --force: replaces it"

# Other zips: only a zip of this skill as --zip writes it (the same entries, a SKILL.md named
# qnx-mac) is replaced without --force. zip_case <name> <setup>: builds $work/zips/<name>/qnx-mac.zip
# from the files the setup makes in a folder of its own, and checks that it is left alone.
zip_case() {
  local dir="$work/zips/$1"
  mkdir -p "$dir/src"
  (cd "$dir/src" && eval "$2" && /usr/bin/zip -q -r "$dir/qnx-mac.zip" . -x '.')
  cp "$dir/qnx-mac.zip" "$dir/before.zip"
  skill_cmd "zips/$1" install --zip qnx-mac.zip --json
  [[ $status == 1 && "$(target zip ok)" == False && "$(target zip error)" == *"--force"* ]] &&
    cmp -s "$dir/qnx-mac.zip" "$dir/before.zip"
}
zip_case unrelated 'mkdir -p photos && echo jpeg >photos/beach.jpg'
verdict "install --zip: an unrelated zip at that path is left alone without --force"
zip_case other-files "mkdir qnx-mac && printf -- '---\nname: qnx-mac\ndescription: mine\n---\n' >qnx-mac/SKILL.md && echo mine >qnx-mac/mine.txt"
verdict "install --zip: another qnx-mac skill's zip, with other files, is left alone without --force"
zip_case other-name "cp -R '$skill' qnx-mac && sed -i '' 's/^name: qnx-mac\$/name: not-qnx-mac/' qnx-mac/SKILL.md"
verdict "install --zip: a zip with the skill's files but another name is left alone without --force"
[[ "$(target zip error)" == *"isn't a zip of the qnx-mac skill"* ]]
verdict "install --zip: the refusal says it isn't a zip of the qnx-mac skill"

# A copy of the checkout with what a skill's folder gathers, the helper run on it as bin/qnx-mac runs
# it. copy_root <name>: makes $work/copy-<name>, a root with the skill and the zip's description.
# copy_cmd <name> [args...]: runs the helper there, HOME=$work/copy-<name>/home; sets $status.
copy_root() {
  rm -rf "$work/copy-$1"
  mkdir -p "$work/copy-$1/skills" "$work/copy-$1/share/qnx-mac" "$work/copy-$1/home"
  cp -R "$skill" "$work/copy-$1/skills/qnx-mac"
  cp "$root/share/qnx-mac/skill-zip-description.txt" "$work/copy-$1/share/qnx-mac/"
}
copy_cmd() {
  local name="$1"
  shift
  (cd "$work/copy-$name" && env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$work/copy-$name/home" \
    perl "$root/libexec/qnx-mac/skill-install.pl" "$work/copy-$name" "$@") >"$out" 2>&1
  status=$?
}

copy_root hidden
copied="$work/copy-hidden/skills/qnx-mac"
echo finder >"$copied/.DS_Store"
echo finder >"$copied/references/.DS_Store"
echo hidden >"$copied/references/.notes.md"
echo backup >"$copied/SKILL.md~"
echo backup >"$copied/references/rust.md.orig"
mkdir -p "$copied/.git" && echo git >"$copied/.git/HEAD"
cp "$zip" "$copied/qnx-mac.zip"
copy_cmd hidden install --zip out.zip --json
[[ $status == 0 ]] && diff <(unzip -Z1 "$zip") <(unzip -Z1 "$work/copy-hidden/out.zip") >"$out"
verdict "install --zip: hidden files (.DS_Store), backups and a zip in the skill's folder stay out of the zip"

copy_root symlink
echo secret >"$work/outside.txt"
ln -s "$work/outside.txt" "$work/copy-symlink/skills/qnx-mac/references/linked.md"
copy_cmd symlink install --zip out.zip --json
[[ $status == 1 && "$(target zip ok)" == False ]] && [[ "$(target zip error)" == *"symbolic link, references/linked.md"* ]] &&
  [[ ! -e "$work/copy-symlink/out.zip" ]]
verdict "install --zip: a symbolic link in the skill's folder is refused, and no zip is written"

copy_root inside
copy_cmd inside install --zip skills/qnx-mac/ --json
[[ $status == 1 && "$(target zip error)" == *"inside the skill's own folder"* ]] &&
  [[ ! -e "$work/copy-inside/skills/qnx-mac/qnx-mac.zip" ]]
verdict "install --zip: a path inside the skill's folder is refused"
copy_cmd inside install --zip skills/qnx-mac/references/x.zip --force
[[ $status == 1 ]] && grep -q "inside the skill's own folder" "$out" && [[ ! -e "$work/copy-inside/skills/qnx-mac/references/x.zip" ]]
verdict "install --zip --force: still refused inside the skill's folder"

skill_cmd zip install --zip no/such/dir/qnx-mac.zip --json
[[ $status == 1 && "$(target zip error)" == *"no folder"* ]] && [[ ! -e "$case/no" ]]
verdict "install --zip: a missing folder is an error, not created"

ls -a "$work/zip/out" >"$out"
! grep -q '^\.qnx-mac-skill' "$out"
verdict "install --zip: leaves no temporary file"

skill_cmd zip install --claude --zip out --json
[[ $status == 0 && "$(json "[t['target'] for t in d['targets']]")" == "['claude', 'zip']" ]]
verdict "install --claude --zip: both"

# ------------------------------------------------------------------------------------- usage errors

skill_cmd usage uninstall --zip out --json
[[ $status == 2 ]] && is_json && [[ "$(json "d['ok']")" == False ]]
verdict "uninstall --zip: a usage error (2), as JSON"
skill_cmd usage install --bogus
[[ $status == 2 ]] && grep -q 'unknown option for skill install: --bogus' "$out" && grep -q 'usage: qnx-mac skill' "$out"
verdict "install: an unknown option is a usage error with the usage"
skill_cmd usage install --zip
[[ $status == 2 ]] && grep -q -- '--zip needs' "$out"
verdict "install --zip: needs a file"
skill_cmd usage install --zip --json
[[ $status == 2 ]] && is_json && [[ "$(json "d['error']")" == *"not an option: --json"* ]] && [[ ! -e "$case/--json" ]]
verdict "install --zip --json: an option is no file name, a usage error as JSON, and no file named --json"
skill_cmd usage install --zip=-x
[[ $status == 2 ]] && grep -q 'give ./-x' "$out" && [[ ! -e "$case/-x" ]]
verdict "install --zip=-x: refused, and says how to name such a file"
skill_cmd usage --json install
[[ $status == 2 ]] && is_json && [[ "$(json "d['error']")" == *"qnx-mac skill install --json"* && "$(json "d['command']")" == install ]]
verdict "skill --json install: a usage error, as JSON, that says the command comes first"
skill_cmd usage status --claude
[[ $status == 2 ]] && grep -q 'skill status reports on every target' "$out"
verdict "status: takes no targets"
skill_cmd usage uninstall --force
[[ $status == 2 ]] && grep -q 'uninstall never removes what it didn.t link' "$out"
verdict "uninstall --force: refused, uninstall never removes what it didn't link"
skill_cmd usage
[[ $status == 2 ]] && grep -q 'qnx-mac skill install' "$out"
verdict "skill: no command prints the usage and exits 2"
skill_cmd usage --help
[[ $status == 0 ]] && grep -q 'qnx-mac skill uninstall' "$out"
verdict "skill --help: the command's usage"
[[ ! -e "$work/usage/home/.claude" && ! -e "$work/usage/home/.agents" ]]
verdict "usage errors touch nothing"

# A HOME that isn't a directory: no skills folder to link into. Each runs in a folder of its own
# under $work, so that a HOME taken as relative could never write into the checkout.
mkdir -p "$work/home-cases"
(cd "$work/home-cases" && env -i PATH=/usr/bin:/bin HOME=relative /bin/bash "$qnx_mac" skill install --json) >"$out" 2>&1
[[ $? == 1 ]] && is_json && [[ "$(json "d['error']")" == *"relative, which isn't an absolute path"* ]] &&
  [[ ! -e "$work/home-cases/relative" && ! -e "$root/relative" ]]
verdict "install: refuses a relative HOME, and writes nothing under it"
(cd "$work/home-cases" && env -i PATH=/usr/bin:/bin /bin/bash "$qnx_mac" skill install --json) >"$out" 2>&1
[[ $? == 1 ]] && is_json && [[ "$(json "d['error']")" == "HOME isn't set, so there is no skills folder to link into" ]]
verdict "install --json: with HOME unset, the helper's own error, as JSON"
(cd "$work/home-cases" && env -i PATH=/usr/bin:/bin /bin/bash "$qnx_mac" skill status) >"$out" 2>&1
[[ $? == 1 ]] && grep -qx "qnx-mac: HOME isn't set, so there is no skills folder to link into" "$out"
verdict "status: with HOME unset, says so"
echo file >"$work/home-cases/home-file"
(cd "$work/home-cases" && env -i PATH=/usr/bin:/bin HOME="$work/home-cases/home-file" /bin/bash "$qnx_mac" skill install --json) >"$out" 2>&1
[[ $? == 1 ]] && is_json && [[ "$(json "d['error']")" == *"home-file, which isn't a directory"* ]] &&
  [[ "$(cat "$work/home-cases/home-file")" == file ]]
verdict "install: a HOME that is a file is refused as not a directory"
(cd "$work/home-cases" && env -i PATH=/usr/bin:/bin HOME="$work/home-cases/nowhere" /bin/bash "$qnx_mac" skill install --json) >"$out" 2>&1
[[ $? == 1 ]] && [[ "$(json "d['error']")" == *"nowhere, which doesn't exist"* ]] && [[ ! -e "$work/home-cases/nowhere" ]]
verdict "install: a HOME that doesn't exist is refused, not created"

# ------------------------------------------------------------------------------------------ the end

[[ "$(real_listing)" == "$real_before" ]]
verdict "the person's own skills folders and ~/.codex are unchanged"

if [[ $failures -gt 0 ]]; then
  echo "skill: $failures FAILED"
  exit 1
fi
echo "skill: PASS"
