#!/bin/bash
# Check that `qnx-mac editor` makes clangd read QNX sources as qnx-clang and qnx-clang++ compile
# them: clangd --check must find no errors in tests/gonogo.c, tests/gonogo.cpp,
# examples/hello/hello.cpp, the programs in tests/editor and a file of every C++ extension, see the
# same macros as the drivers, and work with a CMake compile_commands.json, in paths with a ' in them.
# It also checks what qnx-mac editor writes and refuses to write, its note on Apple's clangd, and the
# VS Code settings that --vscode writes. Runs on the Mac only, without QEMU: it needs Homebrew's
# clangd and the target files from `qnx-mac setup`. Exits 0 when every check passes.
set -euo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT

# The physical path: qnx-mac names its own files with readlink -f, so a checkout reached through a
# symlink must compare as the same directory.
root="$(cd "$(dirname "$0")/.." && pwd -P)"
# shellcheck source=../libexec/qnx-mac/config.sh
source "$root/libexec/qnx-mac/config.sh"
clangd="$QNX_MAC_LLVM/bin/clangd"
[[ -x "$clangd" ]] || { echo "editor: clangd not found at $clangd: brew install llvm"; exit 1; }
[[ -d "$QNX_MAC_SYSROOT/target/qnx/usr/include" ]] ||
  { echo "editor: no QNX target files in $QNX_MAC_SYSROOT: run qnx-mac setup"; exit 1; }

# clangd reads .clangd files from a file's real path, after following symbolic links.
work="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$work"' EXIT

# qnx-mac editor writes a .clangd at the root of the target files. To leave ~/.qnx-mac alone, the
# test uses target files of its own: a copy of the headers, which clangd must find under the copy's
# real path, and links to the libraries. Its name, like the project's, has a ' in it, which the
# .clangd must quote for YAML.
sysroot="$work/qnx's sysroot"
mkdir -p "$sysroot/target/qnx/usr"
cp -R "$QNX_MAC_SYSROOT/target/qnx/usr/include" "$sysroot/target/qnx/usr/"
ln -s "$QNX_MAC_SYSROOT/target/qnx/aarch64le" "$sysroot/target/qnx/aarch64le"
ln -s "$QNX_MAC_SYSROOT/gcc" "$sysroot/gcc"
export QNX_MAC_SYSROOT="$sysroot"
include="$sysroot/target/qnx/usr/include"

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
    sed 's/^/     /' "$work/log" | tail -25
  fi
}

# clangd_check <file>: clangd --check finds no errors in the file, compiling it for QNX. The log is
# kept in <file>.clangd.log. --check-locations=false skips the per-token checks of hover and
# refactorings, which say nothing about the compile flags and are slow.
clangd_check() {
  local status=0
  (cd "$(dirname "$1")" && "$clangd" --check="$1" --check-locations=false) > "$1.clangd.log" 2>&1 || status=$?
  grep '^E\[' "$1.clangd.log" || true
  [[ $status == 0 ]] || { echo "clangd --check exited $status"; return 1; }
  grep -q -- '-triple aarch64-unknown-none-elf' "$1.clangd.log" || { echo "not compiled for aarch64-unknown-none-elf"; return 1; }
}

# The project: the repository's QNX programs, the editor test programs and a C++ header.
project="$work/qnx's project"
mkdir -p "$project"
cp "$root/tests/gonogo.c" "$root/tests/gonogo.cpp" "$root/examples/hello/hello.cpp" \
  "$root/tests/editor/"*.c "$root/tests/editor/"*.cpp "$project/"
cat > "$project/channel.h" <<'EOF'
// A C++ header: it is valid only when clangd reads .h files as C++.
#pragma once
#include <sys/neutrino.h>
namespace qnx_mac {
inline int side_channel() { return _NTO_SIDE_CHANNEL; }
}
EOF

# Without the configuration, clangd uses the Mac's target and headers: this is what the test is for.
no_config() {
  mkdir -p bare && cp "$root/tests/gonogo.c" bare/ &&
    ! clangd_check "$work/bare/gonogo.c" > /dev/null &&
    grep -q "'sys/neutrino.h' file not found" bare/gonogo.c.clangd.log &&
    grep -q -- '-triple arm64-apple-macosx' bare/gonogo.c.clangd.log
}
check "without .clangd, clangd reports QNX headers missing" no_config

write_config() {
  local quoted
  "$root/bin/qnx-mac" editor "$project" || return 1
  [[ -f "$project/.clangd" && -f "$sysroot/.clangd" ]] || { echo "no .clangd written"; return 1; }
  grep -q "'-D__QNX__=800'" "$project/.clangd" || { echo "no QNX macro"; return 1; }
  grep -q '^    - .-xc++-header.$' "$project/.clangd" || { echo ".h files aren't C++"; return 1; }
  # The paths, which have a ' in them, are quoted for YAML: 'qnx''s sysroot'.
  quoted="'$(printf '%s' "$include" | sed "s/'/''/g")'"
  if ! grep -qF -- "    - $quoted" "$project/.clangd" || ! grep -qF -- "    - $quoted" "$sysroot/.clangd"; then
    echo "no flag $quoted"
    return 1
  fi
  # No flag names an LLVM path, so that any clangd uses its own builtin headers.
  if grep -E '/opt/homebrew|Cellar|lib/clang' "$project/.clangd" "$sysroot/.clangd"; then
    echo "a .clangd names an LLVM path"
    return 1
  fi
}
check "qnx-mac editor writes .clangd, with .h files as C++ in a C++ project" write_config

# clangd skips function bodies in headers, so it wouldn't report the assembly in the SDP's
# <aarch64/atomic.h>: this checks that the editor is given qnx-mac's own copy of it, as a build is.
atomic_override_flag() {
  grep -q "share/qnx-mac/include" "$project/.clangd"
}
check ".clangd names the directory with qnx-mac's <aarch64/atomic.h>" atomic_override_flag

for file in gonogo.c gonogo.cpp hello.cpp resmgr.c pulse.c abi.c abi.cpp atomic.c channel.h; do
  check "clangd: $file" clangd_check "$project/$file"
done

