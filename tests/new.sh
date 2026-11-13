#!/bin/bash
# Check qnx-mac new: every template in share/qnx-mac/templates is generated into a directory whose
# path has a space and a ', with its placeholders replaced, configured with CMake, built with no
# warnings, and read by clangd with no errors; --list, --json, the name rules, the refusals (an
# unknown template, a directory in the way, a bad option), --force keeping files, --no-configure,
# --no-editor, --zed, a missing cmake and a failed write; and how cmake/qnx-mac.cmake finds the
# toolchain file. Needs LLVM, clangd and the target files, but no QNX; skips what needs CMake if it
# isn't installed.
#
# With --target (from tests/target-tests.sh), it also runs every template's ctest on QNX with qnx-mac
# run, then breaks each template's program in one place and checks that its test fails. Exits 0 when
# every check passes.
set -uo pipefail
trap 'exit 130' INT

# The physical path: the drivers and the toolchain file name their own files with their real path.
root="$(cd "$(dirname "$0")/.." && pwd -P)"
qnx_mac="$root/bin/qnx-mac"
templates_dir="$root/share/qnx-mac/templates"
run_on_qnx=false
[[ "${1:-}" != --target ]] || run_on_qnx=true

source "$root/libexec/qnx-mac/config.sh"
clangd="$QNX_MAC_LLVM/bin/clangd"
[[ -x "$clangd" ]] || { echo "new: clangd not found at $clangd: brew install llvm"; exit 1; }
[[ -d "$QNX_MAC_SYSROOT/target/qnx/usr/include" ]] ||
  { echo "new: no QNX target files in $QNX_MAC_SYSROOT: run qnx-mac setup"; exit 1; }
have_cmake=true
command -v cmake >/dev/null || have_cmake=false

work="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$work"' EXIT

# qnx-mac new runs qnx-mac editor, which writes a .clangd at the root of the target files. To leave
# ~/.qnx-mac alone, the test uses target files of its own, as tests/editor.sh does: a copy of the
# headers and links to the libraries.
sysroot="$work/sysroot"
mkdir -p "$sysroot/target/qnx/usr"
cp -R "$QNX_MAC_SYSROOT/target/qnx/usr/include" "$sysroot/target/qnx/usr/"
ln -s "$QNX_MAC_SYSROOT/target/qnx/aarch64le" "$sysroot/target/qnx/aarch64le"
ln -s "$QNX_MAC_SYSROOT/gcc" "$sysroot/gcc"
export QNX_MAC_SYSROOT="$sysroot"
unset QNX_MAC_CMAKE_TOOLCHAIN
# A test program that crashes on QNX leaves its core here, never in the user's store.
export QNX_MAC_CORE_STORE="$work/cores"

# The projects go under a path with a space and a '.
projects="$work/it's projects"
mkdir -p "$projects"

passed=0
failed=()

# check <name> <command...>: run the command in the work directory and record the result.
check() {
  local name="$1"
  shift
  if (cd "$work" && "$@") > "$work/log" 2>&1; then
    passed=$((passed + 1))
    echo "ok   $name"
  else
    failed+=("$name")
    echo "FAIL $name"
    sed 's/^/     /' "$work/log" | tail -30
  fi
}

# json <file> <field>[.<field>...]: a value of a JSON result; arrays are joined with commas.
json() {
  perl -MJSON::PP -e 'local $/; open(my $f, "<", $ARGV[0]) or die "$ARGV[0]: $!"; my $v = JSON::PP->new->utf8->decode(<$f>);
    for my $k (split /\./, $ARGV[1]) { $v = ref $v eq "ARRAY" ? $v->[$k] : $v->{$k} }
    print ref $v eq "ARRAY" ? join(",", map { ref $_ eq "HASH" ? $_->{name} : $_ } @$v)
      : !defined $v ? "null" : JSON::PP::is_bool($v) ? ($v ? "true" : "false") : $v' "$1" "$2"
}

# The templates, in the order of their manifests' "order" fields, which --list must keep.
template_list=()
while IFS= read -r template; do
  template_list+=("$template")
done < <(perl -MJSON::PP -e 'my %o; for my $m (glob "$ARGV[0]/*/template.json") { open(my $f, "<", $m) or die;
    local $/; my ($n) = $m =~ m{([^/]+)/template\.json$}; $o{$n} = decode_json(<$f>)->{order} }
    print "$_\n" for sort { $o{$a} <=> $o{$b} } keys %o' "$templates_dir")
