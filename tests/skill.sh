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

# ------------------------------------------------------------------------------------------ install

skill_cmd fresh install --json
home="$case/home"
[[ $status == 0 ]] && is_json && [[ "$(json "d['ok']")" == True && "$(json "len(d['targets'])")" == 2 ]] &&
  linked_here "$home/.claude/skills/qnx-mac" && linked_here "$home/.agents/skills/qnx-mac" &&
  [[ "$(readlink "$home/.claude/skills/qnx-mac")" == "$skill" ]] &&
  [[ "$(target claude state)" == linked && "$(target claude changed)" == True ]] &&
  [[ "$(target agents state)" == linked && "$(target agents changed)" == True ]]
verdict "install: by default, links both skills folders, which it creates, to the checkout's skill"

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

# ------------------------------------------------------------------------------------------- status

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
(cd "$work/unzipped" && unzip -q "$zip") && diff -r "$skill" "$work/unzipped/qnx-mac" >"$out"
verdict "install --zip: the zip holds the skill exactly"

skill_cmd zip install --zip out/qnx-mac.zip --json
[[ $status == 0 && "$(target zip changed)" == False ]]
verdict "install --zip: running it again changes nothing"

# A zip of the skill that differs (an older one) is replaced without --force.
(cd "$work/unzipped" && echo old >>qnx-mac/SKILL.md && rm -f "$zip" && zip -q -r "$zip" qnx-mac)
skill_cmd zip install --zip "$work/zip/out/" --json
[[ $status == 0 && "$(target zip changed)" == True && "$(target zip replaced)" == True ]] &&
  [[ "$(unzip -p "$zip" qnx-mac/SKILL.md)" == "$(cat "$skill/SKILL.md")" ]]
verdict "install --zip: replaces an older zip of the skill, given an absolute directory path"

echo "my notes" >"$work/zip/out/notes.zip"
skill_cmd zip install --zip out/notes.zip --json
[[ $status == 1 && "$(target zip ok)" == False ]] && [[ "$(target zip error)" == *"--force"* ]] &&
  [[ "$(cat "$work/zip/out/notes.zip")" == "my notes" ]]
verdict "install --zip: another file at that path is left alone without --force"
skill_cmd zip install --zip out/notes.zip --force --json
[[ $status == 0 && "$(target zip replaced)" == True ]] && unzip -Z1 "$work/zip/out/notes.zip" | grep -qx qnx-mac/SKILL.md
verdict "install --zip --force: replaces it"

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