# The macros clangd sees are exactly the driver's: run clangd's command with -E -dM in place of
# -fsyntax-only, and compare all the macros, predefined and from the headers, with the driver's.
# clangd logs the command with an argument that has a space in double quotes, as a shell would.
same_macros() {
  local file="$1" driver="$2" args=() arg
  while IFS= read -r -d '' arg; do
    args+=("$arg")
  done < <(perl -MText::ParseWords -ne 'if (/(?:fallback command|command from CDB) is: \[[^]]*\] (.*)$/) {
      my @a = shellwords($1); shift @a; for (@a) { last if $_ eq "--"; print "$_\0" } exit }' "$file.clangd.log")
  [[ ${#args[@]} -gt 0 ]] || { echo "no compile command in $file.clangd.log"; return 1; }
  "$QNX_MAC_LLVM/bin/clang" "${args[@]}" -E -dM -- "$file" | LC_ALL=C sort > "$file.clangd.macros"
  "$root/bin/$driver" -E -dM "$file" | LC_ALL=C sort > "$file.driver.macros"
  [[ "$(wc -l < "$file.driver.macros")" -gt 1000 ]] || { echo "too few macros"; return 1; }
  diff "$file.driver.macros" "$file.clangd.macros"
}
check "clangd's macros are qnx-clang's (abi.c)" same_macros "$project/abi.c" qnx-clang
check "clangd's macros are qnx-clang++'s (abi.cpp)" same_macros "$project/abi.cpp" qnx-clang++

# Go to definition opens the SDP's headers, which the target files' .clangd covers.
for header in sys/neutrino.h sys/iofunc.h sys/dispatch.h stdio.h c++/v1/vector; do
  check "clangd: SDP header $header" clangd_check "$include/$header"
done

# Every C++ source and header extension gets qnx-clang++'s flags, headers as C++ headers. The code
# is valid only in C++, for QNX. A project whose only C++ file has one of them reads .h as C++.
cxx_sources=(cc cp cpp cxx c++ cppm)
cxx_headers=(hh hpp hxx h++ ipp tpp txx inl)
mkdir -p "$work/extensions"
for ext in "${cxx_sources[@]}"; do
  printf '#include <cstddef>\n#include <sys/neutrino.h>\nstd::size_t side_%s() { return std::size_t{_NTO_SIDE_CHANNEL}; }\n' \
    "${#ext}" > "$work/extensions/source.$ext"
done
for ext in "${cxx_headers[@]}"; do
  printf '#pragma once\n#include <cstddef>\n#include <sys/neutrino.h>\nnamespace qnx_mac { template <class T> inline T side() { return T(std::size_t{_NTO_SIDE_CHANNEL}); } }\n' \
    > "$work/extensions/header.$ext"
done
check "qnx-mac editor writes .clangd for every C++ extension" \
  "$root/bin/qnx-mac" editor "$work/extensions"
for ext in "${cxx_sources[@]}"; do
  check "clangd: C++ source .$ext" clangd_check "$work/extensions/source.$ext"
done
cxx_header_check() {
  clangd_check "$1" && grep -q -- '-x c++-header' "$1.clangd.log"
}
for ext in "${cxx_headers[@]}"; do
  check "clangd: C++ header .$ext" cxx_header_check "$work/extensions/header.$ext"
done
counts_as_cxx() {
  rm -rf "count-$2" && mkdir "count-$2" && cp "extensions/$1.$2" "count-$2/" &&
    "$root/bin/qnx-mac" editor "count-$2" 2> "count-$2.log" &&
    grep -q '\.h files are C++ (the project has C++ files)' "count-$2.log"
}
counts_every_extension() {
  local ext status=0
  for ext in "${cxx_sources[@]}"; do
    counts_as_cxx source "$ext" || { echo "a .$ext file doesn't make a C++ project"; status=1; }
  done
  for ext in "${cxx_headers[@]}"; do
    counts_as_cxx header "$ext" || { echo "a .$ext file doesn't make a C++ project"; status=1; }
  done
  return $status
}
check "a file with any C++ extension makes .h files C++" counts_every_extension

# A C project: .h files are C, so a header that is valid only in C has no errors.
c_project() {
  mkdir -p cproject &&
    cp "$root/tests/editor/pulse.c" cproject/ &&
    cat > cproject/buffer.h <<'EOF' &&
// A C header: converting void * to char * without a cast isn't valid C++.
#pragma once
#include <stdlib.h>
#include <sys/neutrino.h>
static inline char *buffer_new(size_t size) { char *buffer = malloc(size); return buffer; }
EOF
    "$root/bin/qnx-mac" editor cproject 2> cproject.log &&
    grep -q '\.h files are C (the project has no C++ files)' cproject.log &&
    clangd_check "$work/cproject/buffer.h" && clangd_check "$work/cproject/pulse.c"
}
check "C project: .h files are C" c_project

headers_option() {
  "$root/bin/qnx-mac" editor --force --headers c++ cproject &&
    ! clangd_check "$work/cproject/buffer.h" > /dev/null &&
    "$root/bin/qnx-mac" editor --force --headers c cproject && clangd_check "$work/cproject/buffer.h" &&
    "$root/bin/qnx-mac" editor --force --headers=c++ cproject &&
    ! clangd_check "$work/cproject/buffer.h" > /dev/null &&
    "$root/bin/qnx-mac" editor --force --headers=c cproject && clangd_check "$work/cproject/buffer.h"
}
check "--headers c++, --headers=c++ and --headers c choose the header language" headers_option

# Never overwrite someone's .clangd without --force; --print writes nothing in the project.
refuses() {
  local before
  before="$(cat "$project/.clangd")"
  ! "$root/bin/qnx-mac" editor "$project" 2> refused.log &&
    grep -q 'already exists' refused.log && grep -q -- '--force' refused.log &&
    [[ "$(cat "$project/.clangd")" == "$before" ]]
}
check "an existing .clangd is left alone without --force" refuses
force_option() {
  echo "CompileFlags: {Add: [-DMINE]}" > "$project/.clangd" &&
    "$root/bin/qnx-mac" editor --force "$project" && grep -q "'-D__QNX__=800'" "$project/.clangd"
}
check "--force replaces it" force_option
# --print writes nothing: neither the project's .clangd nor the target files'.
print_option() {
  local saved status=0
  saved="$(cat "$sysroot/.clangd")"
  rm "$sysroot/.clangd"
  mkdir -p printed && "$root/bin/qnx-mac" editor --print printed > printed.yaml 2> printed.log ||
    status=$?
  [[ ! -e "$sysroot/.clangd" ]] || { echo "--print wrote $sysroot/.clangd"; status=1; }
  printf '%s\n' "$saved" > "$sysroot/.clangd"
  [[ $status == 0 && ! -e printed/.clangd ]] && grep -q "'-D__QNX__=800'" printed.yaml
}
check "--print prints the configuration and writes no file" print_option
# A refused run writes nothing either.
refused_writes_nothing() {
  local saved status=0
  saved="$(cat "$sysroot/.clangd")"
  rm "$sysroot/.clangd"
  ! "$root/bin/qnx-mac" editor "$project" 2> /dev/null || status=1
  [[ ! -e "$sysroot/.clangd" ]] || { echo "a refused run wrote $sysroot/.clangd"; status=1; }
  printf '%s\n' "$saved" > "$sysroot/.clangd"
  return $status
}
check "a refused run doesn't write the target files' .clangd" refused_writes_nothing
# The target files' .clangd is best effort: if it can't be written, the project's is, with a warning.
read_only_sysroot() {
  local saved status=0
  saved="$(cat "$sysroot/.clangd")"
  rm "$sysroot/.clangd"
  mkdir -p readonly && chmod a-w "$sysroot"
  "$root/bin/qnx-mac" editor readonly 2> readonly.log || status=$?
  chmod u+w "$sysroot"
  printf '%s\n' "$saved" > "$sysroot/.clangd"
  cat readonly.log
  [[ $status == 0 && -f readonly/.clangd ]] && grep -q "warning: couldn't write $sysroot/.clangd" readonly.log
}
check "a read-only sysroot still gets the project's .clangd, with a warning" read_only_sysroot
# A .clangd that is a symbolic link or a directory is refused, even with --force: writing through
# a link would change a file outside the project.
not_a_file() {
  local kind="$1" option
  rm -rf "linked-$kind" shared && mkdir -p "linked-$kind" shared
  case "$kind" in
    dangling) ln -s ../shared/clangd.yaml "linked-$kind/.clangd" ;;
    link) echo "CompileFlags: {Add: [-DSHARED]}" > shared/clangd.yaml &&
      ln -s ../shared/clangd.yaml "linked-$kind/.clangd" ;;
    directory) mkdir "linked-$kind/.clangd" ;;
  esac
  for option in "" --force; do
    ! "$root/bin/qnx-mac" editor ${option:+"$option"} "linked-$kind" 2> not-a-file.log || return 1
    cat not-a-file.log
    grep -q '^qnx-mac: .*so it was left as it is' not-a-file.log || return 1
  done
  case "$kind" in
    dangling) [[ -L "linked-$kind/.clangd" && ! -e shared/clangd.yaml ]] ;;
    link) [[ -L "linked-$kind/.clangd" && "$(cat shared/clangd.yaml)" == "CompileFlags: {Add: [-DSHARED]}" ]] ;;
    directory) [[ -d "linked-$kind/.clangd" ]] ;;
  esac
}
check "a .clangd symbolic link is refused, with or without --force" not_a_file link
check "a dangling .clangd symbolic link is refused" not_a_file dangling
check "a .clangd directory is refused" not_a_file directory
# Failing to write gives qnx-mac's message, not a bash error.
unwritable_project() {
  local status=0
  mkdir -p unwritable && chmod a-w unwritable
  "$root/bin/qnx-mac" editor unwritable 2> unwritable.log || status=$?
  chmod u+w unwritable
  cat unwritable.log
  [[ $status == 1 ]] && grep -q "^qnx-mac: couldn't write unwritable/.clangd: Permission denied$" unwritable.log
}
check "an unwritable project gives a clear error" unwritable_project
foreign_sysroot_file() {
  local saved
  saved="$(cat "$sysroot/.clangd")"
  echo "CompileFlags: {Add: [-DMINE]}" > "$sysroot/.clangd"
  "$root/bin/qnx-mac" editor --force "$project" 2> foreign.log
  local now
  now="$(cat "$sysroot/.clangd")"
  printf '%s\n' "$saved" > "$sysroot/.clangd"
  [[ "$now" == "CompileFlags: {Add: [-DMINE]}" ]] && grep -q "didn't write it" foreign.log
}
check "a .clangd in the target files that qnx-mac didn't write is left alone" foreign_sysroot_file