[[ ${#template_list[@]} -gt 0 ]] || { echo "new: no templates in $templates_dir"; exit 1; }
# has_template <name>: succeeds if the checkout has that template.
has_template() {
  [[ -f "$templates_dir/$1/template.json" ]]
}

# Everything CMake runs goes through this: only what cmake and the generators need is on PATH, so
# the generated project must find qnx-mac's toolchain file itself.
tools_path="/usr/bin:/bin"
if [[ "$have_cmake" == true ]]; then
  tools_path="$(dirname "$(command -v cmake)"):$tools_path"
fi
clean_env=(env -i HOME="$HOME" PATH="$tools_path" TMPDIR="${TMPDIR:-/tmp}" QNX_MAC_SYSROOT="$sysroot")
for setting in QNX_MAC_HOME QNX_MAC_LLVM QNX_MAC_LLD; do
  [[ -z "${!setting:-}" ]] || clean_env+=("$setting=${!setting}")
done

# --------------------------------------------------------------------------------------- --list

list_text() {
  local out names
  out="$("$qnx_mac" new --list)" || return 1
  printf '%s\n' "$out"
  names="$(sed -n 's/^  \([a-z]*\) .*/\1/p' <<< "$out" | paste -sd ' ' -)"
  [[ "$names" == "${template_list[*]}" ]]
}
check "new --list shows the templates in order (${template_list[*]})" list_text

list_json() {
  "$qnx_mac" new --list --json > list.json || return 1
  cat list.json
  [[ "$(json list.json ok)" == true && "$(json list.json templates)" == "$(IFS=,; echo "${template_list[*]}")" &&
    "$(json list.json templates.0.version)" == 1 && -n "$(json list.json templates.0.description)" &&
    -n "$(json list.json templates.0.programs)" && -n "$(json list.json templates.0.tests)" ]]
}
check "new --list --json lists them with versions, descriptions and programs" list_json

# ------------------------------------------------------------------------------- every template

# The files a template gives a project named probe: its own, common/'s, and the two new writes.
expected_files() {
  (cd "$templates_dir/common" && find . -type f) | sed 's|^\./||'
  (cd "$templates_dir/$1" && find . -type f ! -name template.json) | sed 's|^\./||'
  printf '%s\n' .qnx-mac-template cmake/qnx-mac.local.cmake
}
expected_sorted() {
  expected_files "$1" | sed -e 's|^dot-|.|' -e 's|/dot-|/.|g' -e 's/@name@/probe/g' | sort -u | paste -sd, -
}

# generate <template>: qnx-mac new --json <template> probe into "<projects>/<template> dir", with
# cmake on PATH. Leaves the result in <template>.json.
generate() {
  PATH="$tools_path:$PATH" "$qnx_mac" new --json "$1" probe "$projects/$1 dir" > "$work/$1.json" 2> "$work/$1.err"
}

no_placeholders_left() {
  local dir="$1" left
  left="$(grep -rlE '@(name|name_c|NAME_C)@' "$dir" --exclude-dir=build || true)"
  [[ -z "$left" ]] || { echo "placeholders left in: $left"; return 1; }
  left="$(find "$dir" -name '*@*' -o -name 'dot-*' | grep -v '/build/' || true)"
  [[ -z "$left" ]] || { echo "file names not replaced: $left"; return 1; }
}

clangd_check() {
  local status=0
  (cd "$(dirname "$1")" && "$clangd" --check="$1" --check-locations=false) > "$1.clangd.log" 2>&1 || status=$?
  grep '^E\[' "$1.clangd.log" || true
  [[ $status == 0 ]] || { echo "clangd --check $1 exited $status"; return 1; }
  grep -q -- '-triple aarch64-unknown-none-elf' "$1.clangd.log" || { echo "$1 not compiled for QNX"; return 1; }
}

for template in "${template_list[@]}"; do
  dir="$projects/$template dir"

  generated() {
    local status=0
    generate "$template" || status=$?
    cat "$work/$template.json" "$work/$template.err"
    [[ $status == 0 ]] || { echo "exit status $status"; return 1; }
    local files
    files="$(json "$work/$template.json" files | tr ',' '\n' | sort | paste -sd, -)"
    [[ "$(json "$work/$template.json" ok)" == true && "$(json "$work/$template.json" template)" == "$template" &&
      "$(json "$work/$template.json" template_version)" == 1 && "$(json "$work/$template.json" name)" == probe &&
      "$(json "$work/$template.json" directory)" == "$dir" && -z "$(json "$work/$template.json" kept)" &&
      "$files" == "$(expected_sorted "$template")" &&
      "$(json "$work/$template.json" editor.clangd)" == true && "$(json "$work/$template.json" editor.vscode)" == true &&
      "$(json "$work/$template.json" editor.zed)" == false &&
      "$(json "$work/$template.json" next)" == "cmake --build --preset qnx,qnx-mac vm start,ctest --preset qnx" ]] ||
      { echo "files: $files"; echo "expected: $(expected_sorted "$template")"; return 1; }
    # JSON only on standard output.
    [[ "$(wc -l < "$work/$template.json")" -eq 1 ]]
  }
  check "$template: new --json writes the project" generated

  substituted() {
    no_placeholders_left "$dir" || return 1
    grep -qx "template=$template" "$dir/.qnx-mac-template" && grep -qx 'version=1' "$dir/.qnx-mac-template" &&
      grep -qx 'name=probe' "$dir/.qnx-mac-template" && grep -q '^qnx_mac=' "$dir/.qnx-mac-template" &&
      grep -qx 'build/' "$dir/.gitignore" && grep -qx 'cmake/qnx-mac.local.cmake' "$dir/.gitignore" &&
      grep -qF "$root/share/qnx-mac/qnx-mac.toolchain.cmake" "$dir/cmake/qnx-mac.local.cmake" &&
      grep -q '"default": "build/probe"' "$dir/.vscode/launch.json" &&
      grep -q 'qnx-mac new' "$dir/README.md" && grep -q '0BSD' "$dir/README.md" && grep -q 'CMake 3.24' "$dir/README.md"
  }
  check "$template: placeholders replaced, records, .gitignore, launch.json's program" substituted

  if [[ "$have_cmake" == true ]]; then
    configured() {
      [[ "$(json "$work/$template.json" configured)" == true && "$(json "$work/$template.json" configure_error)" == null ]] &&
        [[ -f "$dir/build/compile_commands.json" ]] &&
        grep -qx "QNX_MAC_COMMAND:FILEPATH=$root/bin/qnx-mac" "$dir/build/CMakeCache.txt"
    }
    check "$template: configured with cmake --preset qnx, with QNX_MAC_COMMAND" configured

    built() {
      local out
      out="$(cd "$dir" && "${clean_env[@]}" cmake --build --preset qnx --clean-first 2>&1)" || { printf '%s\n' "$out"; return 1; }
      printf '%s\n' "$out"
      ! grep -qi 'warning' <<< "$out"
    }
    check "$template: builds with no warnings, with only cmake on PATH" built

    tests_listed() {
      local listed expected
      listed="$(cd "$dir" && "${clean_env[@]}" ctest --preset qnx -N | sed -n 's/^ *Test *#[0-9]*: //p' | sort | paste -sd, -)"
      expected="$(perl -MJSON::PP -e 'local $/; open(my $f, "<", $ARGV[0]) or die; print join(",", sort map { s/\@name\@/probe/gr } @{decode_json(<$f>)->{tests}})' \
        "$templates_dir/$template/template.json")"
      echo "listed: $listed; expected: $expected"
      [[ "$listed" == "$expected" ]]
    }
    check "$template: ctest has the template's tests" tests_listed
  fi

  clangd_clean() {
    local file
    while IFS= read -r file; do
      clangd_check "$file" || return 1
    done < <(find "$dir/src" "$dir/tests" -type f \( -name '*.c' -o -name '*.cpp' \))
  }
  check "$template: clangd finds no errors in its sources" clangd_clean
done

# ---------------------------------------------------------------------------------------- names

# A name with a dash: C identifiers and macros get underscores, and the projects still build.
dashed() {
  local template
  for template in "${template_list[@]}"; do
    PATH="$tools_path:$PATH" "$qnx_mac" new --no-editor "$template" temp-logger "$projects/dashed-$template" || return 1
    if grep -rq '@NAME_C@' "$templates_dir/$template/include"; then
      grep -rq 'TEMP_LOGGER_' "$projects/dashed-$template/include" || { echo "$template: no TEMP_LOGGER_"; return 1; }
    fi
    grep -rq 'temp_logger' "$projects/dashed-$template/src" || { echo "$template: no temp_logger"; return 1; }
    [[ "$have_cmake" == false ]] || (cd "$projects/dashed-$template" && "${clean_env[@]}" cmake --build --preset qnx) || return 1
  done
  grep -q '^#ifndef TEMP_LOGGER_H' "$projects/dashed-c/include/temp-logger/temp-logger.h"
}
check "a name with a dash: identifiers use _, and every template builds" dashed

bad_names() {
  local name out status
  for name in Temp 1abc "a b" "a.b" "x/y" "" "abcdefghijabcdefghijabcdefghijabc" test all int new main; do
    status=0
    out="$("$qnx_mac" new c "$name" "$projects/bad" 2>&1)" || status=$?
    echo "'$name': $status $out"
    [[ $status == 1 && "$out" == *"can't name a project"* && ! -e "$projects/bad" ]] || return 1
  done
  out="$("$qnx_mac" new c Temp "$projects/bad" 2>&1)"
  [[ "$out" == *"a lowercase letter first"* ]] || return 1
  out="$("$qnx_mac" new c int "$projects/bad" 2>&1)"
  [[ "$out" == *"keeps that name"* ]] || return 1
  # 32 characters are allowed.
  "$qnx_mac" new --no-configure --no-editor c abcdefghijabcdefghijabcdefghij_2 "$projects/longest"
}
check "bad names are refused with the rule, nothing written; 32 characters are allowed" bad_names

# Names that clash with the system: a system header's name builds (the project's header is in
# include/<name>/), and names that would break the build are refused before anything is written.
system_names() {
  local pair template name status out
  for pair in timer:time c:math timer:pthread resmgr:string msg:signal sensor:termios cpp:vector; do
    template="${pair%%:*}" name="${pair#*:}"
    has_template "$template" || continue
    PATH="$tools_path:$PATH" "$qnx_mac" new --no-editor "$template" "$name" "$projects/sys-$name" >/dev/null 2>&1 ||
      { echo "new $template $name failed"; return 1; }
    (cd "$projects/sys-$name" && "${clean_env[@]}" cmake --build --preset qnx) > "$work/sys-$name.log" 2>&1 ||
      { echo "$template $name doesn't build:"; tail -5 "$work/sys-$name.log"; return 1; }
  done
  for name in m errno stdout stderr assert preinstall curl zstd; do
    status=0
    out="$("$qnx_mac" new --no-configure --no-editor c "$name" "$projects/sys-$name" 2>&1)" || status=$?
    echo "'$name': $status $out"
    [[ $status == 1 && "$out" == *"can't name a project '$name'"* && ! -e "$projects/sys-$name" ]] || return 1
  done
  out="$("$qnx_mac" new --no-configure --no-editor c curl "$projects/sys-curl" 2>&1)"
  [[ "$out" == *"would hide the SDP's <curl/curl.h>"* ]]
}
check "names of system headers build; m, libc macros, preinstall and SDP libraries are refused" system_names

system_devices() {
  local pair template name status out
  for pair in resmgr:null resmgr:tty resmgr:ser3 sensor:random sensor:vcon4 sensor:zero; do
    template="${pair%%:*}" name="${pair#*:}"
    has_template "$template" || continue
    status=0
    out="$("$qnx_mac" new --no-configure --no-editor "$template" "$name" "$projects/dev-$name" 2>&1)" || status=$?
    echo "$template $name: $status $out"
    [[ $status == 1 && "$out" == *"would serve /dev/$name"* && ! -e "$projects/dev-$name" ]] || return 1
  done
  # Templates that serve no device take those names.
  "$qnx_mac" new --no-configure --no-editor c null "$projects/dev-null-c" >/dev/null 2>&1
}
check "a server template can't be named after a system device; other templates can" system_devices

bad_name_json() {
  local status=0
  "$qnx_mac" new --json c Bad "$projects/bad" > bad.json || status=$?
  cat bad.json
  [[ $status == 1 && "$(json bad.json ok)" == false && "$(json bad.json error)" == *"can't name a project 'Bad'"* ]]
}
check "a bad name under --json: ok false, the error, status 1" bad_name_json

# ------------------------------------------------------------------------------------- refusals

unknown_template() {
  local out status=0
  out="$("$qnx_mac" new nope probe "$projects/unknown" 2>&1)" || status=$?
  echo "$status $out"
  [[ $status == 1 && "$out" == *"unknown template: nope (the templates are $(printf '%s, ' "${template_list[@]}" | sed 's/, $//');"* &&
    ! -e "$projects/unknown" ]] || return 1
  status=0
  "$qnx_mac" new nope probe "$projects/unknown" --json > unknown.json || status=$?
  [[ $status == 1 && "$(json unknown.json ok)" == false && "$(json unknown.json error)" == "unknown template: nope"* ]]
}
check "an unknown template is refused, naming the templates" unknown_template

directory_in_the_way() {
  local out status=0
  mkdir -p "$projects/taken"
  echo mine > "$projects/taken/notes.txt"
  out="$("$qnx_mac" new c probe "$projects/taken" 2>&1)" || status=$?
  echo "$status $out"
  [[ $status == 1 && "$out" == *"taken exists and isn't empty"*"--force"* ]] || return 1
  [[ "$(ls -A "$projects/taken")" == notes.txt ]] || { echo "something was written"; return 1; }
  status=0
  : > "$projects/a-file"
  out="$("$qnx_mac" new c probe "$projects/a-file" 2>&1)" || status=$?
  echo "$status $out"
  [[ $status == 1 && "$out" == *"exists and isn't a directory"* ]] || return 1
  # An empty directory is fine.
  mkdir "$projects/empty"
  "$qnx_mac" new --no-configure --no-editor c probe "$projects/empty" && [[ -f "$projects/empty/CMakeLists.txt" ]]
}
check "a directory that isn't empty, or a file, is refused; an empty one is used" directory_in_the_way

forced() {
  local out
  mkdir -p "$projects/forced/src"
  echo "mine" > "$projects/forced/CMakeLists.txt"
  echo "mine too" > "$projects/forced/src/main.c"
  out="$("$qnx_mac" new --force --no-configure --no-editor c probe "$projects/forced" 2>&1)" || { echo "$out"; return 1; }
  echo "$out"
  [[ "$out" == *"kept your CMakeLists.txt"* && "$out" == *"kept your src/main.c"* ]] || return 1
  [[ "$(cat "$projects/forced/CMakeLists.txt")" == mine && "$(cat "$projects/forced/src/main.c")" == "mine too" ]] || return 1
  [[ -f "$projects/forced/src/probe.c" && -f "$projects/forced/tests/probe_test.c" ]] || return 1
  # Again: every file is kept, nothing is replaced.
  "$qnx_mac" new --json --force --no-configure --no-editor c probe "$projects/forced" > forced.json || return 1
  [[ -z "$(json forced.json files)" && "$(json forced.json kept)" == *"CMakeLists.txt"*"src/probe.c"* ]]
}
check "--force writes into a directory that exists, keeping every file there" forced

options() {
  local out status=0
  out="$("$qnx_mac" new --frobnicate c probe "$projects/opt" 2>&1)" || status=$?
  echo "$status $out"
  [[ $status == 1 && "$out" == *"unknown new option: --frobnicate"* ]] || return 1
  status=0
  out="$("$qnx_mac" new c 2>&1)" || status=$?
  echo "$status $out"
  [[ $status == 1 && "$out" == *"usage: qnx-mac new"* ]] || return 1
  status=0
  out="$("$qnx_mac" new --list c 2>&1)" || status=$?
  [[ $status == 1 && "$out" == *"--list takes no other arguments"* ]] || return 1
  status=0
  "$qnx_mac" new --json --frobnicate > opt.json 2>&1 || status=$?
  [[ $status == 1 && "$(json opt.json ok)" == false ]] || return 1
  [[ ! -e "$projects/opt" ]]
}
check "a bad option or a missing argument is refused" options

no_configure_no_editor() {
  "$qnx_mac" new --json --no-configure --no-editor c probe "$projects/bare" > bare.json || return 1
  cat bare.json
  [[ "$(json bare.json configured)" == false && "$(json bare.json configure_error)" == null &&
    "$(json bare.json editor.clangd)" == false && "$(json bare.json editor.vscode)" == false &&
    "$(json bare.json next)" == "cmake --preset qnx,cmake --build --preset qnx,qnx-mac vm start,ctest --preset qnx" &&
    ! -e "$projects/bare/build" && ! -e "$projects/bare/.clangd" && ! -e "$projects/bare/.vscode" ]]
}
check "--no-configure and --no-editor leave CMake and the editor files alone" no_configure_no_editor

zed() {
  "$qnx_mac" new --json --no-configure --zed c probe "$projects/zed" > zed.json || return 1
  [[ "$(json zed.json editor.zed)" == true ]] && grep -q 'ZED_WORKTREE_ROOT/build/probe"' "$projects/zed/.zed/debug.json"
}
check "--zed writes Zed's debug configuration for the program" zed

no_cmake() {
  local status=0
  env PATH=/usr/bin:/bin "$qnx_mac" new --json --no-editor c probe "$projects/no-cmake" > no-cmake.json 2>no-cmake.err || status=$?
  cat no-cmake.json
  [[ $status == 0 && "$(json no-cmake.json configured)" == false &&
    "$(json no-cmake.json configure_error)" == *"brew install cmake"* && -f "$projects/no-cmake/CMakeLists.txt" &&
    "$(json no-cmake.json next)" == "cmake --preset qnx,"* ]] || return 1
  status=0
  env PATH=/usr/bin:/bin "$qnx_mac" new --no-editor c probe "$projects/no-cmake-text" 2> no-cmake.err || status=$?
  cat no-cmake.err
  [[ $status == 0 ]] && grep -q 'warning: cmake isn.t installed' no-cmake.err
}
check "without cmake the project is written, with a warning and configured false" no_cmake

help_text() {
  local out
  out="$("$qnx_mac" new -h)" || return 1
  echo "$out"
  [[ "$out" == *"qnx-mac new [options] <template> <name>"* && "$out" == *"--no-configure"* &&
    "$out" == *"--force"* && "$out" == *"--json"* && "$out" == *"--list"* && "$out" != *"qnx-mac mcp"* ]]
}
check "new -h prints the command's options" help_text

editor_failure() {
  local status=0
  QNX_MAC_SYSROOT="$work/no-sysroot" "$qnx_mac" new --json --no-configure c probe "$projects/no-editor" > no-editor.json || status=$?
  cat no-editor.json
  [[ $status == 0 && "$(json no-editor.json editor.clangd)" == false &&
    "$(json no-editor.json editor_error)" == *"QNX target files not found"* && -f "$projects/no-editor/CMakeLists.txt" ]]
}
check "an editor step that fails is reported in editor_error, and the project is still written" editor_failure

write_failure() {
  local status=0 out
  mkdir "$projects/read-only"
  chmod 555 "$projects/read-only"
  out="$("$qnx_mac" new c probe "$projects/read-only/probe" 2>&1)" || status=$?
  chmod 755 "$projects/read-only"
  echo "$status $out"
  [[ $status == 126 && "$out" == *"couldn't create"*"read-only/probe"* ]]
}
check "a directory that can't be written gives 126" write_failure

# A failure part-way leaves nothing behind: a new directory appears whole or not at all, and what
# new wrote into an existing one is removed again. The failures are made in a copy of the templates.
broken_checkout="$work/broken-checkout"
mkdir -p "$broken_checkout/share/qnx-mac"
cp -R "$templates_dir" "$broken_checkout/share/qnx-mac/templates"
new_from_copy() {
  perl "$root/libexec/qnx-mac/new-project.pl" "$broken_checkout" --no-configure --no-editor "$@"
}
leftovers() {
  find "$projects" -maxdepth 1 -name '.*qnx-mac-new*' | grep . && return 0
  return 1
}
half_written() {
  local status=0 out
  chmod 000 "$broken_checkout/share/qnx-mac/templates/c/src/main.c"
  out="$(new_from_copy c probe "$projects/half" 2>&1)" || status=$?
  chmod 644 "$broken_checkout/share/qnx-mac/templates/c/src/main.c"
  echo "unreadable template: $status $out"
  [[ $status == 126 && "$out" == *"main.c"* && ! -e "$projects/half" ]] && ! leftovers || return 1
  # A failure while writing: common/ given a file "src", which the template's src/ then can't use.
  : > "$broken_checkout/share/qnx-mac/templates/common/src"
  status=0
  out="$(new_from_copy c probe "$projects/half" 2>&1)" || status=$?
  echo "new directory: $status $out"
  [[ $status == 126 && "$out" == *"isn't a directory"* && ! -e "$projects/half" ]] && ! leftovers || return 1
  mkdir "$projects/half-empty"
  status=0
  out="$(new_from_copy c probe "$projects/half-empty" 2>&1)" || status=$?
  rm "$broken_checkout/share/qnx-mac/templates/common/src"
  echo "empty directory: $status $out"
  [[ $status == 126 && "$out" == *"removed the files it had written: "*CMakeLists.txt* &&
    -z "$(ls -A "$projects/half-empty")" ]] || return 1
  # Again, with nothing in the way: it works.
  new_from_copy c probe "$projects/half" >/dev/null 2>&1 && [[ -f "$projects/half/src/main.c" ]]
}
check "a failure part-way leaves no half project, and new works again afterwards" half_written

force_failure() {
  local status=0 out
  mkdir -p "$projects/forced-fail"
  echo mine > "$projects/forced-fail/src"
  out="$("$qnx_mac" new --force --no-configure --no-editor c probe "$projects/forced-fail" 2>&1)" || status=$?
  echo "$status $out"
  [[ $status == 126 && "$out" == *"src isn't a directory"* && "$out" == *"removed the files it had written: "*".gitignore"* ]] &&
    [[ "$(ls -A "$projects/forced-fail")" == src && "$(cat "$projects/forced-fail/src")" == mine ]]
}
check "--force: a failure names and removes what new wrote, and keeps the user's files" force_failure

parents_made() {
  local status=0
  "$qnx_mac" new --no-configure --no-editor c probe "$projects/deep/er/probe" || return 1
  [[ -f "$projects/deep/er/probe/CMakeLists.txt" ]] || return 1
  # On a failure, the parents new made go too.
  : > "$broken_checkout/share/qnx-mac/templates/common/src"
  new_from_copy c probe "$projects/gone/away/probe" >/dev/null 2>&1 || status=$?
  rm "$broken_checkout/share/qnx-mac/templates/common/src"
  [[ $status == 126 && ! -e "$projects/gone" ]] && ! leftovers
}
check "a directory whose parents don't exist is made with them, and they go if new fails" parents_made

json_escaping() {
  local dir="$projects/quote\" tab	and \\ newline
end"
  "$qnx_mac" new --json --no-configure --no-editor c probe "$dir" > escaped.json || return 1
  cat escaped.json
  [[ "$(json escaped.json directory)" == "$dir" && "$(wc -l < escaped.json)" -eq 1 ]]
}
check "--json stays valid JSON for a directory with a quote, a tab and a newline" json_escaping

text_output() {
  local out
  # The target files' .clangd is written again, and new says so: it is outside the project.
  rm -f "$sysroot/.clangd"
  out="$(cd "$projects" && PATH="$tools_path:$PATH" "$qnx_mac" new c text-probe 2>&1)" || { echo "$out"; return 1; }
  echo "$out"
  grep -qx "qnx-mac: wrote text-probe/ from the c template (version 1): $(expected_files c | wc -l | tr -d ' ') files" <<< "$out" &&
    grep -qx "qnx-mac: configured text-probe/build with cmake --preset qnx" <<< "$out" &&
    grep -qx "qnx-mac: wrote .clangd and .vscode/ for clangd and VS Code" <<< "$out" &&
    grep -qF "qnx-mac: wrote $sysroot/.clangd, so that the SDP's headers open with QNX's flags" <<< "$out" &&
    ! grep -qF "qnx-mac: wrote $projects/text-probe/" <<< "$out" &&
    grep -qx 'qnx-mac: next: cd text-probe && cmake --build --preset qnx && qnx-mac vm start && ctest --preset qnx' <<< "$out" &&
    [[ -d "$projects/text-probe/src" ]]
}
[[ "$have_cmake" == false ]] || check "the default directory is ./<name>, and the output says what to do next" text_output

editor_program() {
  local out status=0
  out="$("$qnx_mac" editor --print --vscode --zed --program build/x "$projects/bare")" || return 1
  grep -q '"default": "build/x"' <<< "$out" && grep -q 'ZED_WORKTREE_ROOT/build/x"' <<< "$out" || return 1
  out="$("$qnx_mac" editor --print --vscode "$projects/bare")"
  grep -q '"default": "a.out"' <<< "$out" || return 1
  out="$("$qnx_mac" editor --program /abs/x "$projects/bare" 2>&1)" || status=$?
  [[ $status == 1 && "$out" == *"relative to the project"* ]]
}
check "qnx-mac editor --program names the program in the debug configurations" editor_program

# ------------------------------------------------------------------- finding the toolchain file

if [[ "$have_cmake" == true ]]; then
  # A fresh copy of a generated project, without its build directory.
  copy_project() {
    rm -rf "$work/lookup"
    cp -R "$projects/c dir" "$work/lookup"
    rm -rf "$work/lookup/build"
  }

  from_local_file() {
    copy_project
    (cd "$work/lookup" && "${clean_env[@]}" cmake --preset qnx) &&
      grep -qx "QNX_MAC_COMMAND:FILEPATH=$root/bin/qnx-mac" "$work/lookup/build/CMakeCache.txt"
  }
  check "cmake/qnx-mac.cmake: the toolchain file qnx-mac new recorded" from_local_file

  not_found() {
    local out
    copy_project
    rm "$work/lookup/cmake/qnx-mac.local.cmake"
    out="$(cd "$work/lookup" && "${clean_env[@]}" cmake --preset qnx 2>&1)" && { echo "$out"; return 1; }
    echo "$out"
    grep -q "qnx-mac's toolchain file wasn't found" <<< "$out"
  }
  check "cmake/qnx-mac.cmake: no toolchain file found is an error that says what to do" not_found

  from_path() {
    copy_project
    rm "$work/lookup/cmake/qnx-mac.local.cmake"
    mkdir -p "$work/path-bin"
    ln -sf "$root/bin/qnx-mac" "$work/path-bin/qnx-mac"
    (cd "$work/lookup" && "${clean_env[@]}" PATH="$work/path-bin:$tools_path" cmake --preset qnx) &&
      grep -qx "QNX_MAC_COMMAND:FILEPATH=$root/bin/qnx-mac" "$work/lookup/build/CMakeCache.txt"
  }
  check "cmake/qnx-mac.cmake: qnx-mac on PATH, through a symbolic link" from_path

  from_environment() {
    local out
    copy_project
    printf 'set(_qnx_mac_toolchain "/nowhere/qnx-mac.toolchain.cmake")\n' > "$work/lookup/cmake/qnx-mac.local.cmake"
    out="$(cd "$work/lookup" && "${clean_env[@]}" cmake --preset qnx 2>&1)" && { echo "$out"; return 1; }
    # CMake wraps its messages: compare them as one line.
    out="$(tr '\n' ' ' <<< "$out" | tr -s ' ')"
    [[ "$out" == *"cmake/qnx-mac.local.cmake names qnx-mac's toolchain file /nowhere/qnx-mac.toolchain.cmake, which doesn't exist"* ]] ||
      { echo "$out"; return 1; }
    # A QNX_MAC_CMAKE_TOOLCHAIN that names nothing is blamed, not the local file.
    rm -rf "$work/lookup/build"
    out="$(cd "$work/lookup" && "${clean_env[@]}" QNX_MAC_CMAKE_TOOLCHAIN=/nowhere/env.cmake cmake --preset qnx 2>&1)" &&
      { echo "$out"; return 1; }
    out="$(tr '\n' ' ' <<< "$out" | tr -s ' ')"
    [[ "$out" == *"QNX_MAC_CMAKE_TOOLCHAIN names /nowhere/env.cmake, which doesn't exist"* && "$out" != *"delete"* ]] ||
      { echo "$out"; return 1; }
    rm -rf "$work/lookup/build"
    (cd "$work/lookup" && "${clean_env[@]}" QNX_MAC_CMAKE_TOOLCHAIN="$root/share/qnx-mac/qnx-mac.toolchain.cmake" cmake --preset qnx)
  }
  check "cmake/qnx-mac.cmake: QNX_MAC_CMAKE_TOOLCHAIN comes first; a moved one is an error" from_environment
else
  echo "skip the CMake checks: cmake isn't installed (brew install cmake)"
fi

# ------------------------------------------------------------------------------------- on QNX

# mutate <file> <perl substitution>: breaks a generated file in one place; fails if nothing changed.
mutate() {
  perl -0pi -e "$2 or die qq(the mutation didn't apply to $1\\n)" "$1"
}

if [[ "$run_on_qnx" == true && "$have_cmake" == true ]]; then
  for template in "${template_list[@]}"; do
    dir="$projects/$template dir"
    on_qnx() {
      # qnx-mac run needs the Mac's PATH: docker and QEMU, when no persistent VM is running.
      (cd "$dir" && ctest --preset qnx --output-on-failure)
    }
    check "$template: ctest passes on QNX" on_qnx
  done

  # Each template's test must fail when what it tests is broken: one mutation each.
  broken() {
    local template="$1" file="$2" change="$3" test="$4" copy="$work/broken-$1"
    rm -rf "$copy"
    cp -R "$projects/$template dir" "$copy"
    rm -rf "$copy/build"
    mutate "$copy/$file" "$change" || return 1
    (cd "$copy" && "${clean_env[@]}" cmake --preset qnx >/dev/null && "${clean_env[@]}" cmake --build --preset qnx >/dev/null) || return 1
    if (cd "$copy" && ctest --preset qnx -R "^$test\$" --output-on-failure); then
      echo "the test passed with $file broken"
      return 1
    fi
  }
  # A crash in a test keeps its core in the test's own store.
  crash_core() {
    local copy="$work/crash"
    rm -rf "$copy"
    cp -R "$projects/c dir" "$copy"
    rm -rf "$copy/build"
    mutate "$copy/tests/probe_test.c" 's/int main\(void\) \{/int main(void) {\n    *(volatile int *)0 = 0;/' || return 1
    (cd "$copy" && "${clean_env[@]}" cmake --preset qnx >/dev/null && "${clean_env[@]}" cmake --build --preset qnx >/dev/null) || return 1
    if (cd "$copy" && ctest --preset qnx -R '^probe_test$' --output-on-failure); then
      echo "the crashing test passed"
      return 1
    fi
    local kept
    kept="$(find "$work/cores" -name core -type f 2>/dev/null | head -1)"
    echo "core kept: ${kept:-none} (QNX_MAC_CORE_STORE=${QNX_MAC_CORE_STORE:-unset})"
    [[ -n "$kept" ]]
  }
  has_template c && check "a crashing test's core goes to the test's own store" crash_core

  # mutation <template> <file> <perl substitution> <test> <what>: if the checkout has the template.
  mutation() {
    has_template "$1" || return 0
    check "$1: its test fails when $5" broken "$1" "$2" "$3" "$4"
  }
  mutation resmgr src/probe.c 's/return ENOTTY;/return EOK;/' probe_test "an unknown devctl gives EOK"
  mutation msg src/probe.c 's/disconnects\+\+;//' probe_test "the server doesn't count a disconnect"
  mutation timer src/ticker.c 's/spec.it_interval = spec.it_value;/spec.it_interval = spec.it_value; spec.it_interval.tv_nsec *= 4;/' \
    probe_test "the timer's interval is four times too long"
  mutation sensor src/probe.c 's/if \(n > 0 && line\[n - 1\] == .\\r.\) n--;//' probe_test "a \\r is kept at the end of a reading"
  mutation resmgr src/probe.c 's/if \(n > sizeof data\) return EFBIG;/if (n >= sizeof data) return EFBIG;/' probe_test \
    "a write of exactly the capacity is refused"
  mutation resmgr src/probe.c 's/        memset\(&stats, 0, sizeof stats\);\n//' probe_test "RESET leaves the counters"
  mutation timer src/ticker.c 's/    timer_settime\(ticker->timer, 0, &off, NULL\);\n//' probe_test "the timer is never disarmed"
  mutation sensor src/probe.c 's/ocb->base.offset \+= n;/ocb->base.offset = ocb->length;/' probe_test \
    "a short read loses the rest of the reading"
  mutation c src/probe.c 's/\(double\)\(s->count - 1\)/(double)s->count/' probe_summary "the standard deviation divides by n"
  mutation cpp src/probe.cpp 's/static_cast<double>\(count_ - 1\)/static_cast<double>(count_)/' probe_test \
    "the standard deviation divides by n"
fi

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "new: FAILED ${#failed[@]} of $((passed + ${#failed[@]})):"
  printf '  %s\n' "${failed[@]}"
  exit 1
fi
echo "new: PASS ($passed checks)"