# A symbolic link on the target files' path would have the .clangd written in the folder it leads
# to, which may be another home's: on 2026-11-15 a scratch home whose qnx800 was a link to the
# person's ~/.qnx-mac/qnx800 rewrote the person's .clangd with a scratch checkout's paths. Each case
# uses fake homes under $work: a qnx800 folder whose target and gcc are links to this test's target
# files (which no write goes through), and never a link to ~/.qnx-mac.
homes="$work/homes"
# Usage: fake_target_files <folder>: target files in that folder, with a .clangd of qnx-mac's own
# that names the folder, as another home's would be.
fake_target_files() {
  mkdir -p "$1" && ln -s "$sysroot/target" "$1/target" && ln -s "$sysroot/gcc" "$1/gcc" &&
    printf '%s\n# the target files in %s\n' "# Written by qnx-mac editor for clangd" "$1" > "$1/.clangd"
}
# Usage: linked_sysroot <case>: qnx-mac editor with a home or sysroot of that layout leaves the
# folder that the link leads to as it was, says why, and still writes the project's .clangd.
linked_sysroot() {
  local layout="$1" real before listing status=0 run=(env -u QNX_MAC_SYSROOT)
  rm -rf "$homes" && mkdir -p "$homes/project-$layout"
  case "$layout" in
    scratch-home)  # 2026-11-15: a scratch home whose qnx800 is a link to another home's
      real="$homes/person/.qnx-mac/qnx800"
      fake_target_files "$real" && mkdir -p "$homes/scratch" && ln -s "$real" "$homes/scratch/qnx800"
      run+=("QNX_MAC_HOME=$homes/scratch") ;;
    sysroot-link)  # QNX_MAC_SYSROOT is itself a link
      real="$homes/disk/qnx800"
      fake_target_files "$real" && ln -s "$real" "$homes/sysroot"
      run=(env "QNX_MAC_SYSROOT=$homes/sysroot") ;;
    parent-link)  # a link part-way up: the home is a link to another home
      real="$homes/person/.qnx-mac/qnx800"
      fake_target_files "$real" && ln -s "$homes/person/.qnx-mac" "$homes/scratch"
      run+=("QNX_MAC_HOME=$homes/scratch") ;;
    fake-home)  # ~/.qnx-mac/qnx800 is a link, but ~ is a scratch HOME, not the person's
      real="$homes/person/.qnx-mac/qnx800"
      fake_target_files "$real" && mkdir -p "$homes/scratch/.qnx-mac" &&
        ln -s "$real" "$homes/scratch/.qnx-mac/qnx800"
      run+=(-u QNX_MAC_HOME "HOME=$homes/scratch") ;;
  esac
  before="$(cat "$real/.clangd")" listing="$(ls -A "$real")"
  "${run[@]}" "$root/bin/qnx-mac" editor "$homes/project-$layout" 2> linked.log || status=$?
  cat linked.log
  [[ $status == 0 ]] || { echo "qnx-mac editor exited $status"; return 1; }
  [[ "$(cat "$real/.clangd")" == "$before" ]] || { echo "$real/.clangd was rewritten"; return 1; }
  [[ "$(ls -A "$real")" == "$listing" ]] || { echo "files were added to $real"; return 1; }
  grep -q "^qnx-mac: warning: left the target files' .clangd as it is: .* is a symbolic link, so .* would be written in $real," linked.log &&
    grep -q "QNX_MAC_SYSROOT=$real\. A home for tests" linked.log &&
    [[ -f "$homes/project-$layout/.clangd" ]]
}
check "target files reached through a scratch home's qnx800 link are left alone" linked_sysroot scratch-home
check "target files whose QNX_MAC_SYSROOT is a link are left alone" linked_sysroot sysroot-link
check "target files below a link part-way up the path are left alone" linked_sysroot parent-link
check "a qnx800 link in a scratch HOME's .qnx-mac is left alone" linked_sysroot fake-home
# Ordinary target files still get their .clangd, also through macOS's own /var link (root's), as a
# home made from $TMPDIR is reached.
plain_sysroot() {
  local plain="$homes/plain" status=0
  rm -rf "$homes" && mkdir -p "$homes/project-plain" && fake_target_files "$plain/qnx800" || return 1
  [[ "$plain" != /private/* || "$(cd "${plain#/private}" 2>/dev/null && pwd -P)" != "$plain" ]] || plain="${plain#/private}"
  env -u QNX_MAC_SYSROOT "QNX_MAC_HOME=$plain" "$root/bin/qnx-mac" editor "$homes/project-plain" 2> plain.log || status=$?
  cat plain.log
  [[ $status == 0 ]] && grep -q "^qnx-mac: wrote $plain/qnx800/.clangd, so that" plain.log &&
    grep -qF -- "$plain/qnx800/target/qnx/usr/include'" "$homes/plain/qnx800/.clangd"
}
check "ordinary target files, also under /var, still get their .clangd" plain_sysroot
# The person's own ~/.qnx-mac/qnx800 may be a link of theirs (target files on another disk): the
# .clangd is written where it leads. own_sysroot, the user database's ~, is replaced here, so that
# the test needn't touch the person's home.
own_linked_sysroot() {
  rm -rf "$homes" && mkdir -p "$homes/mine/.qnx-mac" && fake_target_files "$homes/disk/qnx800" &&
    rm "$homes/disk/qnx800/.clangd" && ln -s "$homes/disk/qnx800" "$homes/mine/.qnx-mac/qnx800" || return 1
  QNX_MAC_SYSROOT="$homes/mine/.qnx-mac/qnx800" /bin/bash -c 'own="$2" && source "$1" && own_sysroot() { printf "%s" "$own"; } &&
    write_sysroot_clangd' _ "$root/bin/qnx-mac" "$homes/mine/.qnx-mac/qnx800" 2> own.log
  cat own.log
  grep -q "^qnx-mac: wrote $homes/mine/.qnx-mac/qnx800/.clangd, so that" own.log &&
    [[ -f "$homes/disk/qnx800/.clangd" && ! -L "$homes/mine/.qnx-mac/qnx800/.clangd" ]] || return 1
  # The same link with a link above it is refused: only the folder itself may be one.
  ln -s "$homes/mine" "$homes/mine-link" && rm "$homes/disk/qnx800/.clangd"
  QNX_MAC_SYSROOT="$homes/mine-link/.qnx-mac/qnx800" /bin/bash -c 'own="$2" && source "$1" && own_sysroot() { printf "%s" "$own"; } &&
    write_sysroot_clangd' _ "$root/bin/qnx-mac" "$homes/mine-link/.qnx-mac/qnx800" 2> own.log
  cat own.log
  grep -q "^qnx-mac: warning: left the target files' .clangd as it is: $homes/mine-link is a symbolic link" own.log &&
    [[ ! -e "$homes/disk/qnx800/.clangd" ]]
}
check "the person's own ~/.qnx-mac/qnx800, a link of theirs, gets its .clangd" own_linked_sysroot
# The refusal's advice to name the real path in QNX_MAC_SYSROOT is left out when the real path is the
# person's own ~/.qnx-mac/qnx800 (own_sysroot, replaced here): following it there is what rewrote
# their file on 2026-11-15.
own_real_advice() {
  rm -rf "$homes" && mkdir -p "$homes/scratch" "$homes/project-own" &&
    fake_target_files "$homes/mine/.qnx-mac/qnx800" && ln -s "$homes/mine/.qnx-mac/qnx800" "$homes/scratch/qnx800" || return 1
  local before
  before="$(cat "$homes/mine/.qnx-mac/qnx800/.clangd")"
  QNX_MAC_SYSROOT="$homes/scratch/qnx800" /bin/bash -c 'own="$2" && source "$1" && own_sysroot() { printf "%s" "$own"; } &&
    editor "$3"' _ "$root/bin/qnx-mac" "$homes/mine/.qnx-mac/qnx800" "$homes/project-own" 2> own.log || return 1
  cat own.log
  [[ "$(cat "$homes/mine/.qnx-mac/qnx800/.clangd")" == "$before" ]] &&
    grep -q "^qnx-mac: warning: left the target files' .clangd as it is: $homes/scratch/qnx800 is a symbolic link, so .* would be written in $homes/mine/.qnx-mac/qnx800, your own ~/.qnx-mac/qnx800," own.log &&
    ! grep -q "QNX_MAC_SYSROOT=" own.log
}
check "a link to the person's own target files: no advice to name them in QNX_MAC_SYSROOT" own_real_advice
# A .. after a link leads to the link's parent, not the text's: with no folder where the text leads,
# cd falls back on that real path. The path as given is checked too.
dotdot_sysroot() {
  local status=0 before
  rm -rf "$homes" && mkdir -p "$homes/other/deep" "$homes/project-dotdot" && fake_target_files "$homes/other/qnx800" &&
    ln -s "$homes/other/deep" "$homes/l" || return 1
  before="$(cat "$homes/other/qnx800/.clangd")"
  env "QNX_MAC_SYSROOT=$homes/l/../qnx800" "$root/bin/qnx-mac" editor "$homes/project-dotdot" 2> dotdot.log || status=$?
  cat dotdot.log
  [[ $status == 0 && "$(cat "$homes/other/qnx800/.clangd")" == "$before" && ! -e "$homes/qnx800" ]] &&
    grep -q "^qnx-mac: warning: left the target files' .clangd as it is: $homes/l is a symbolic link, so $homes/other/qnx800/.clangd would be written" dotdot.log &&
    [[ -f "$homes/project-dotdot/.clangd" ]]
}
check "a .. after a link in QNX_MAC_SYSROOT doesn't hide the link" dotdot_sysroot
# A plain .. that leads where its text does still gets the .clangd.
dotdot_plain() {
  rm -rf "$homes" && mkdir -p "$homes/a" "$homes/project-dotdot" && fake_target_files "$homes/qnx800" || return 1
  env "QNX_MAC_SYSROOT=$homes/a/../qnx800" "$root/bin/qnx-mac" editor "$homes/project-dotdot" 2> dotdot.log || return 1
  cat dotdot.log
  grep -q "^qnx-mac: wrote $homes/qnx800/.clangd, so that" dotdot.log
}
check "a .. without a link in QNX_MAC_SYSROOT: the .clangd is written" dotdot_plain

# The target files' .clangd names the checkout whose qnx-mac wrote it (its share/qnx-mac/include).
# One that another checkout wrote, which still exists, is that checkout's: a worktree's editor would
# give it paths that break once the worktree is removed, so it is replaced only with --force-target.
# --force is the project's .clangd's alone: the refusal of an existing one advises it, and on
# 2026-11-21 it replaced the person's file from a worktree without a word. One that names this
# checkout, or a checkout that is gone, is written as before. Each case has target files of its own
# and a fake checkout, never the person's.
# Usage: checkout_clangd <file> <checkout>: a .clangd as qnx-mac writes one, naming that checkout.
checkout_clangd() {
  { printf '%s for clangd: the SDP headers below are read with qnx-clang++'"'"'s flags,\n' "# Written by qnx-mac editor"
    printf -- "---\nCompileFlags:\n  Add:\n    - '-isystem'\n    - '%s/share/qnx-mac/include'\n" "$(printf '%s' "$2" | sed "s/'/''/g")"; } > "$1"
}
# Usage: other_checkout <case>: a qnx-mac editor run, and what it did to the target files' .clangd
# and the project's. The cases: other, other-force (a project .clangd of the person's, then --force,
# as the refusal says), force-target, force-target-current (a project .clangd that is up to date),
# force-target-mine (one of the person's: refused, both left), both (--force --force-target), this
# and gone.
other_checkout() {
  local case="$1" status=0 before options=() expect project="$homes/project-other" mine=$'CompileFlags: {Add: [-DMINE]}'
  rm -rf "$homes" && mkdir -p "$project" "$homes/other's checkout/share/qnx-mac/include" &&
    fake_target_files "$homes/qnx800" || return 1
  case "$case" in
    this) checkout_clangd "$homes/qnx800/.clangd" "$root" ;;
    gone) checkout_clangd "$homes/qnx800/.clangd" "$homes/removed worktree" ;;
    *) checkout_clangd "$homes/qnx800/.clangd" "$homes/other's checkout" ;;
  esac
  case "$case" in
    other-force | force-target-mine | both) printf '%s\n' "$mine" > "$project/.clangd" ;;
    force-target-current)
      env "QNX_MAC_SYSROOT=$homes/qnx800" "$root/bin/qnx-mac" editor --print "$project" > "$project/.clangd" || return 1 ;;
  esac
  case "$case" in
    other-force) options=(--force) ;;
    force-target*) options=(--force-target) ;;
    both) options=(--force --force-target) ;;
  esac
  before="$(cat "$homes/qnx800/.clangd")"
  env "QNX_MAC_SYSROOT=$homes/qnx800" "$root/bin/qnx-mac" editor ${options[@]+"${options[@]}"} "$project" 2> other.log || status=$?
  cat other.log
  if [[ "$case" == force-target-mine ]]; then
    [[ $status == 1 && "$(cat "$project/.clangd")" == "$mine" ]] || { echo "status $status, or the project's .clangd was replaced"; return 1; }
    [[ "$(cat "$homes/qnx800/.clangd")" == "$before" ]] || { echo "the other checkout's .clangd was rewritten"; return 1; }
    grep -q "already exists, so it was left as it is, and so was the target files' .clangd\. Run qnx-mac editor --force --force-target to replace both" other.log
    return
  fi
  [[ $status == 0 && "$(head -1 "$project/.clangd")" == "# Written by qnx-mac editor"* ]] || { echo "status $status, or no project .clangd"; return 1; }
  if [[ "$case" == other || "$case" == other-force ]]; then
    [[ "$(cat "$homes/qnx800/.clangd")" == "$before" ]] || { echo "the other checkout's .clangd was rewritten"; return 1; }
    expect="^qnx-mac: warning: left $homes/qnx800/.clangd as it is: another qnx-mac checkout, $homes/other's checkout, wrote it and still exists"
    grep -q "$expect" other.log && grep -qF "This checkout is $root. " other.log &&
      grep -q "run qnx-mac editor --force-target from it, but not from a worktree or a scratch checkout" other.log
  else
    grep -q "^qnx-mac: wrote $homes/qnx800/.clangd, so that" other.log &&
      grep -qF -- "- '$root/share/qnx-mac/include'" "$homes/qnx800/.clangd" || return 1
    [[ "$case" != force-target-current ]] || grep -q "^qnx-mac: $project/.clangd is up to date$" other.log
  fi
}
check "a .clangd that another checkout wrote, which still exists, is left alone" other_checkout other
check "... also with --force, which a project's existing .clangd asks for" other_checkout other-force
check "... and replaced with --force-target" other_checkout force-target
check "... also when the project's .clangd is up to date" other_checkout force-target-current
check "... but --force-target alone leaves both when the project's .clangd is the person's" other_checkout force-target-mine
check "... and --force --force-target replaces both" other_checkout both
check "a .clangd that names this checkout is written again" other_checkout this
check "a .clangd that names a checkout that is gone is written again" other_checkout gone
# qnx-mac new says in --json whether the target files' .clangd is this checkout's, and why not.
# Usage: new_target <case>: qnx-mac new with target files whose .clangd is that case's.
new_target() {
  local case="$1" out
  rm -rf "$homes" && mkdir -p "$homes/other's checkout/share/qnx-mac/include" && fake_target_files "$homes/qnx800" || return 1
  case "$case" in
    other) checkout_clangd "$homes/qnx800/.clangd" "$homes/other's checkout" ;;
    linked) mv "$homes/qnx800" "$homes/real" && ln -s "$homes/real" "$homes/qnx800" ;;
    written) rm "$homes/qnx800/.clangd" ;;
  esac
  out="$(env "QNX_MAC_SYSROOT=$homes/qnx800" PATH=/usr/bin:/bin "$root/bin/qnx-mac" new --json --no-configure resmgr probe "$homes/probe" 2> new.log)" || return 1
  cat new.log
  printf '%s\n' "$out"
  printf '%s' "$out" | perl -MJSON::PP -e '
    my $e = decode_json(do { local $/; <STDIN> })->{editor};
    my ($case, $homes) = @ARGV;
    my $w = $e->{clangd_target_warning};
    exit(!($e->{clangd} && ($case eq "written"
      ? $e->{clangd_target} && !defined $w
      : !$e->{clangd_target} && defined $w && index($w, $case eq "other" ? "another qnx-mac checkout, $homes/other\x27s checkout," : "$homes/qnx800 is a symbolic link") >= 0)))' "$case" "$homes"
}
check "new --json: the target files' .clangd written" new_target written
check "new --json: the target files' .clangd another checkout's, with the warning" new_target other
check "new --json: the target files' .clangd behind a link, with the warning" new_target linked
unknown_option() {
  ! "$root/bin/qnx-mac" editor --bogus 2> /dev/null
}
check "an unknown option is refused" unknown_option

# Editors start the clangd on PATH. When that is Apple's, which reads C++ as C++14, qnx-mac editor
# says how to point the editor at Homebrew's; when Homebrew's comes first, it says nothing.
mkdir -p "$work/apple-bin"
printf '#!/bin/sh\necho "Apple clangd version 21.0.0 (clang-2100.4.1.1)"\n' > "$work/apple-bin/clangd"
chmod +x "$work/apple-bin/clangd"
clangd_note() {
  local path="$1" expect="$2"
  mkdir -p note && PATH="$path" "$root/bin/qnx-mac" editor --force note 2> note.log || return 1
  cat note.log
  if [[ "$expect" == none ]]; then
    if grep -q 'note:' note.log; then return 1; fi
    return 0
  fi
  grep -q "^qnx-mac: note: .*the clangd on PATH is Apple's" note.log &&
    grep -qF "\"lsp\": {\"clangd\": {\"binary\": {\"path\": \"$clangd\"}}}" note.log &&
    grep -qF "\"clangd.path\": \"$clangd\"" note.log && grep -q 'C++14' note.log
}
check "a note on Apple's clangd when it is the one on PATH" clangd_note "$work/apple-bin:/usr/bin:/bin" note
if [[ -x /usr/bin/clangd ]]; then
  check "a note on Apple's clangd with PATH=/usr/bin:/bin" clangd_note /usr/bin:/bin note
fi
check "no note when Homebrew's clangd comes first on PATH" \
  clangd_note "$QNX_MAC_LLVM/bin:$work/apple-bin:/usr/bin:/bin" none

# --vscode: .vscode/settings.json names Homebrew's clangd and turns off the Microsoft C/C++
# extension's IntelliSense, and .vscode/extensions.json recommends the clangd extension. VS Code
# reads both as JSON with comments: without the comment lines, they must be plain JSON.
vscode_json() {
  grep -v '^ *//' "$1" | python3 -c 'import json, sys; json.dump(json.load(sys.stdin), sys.stdout)'
}
vscode_writes() {
  mkdir -p vs && cp "$root/examples/hello/hello.cpp" vs/ &&
    PATH="$work/apple-bin:/usr/bin:/bin" "$root/bin/qnx-mac" editor --vscode vs 2> vs.log || return 1
  cat vs.log
  [[ -f vs/.clangd ]] &&
    [[ "$(vscode_json vs/.vscode/settings.json)" == "{\"clangd.path\": \"$clangd\", \"C_Cpp.intelliSenseEngine\": \"disabled\"}" ]] &&
    [[ "$(vscode_json vs/.vscode/extensions.json)" == '{"recommendations": ["llvm-vs-code-extensions.vscode-clangd", "ms-vscode.cpptools"]}' ]] &&
    grep -q 'VS Code: done' vs.log && ! grep -qF '"clangd.path"' vs.log
}
check "--vscode writes .vscode/settings.json and extensions.json" vscode_writes
# The launch configuration: valid JSON with comments, the extension's debugger, the wrapper as GDB, the
# program asked for at launch, and no launch steps of the extension's own: the custom launch steps
# replace them, and must not be empty, since the extension ignores an empty list. With them, the extension
# takes the architecture from targetArchitecture alone and won't start without it: QNX's aarch64le.
vscode_launch_file() {
  # shellcheck disable=SC2016  # VS Code's own variables
  local program='${workspaceFolder}/${input:qnxProgram}' cfg
  [[ "$(head -1 vs/.vscode/launch.json)" == '// Written by qnx-mac editor --vscode'* ]] || { echo "no mark"; return 1; }
  cfg="$(grep -v '^ *//' vs/.vscode/launch.json | python3 -c '
import json, sys
d = json.load(sys.stdin)
c = d["configurations"][0]
steps = c["customLaunchSetupCommands"]
harmless = bool(steps) and all(s["text"].startswith("-gdb-set ") for s in steps)
print(c["type"], c["request"], c["MIMode"], c["miDebuggerPath"], "custom-steps-" + ("harmless" if harmless else repr(steps)), c["stopAtEntry"], c["program"] , c["miDebuggerArgs"], c["miDebuggerServerAddress"], c["launchCompleteCommand"], c.get("targetArchitecture"), [i["id"] for i in d["inputs"]])')"
  [[ "$cfg" == "cppdbg launch gdb $root/bin/qnx-gdb custom-steps-harmless False $program \"$program\" qnx-mac exec-run arm64 ['qnxProgram', 'qnxCore']" ]] || { echo "configuration: $cfg"; return 1; }
}
check "--vscode writes launch.json: cppdbg, the wrapper, the program prompted for" vscode_launch_file
# The second configuration opens a core: its id (latest by default) goes to the wrapper as --core,
# and nothing is run once GDB is ready. coreDumpPath makes the C/C++ extension report the core's
# program stopped, so that VS Code shows its stack (tests/vscode-core.sh drives the extension).
vscode_core_launch() {
  # shellcheck disable=SC2016  # VS Code's own variables
  local program='${workspaceFolder}/${input:qnxProgram}' cfg
  cfg="$(grep -v '^ *//' vs/.vscode/launch.json | python3 -c '
import json, sys
d = json.load(sys.stdin)
c = d["configurations"][1]
core = [i for i in d["inputs"] if i["id"] == "qnxCore"][0]
print(c["name"], "|", c["type"], c["request"], c["miDebuggerPath"], c["miDebuggerArgs"], c.get("coreDumpPath"), c["launchCompleteCommand"], c.get("targetArchitecture"), "miDebuggerServerAddress" in c, core["type"], core["default"])')"
  [[ "$cfg" == "QNX: open a core file | cppdbg launch $root/bin/qnx-gdb --core \"\${input:qnxCore}\" \"$program\" $program None arm64 False promptString latest" ]] ||
    { echo "configuration: $cfg"; return 1; }
}
check "--vscode's launch.json opens a core file by its id" vscode_core_launch
vscode_launch_settings_stay() {
  [[ "$(vscode_json vs/.vscode/settings.json)" == *'"C_Cpp.intelliSenseEngine": "disabled"'* ]]
}
check "--vscode keeps the C/C++ extension's IntelliSense off" vscode_launch_settings_stay
vscode_launch_keeps_yours() {
  mkdir -p lj/.vscode && printf '{"version": "0.2.0"}\n' > lj/.vscode/launch.json && cp lj/.vscode/launch.json lj/before.json &&
    PATH="$work/apple-bin:/usr/bin:/bin" "$root/bin/qnx-mac" editor --force --vscode lj 2> lj.log || return 1
  cat lj.log
  cmp -s lj/.vscode/launch.json lj/before.json && grep -q 'left .*launch.json as it is: it has settings of your own' lj.log
}
check "--vscode leaves your own launch.json alone, even with --force" vscode_launch_keeps_yours
vscode_launch_rewrites_own() {
  echo '// Written by qnx-mac editor --vscode, an older version' > vs/.vscode/launch.json &&
    "$root/bin/qnx-mac" editor --force --vscode vs 2> /dev/null &&
    grep -qF 'miDebuggerPath' vs/.vscode/launch.json
}
check "--vscode rewrites its own launch.json" vscode_launch_rewrites_own
# --zed: .zed/debug.json, by the same rules: GDB's DAP adapter with the wrapper.
zed_writes() {
  mkdir -p z && "$root/bin/qnx-mac" editor --zed z 2> z.log || return 1
  [[ -f z/.clangd ]] || { echo "no .clangd"; return 1; }
  [[ "$(head -1 z/.zed/debug.json)" == '// Written by qnx-mac editor --zed'* ]] || { echo "no mark"; return 1; }
  local cfg
  cfg="$(grep -v '^ *//' z/.zed/debug.json | python3 -c '
import json, sys
c = json.load(sys.stdin)[0]
print(c["adapter"], c["request"], c["program"], c["cwd"], c["gdb_path"], c["gdb_args"][0], c["gdb_args"][1])')"
  [[ "$cfg" == "GDB launch /opt/qnx-mac-debug/program /tmp $root/bin/qnx-gdb -i=dap \$ZED_WORKTREE_ROOT/a.out" ]] || { echo "configuration: $cfg"; return 1; }
}
check "--zed writes .zed/debug.json: the GDB adapter and the wrapper" zed_writes
zed_keeps_yours() {
  mkdir -p zm/.zed && echo '[]' > zm/.zed/debug.json && cp zm/.zed/debug.json zm/before.json &&
    "$root/bin/qnx-mac" editor --force --zed zm 2> zm.log || return 1
  cat zm.log
  cmp -s zm/.zed/debug.json zm/before.json && grep -q 'left .*debug.json as it is: it has settings of your own' zm.log
}
check "--zed leaves your own debug.json alone, even with --force" zed_keeps_yours
zed_rewrites_own() {
  echo '// Written by qnx-mac editor --zed, an older version' > z/.zed/debug.json &&
    "$root/bin/qnx-mac" editor --force --zed z 2> /dev/null && grep -qF '"GDB"' z/.zed/debug.json
}
check "--zed rewrites its own debug.json" zed_rewrites_own
zed_not_dir() {
  local status=0
  mkdir -p zn && touch zn/.zed && "$root/bin/qnx-mac" editor --zed zn 2> zn.log || status=$?
  [[ $status != 0 && ! -s zn/.zed ]] && grep -q "isn't a directory" zn.log
}
check "--zed refuses a .zed that isn't a directory" zed_not_dir
# Adding an editor's files to a project set up with plain qnx-mac editor needs no --force when its
# .clangd is exactly what would be written; a .clangd that differs is still refused.
editor_files_later() {
  local before
  mkdir -p later && printf 'int main(void) { return 0; }\n' > later/m.c &&
    "$root/bin/qnx-mac" editor later 2> /dev/null || return 1
  before="$(cat later/.clangd)"
  "$root/bin/qnx-mac" editor --vscode later 2> later.log || { cat later.log; return 1; }
  "$root/bin/qnx-mac" editor --zed later 2>> later.log || { cat later.log; return 1; }
  grep -q 'later/.clangd is up to date' later.log && [[ -f later/.vscode/launch.json && -f later/.zed/debug.json ]] &&
    [[ "$(cat later/.clangd)" == "$before" ]] || { echo "not up to date"; cat later.log; return 1; }
  echo '# mine' >> later/.clangd
  ! "$root/bin/qnx-mac" editor --zed later 2> later2.log && grep -q 'already exists' later2.log &&
    [[ "$(tail -1 later/.clangd)" == '# mine' ]] || { echo "a different .clangd: not refused"; cat later2.log; return 1; }
}
check "--vscode and --zed take an identical .clangd as up to date, and refuse a different one" editor_files_later
vscode_rewrites_own() {
  echo '// Written by qnx-mac editor --vscode, an older version' > vs/.vscode/settings.json &&
    "$root/bin/qnx-mac" editor --force --vscode vs 2> /dev/null &&
    grep -qF "\"clangd.path\": \"$clangd\"" vs/.vscode/settings.json
}
check "--vscode rewrites its own settings.json" vscode_rewrites_own
vscode_keeps_yours() {
  mkdir -p mine/.vscode && cp "$root/examples/hello/hello.cpp" mine/ &&
    printf '{\n  "editor.fontSize": 14\n}\n' > mine/.vscode/settings.json &&
    cp mine/.vscode/settings.json mine/before.json &&
    PATH="$work/apple-bin:/usr/bin:/bin" "$root/bin/qnx-mac" editor --force --vscode mine 2> mine.log || return 1
  cat mine.log
  cmp -s mine/.vscode/settings.json mine/before.json &&
    grep -q 'left .*settings.json as it is: it has settings of your own' mine.log &&
    grep -qF "  \"clangd.path\": \"$clangd\"," mine.log &&
    grep -q 'VS Code: add the lines above' mine.log &&
    [[ -f mine/.vscode/extensions.json && -f mine/.clangd ]]
}
check "--vscode leaves your own settings.json alone, even with --force, and says what to add" vscode_keeps_yours
vscode_link() {
  mkdir -p link/.vscode && echo '{}' > shared.json && ln -s ../../shared.json link/.vscode/settings.json &&
    "$root/bin/qnx-mac" editor --vscode link 2> link.log
  cat link.log
  [[ "$(cat shared.json)" == '{}' ]] && grep -q "isn't a regular file" link.log
}
check "--vscode doesn't write through a settings.json link" vscode_link
vscode_not_dir() {
  local status=0
  mkdir -p notdir && touch notdir/.vscode && "$root/bin/qnx-mac" editor --vscode notdir 2> notdir.log || status=$?
  cat notdir.log
  [[ $status != 0 && ! -s notdir/.vscode ]] && grep -q "isn't a directory" notdir.log
}
check "--vscode refuses a .vscode that isn't a directory" vscode_not_dir
vscode_print() {
  mkdir -p vprint && "$root/bin/qnx-mac" editor --print --vscode vprint > vprint.out 2> /dev/null &&
    [[ ! -e vprint/.clangd && ! -e vprint/.vscode ]] &&
    [[ "$(grep -c '^==> ' vprint.out)" == 4 ]] && grep -q '"C_Cpp.intelliSenseEngine": "disabled"' vprint.out &&
    grep -q 'cppdbg' vprint.out
}
check "--print --vscode prints the four files and writes nothing" vscode_print
zed_print() {
  mkdir -p zprint && "$root/bin/qnx-mac" editor --print --zed zprint > zprint.out 2> /dev/null &&
    [[ ! -e zprint/.clangd && ! -e zprint/.zed ]] &&
    [[ "$(grep -c '^==> ' zprint.out)" == 2 ]] && grep -q '"adapter": "GDB"' zprint.out
}
check "--print --zed prints the two files and writes nothing" zed_print
# A quote in the LLVM path must be escaped for JSON.
vscode_quote() {
  ln -s "$QNX_MAC_LLVM" "$work/ll\"vm" && mkdir -p quote &&
    QNX_MAC_LLVM="$work/ll\"vm" "$root/bin/qnx-mac" editor --vscode quote 2> /dev/null &&
    [[ "$(grep -v '^ *//' quote/.vscode/settings.json | python3 -c 'import json, sys; print(json.load(sys.stdin)["clangd.path"])')" == "$work/ll\"vm/bin/clangd" ]]
}
check "--vscode escapes a quote in the clangd path" vscode_quote

# A Make project with flags of its own: compile_flags.txt gives them to clangd with .clangd's.
make_project() {
  mkdir -p make/include make/src &&
    printf '#pragma once\n#include <sys/neutrino.h>\nstatic inline int channel(void) { return ChannelCreate(0); }\n' > make/include/channel.h &&
    printf '#include "channel.h"\nint main(void) { return channel() == -1 || FROM_MAKE != 1; }\n' > make/src/main.c &&
    printf -- '-Iinclude\n-DFROM_MAKE=1\n' > make/compile_flags.txt &&
    "$root/bin/qnx-mac" editor make 2> /dev/null && clangd_check "$work/make/src/main.c"
}
check "Make project with compile_flags.txt" make_project

# A CMake project: clangd takes the project's flags from build/compile_commands.json and QNX's from
# .clangd. A vendored zlib.h in a SYSTEM include directory (-isystem) replaces the SDP's, in the build
# and in clangd alike, as with qcc.
cmake_project() {
  mkdir -p cmake/include cmake/src cmake/vendor &&
    echo '#define VENDORED_ZLIB 1' > cmake/vendor/zlib.h &&
    cat > cmake/CMakeLists.txt <<'EOF' &&
cmake_minimum_required(VERSION 3.20)
project(editor_cmake C CXX)
add_executable(app src/main.cpp src/pulse.c)
target_include_directories(app PRIVATE include)
target_include_directories(app SYSTEM PRIVATE vendor)
target_compile_definitions(app PRIVATE FROM_CMAKE=1)
EOF
    cat > cmake/include/app.h <<'EOF' &&
#pragma once
#ifndef FROM_CMAKE
#error FROM_CMAKE comes from CMakeLists.txt
#endif
#ifdef __cplusplus
extern "C"
#endif
int send_pulse(int value);
EOF
    cat > cmake/src/pulse.c <<'EOF' &&
#include <sys/neutrino.h>
#include <zlib.h>
#include "app.h"
#ifndef VENDORED_ZLIB
#error the SDP's zlib.h came before the vendored one
#endif
int send_pulse(int value) {
    int chid = ChannelCreate(0);
    int coid = ConnectAttach(0, 0, chid, _NTO_SIDE_CHANNEL, 0);
    struct _pulse pulse;
    if (MsgSendPulse(coid, -1, _PULSE_CODE_MINAVAIL, value) == -1 ||
        MsgReceivePulse(chid, &pulse, sizeof pulse, NULL) == -1) {
        return -1;
    }
    return pulse.value.sival_int;
}
EOF
    cat > cmake/src/main.cpp <<'EOF' &&
#include <cstdio>
#include <string>
#include "app.h"
static_assert(FROM_CMAKE == 1 && __QNX__ == 800, "CMake's and QNX's macros");
int main() {
    std::string text = "pulse value " + std::to_string(send_pulse(42));
    std::puts(text.c_str());
    return text == "pulse value 42" ? 0 : 1;
}
EOF
    cmake -S cmake -B cmake/build -DCMAKE_SYSTEM_NAME=QNX -DCMAKE_SYSTEM_PROCESSOR=aarch64 \
      -DCMAKE_C_COMPILER="$root/bin/qnx-clang" -DCMAKE_CXX_COMPILER="$root/bin/qnx-clang++" \
      -DCMAKE_EXPORT_COMPILE_COMMANDS=ON > cmake.log &&
    cmake --build cmake/build >> cmake.log &&
    "$root/bin/qnx-mac" editor cmake 2> /dev/null &&
    clangd_check "$work/cmake/src/main.cpp" && clangd_check "$work/cmake/src/pulse.c" &&
    clangd_check "$work/cmake/include/app.h" &&
    grep -q 'Compile command from CDB is' cmake/src/main.cpp.clangd.log &&
    grep -q 'Compile command inferred from' cmake/include/app.h.clangd.log
}
if command -v cmake > /dev/null; then
  check "CMake project with compile_commands.json" cmake_project
else
  echo "skip CMake project (cmake not found)"
fi

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "editor: FAILED ${#failed[@]} of $((passed + ${#failed[@]}))"
  exit 1
fi
echo "editor: PASS ($passed checks)"
