#!/bin/bash
# Check how qnx-clang, qnx-clang++ and the qnx- binary tools handle the command lines that build
# systems use. Runs on the Mac only: it needs LLVM and the target files from `qnx-mac setup`, but no
# QNX target. Exits 0 when every check passes.
set -euo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT

# The physical path: the drivers and `qnx-mac env` name their own files with readlink -f, so a
# checkout reached through a symlink must compare as the same directory.
root="$(cd "$(dirname "$0")/.." && pwd -P)"
bin="$root/bin"
sysroot="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# The caller's compiler cache and verbosity don't reach the checks: the checks set the launcher
# themselves, and ccache runs in a cache and with a configuration of the test's own.
unset QNX_MAC_COMPILER_LAUNCHER QNX_MAC_VERBOSE
while IFS= read -r var; do
  unset "$var"
done < <(env | sed -n 's/^\(CCACHE_[A-Za-z0-9_]*\)=.*/\1/p')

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
    sed 's/^/     /' "$work/log"
  fi
}

# QNX_MAC_COMPILER_LAUNCHER: a stand-in for ccache, sccache or kache that writes each command it is
# given on a line of its log, then runs it.
cat > "$work/fake-cache" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${FAKE_CACHE_LOG:?}"
[[ "${1:-}" != --tag=* ]] || shift
exec "$@"
EOF
chmod +x "$work/fake-cache"
export FAKE_CACHE_LOG="$work/fake-cache.log"
: > "$FAKE_CACHE_LOG"

# The checks whose compile commands a launcher changes run three ways: with none, with the fake cache,
# and with ccache if it is installed, each build twice there, so that the second is served from the
# cache.
launcher_modes="none fake"
if command -v ccache > /dev/null 2>&1; then
  launcher_modes+=" ccache"
else
  echo "note: ccache isn't installed: the launcher checks run with no launcher and the fake one"
fi
# use_launcher <none|fake|ccache>: the launcher for the rest of a check, which runs in a subshell.
use_launcher() {
  case "$1" in
    none) unset QNX_MAC_COMPILER_LAUNCHER ;;
    fake) export QNX_MAC_COMPILER_LAUNCHER="$work/fake-cache" ;;
    ccache)
      export QNX_MAC_COMPILER_LAUNCHER=ccache CCACHE_DIR="$work/ccache" CCACHE_CONFIGPATH="$work/ccache.conf"
      : > "$CCACHE_CONFIGPATH" ;;
  esac
}
in_mode() {
  local mode="$1"
  shift
  use_launcher "$mode"
  if [[ "$mode" == ccache ]]; then
    "$@" && "$@"
  else
    "$@"
  fi
}
# check_modes <name> <command...>: check, once in each launcher mode.
check_modes() {
  local name="$1" mode
  shift
  for mode in $launcher_modes; do
    check "$name ($mode)" in_mode "$mode" "$@"
  done
}

# A QNX aarch64le executable, as lld writes it.
is_qnx_program() {
  grep -q 'ELF 64-bit LSB pie executable, ARM aarch64' <<<"$(file -b "$1")"
}

cat > "$work/a.c" <<'EOF'
int b(void);
int main(void) { return b(); }
EOF
cat > "$work/b.c" <<'EOF'
int b(void) { return 0; }
EOF

# Static libraries need LLVM's ar: macOS's ar writes no symbol index for ELF objects.
static_library() {
  "$bin/qnx-clang" -c b.c -o lib-b.o &&
    "$bin/qnx-ar" rc libb.a lib-b.o && "$bin/qnx-ranlib" libb.a &&
    grep -q ' T b$' <<<"$("$bin/qnx-nm" libb.a)" &&
    "$bin/qnx-clang" a.c -L. -lb -o static-lib && is_qnx_program static-lib &&
    "$bin/qnx-strip" static-lib && ! grep -q '\.symtab' <<<"$("$bin/qnx-readelf" -S static-lib)"
}
check "qnx-ar, qnx-ranlib, qnx-nm and qnx-strip" static_library

env_exports() {
  local exports
  exports="$("$bin/qnx-mac" env)"
  for var in CC=qnx-clang CXX=qnx-clang++ AR=qnx-ar RANLIB=qnx-ranlib STRIP=qnx-strip NM=qnx-nm; do
    grep -q " $var\( \|$\)" <<< "$exports" || { echo "missing $var"; return 1; }
  done
}
check "qnx-mac env sets CC, CXX, AR, RANLIB, STRIP and NM" env_exports

# Options with a separate value, in a one-step compile and link.
links() {
  local output="$1"
  shift
  "$bin/qnx-clang" "$@" -o "$output" && is_qnx_program "$output"
}
check "-z noexecstack a.c b.c" links z -z noexecstack a.c b.c
check "--sysroot <dir> a.c b.c" links sysroot --sysroot /tmp a.c b.c
check "-isysroot <dir> a.c b.c" links isysroot -isysroot /nonexistent a.c b.c
check "-Xlinker -E is not preprocess-only" links xlinker -Xlinker -E a.c b.c

# Response files, as CMake, Ninja and Meson write them for long command lines.
printf 'a.c b.c\n' > "$work/sources.rsp"
printf -- '-c b.c -o rsp-b.o\n' > "$work/compile.rsp"
printf -- '-O2 "-DGREETING=\\"a b\\"" @nested.rsp\n' > "$work/flags.rsp"
printf -- '-Wl,--as-needed -lm\n' > "$work/nested.rsp"
check "@file with sources" links rsp-sources @sources.rsp
check "@file with -c" "$bin/qnx-clang" @compile.rsp
check "nested @file with -Wl, and -D" links rsp-flags @flags.rsp a.c b.c
quoted_define() {
  grep -qx '#define GREETING "a b"' <<<"$("$bin/qnx-clang" -E -dM @flags.rsp -x c /dev/null)"
}
check "@file quoting matches GCC" quoted_define

# -MD and -MMD in a one-step build write the dependencies for the output, as GCC does.
cat > "$work/dep.h" <<'EOF'
#define ZERO 0
EOF
cat > "$work/dep.c" <<'EOF'
#include "dep.h"
int b(void) { return ZERO; }
EOF
dependency_file() {
  rm -rf deps && mkdir deps &&
    "$bin/qnx-clang" -MMD a.c dep.c -o deps/prog.elf &&
    grep -qx 'deps/prog.elf: a.c' deps/prog.d && grep -qx 'deps/prog.elf: dep.c dep.h' deps/prog.d
}
check_modes "-MMD writes <output>.d" dependency_file
dependency_file_mf() {
  "$bin/qnx-clang" -MMD -MF all.d -MP a.c dep.c -o mf-prog &&
    grep -qx 'mf-prog: dep.c dep.h' all.d && grep -qx 'dep.h:' all.d
}
check "-MMD -MF <file> -MP" dependency_file_mf

check "-Wl, with nothing after it" links empty-wl -Wl, a.c b.c
from_stdin() {
  printf 'int main(void) { return 0; }\n' | links stdin -x c -
}
check "-x c - reads the source from stdin" from_stdin

# -undef is a compiler option, although it starts like -u <symbol>.
cat > "$work/undef.c" <<'EOF'
#ifdef __aarch64__
#error -undef did not reach the compiler
#endif
int main(void) { return 0; }
EOF
check "-undef goes to the compiler" links undef -undef undef.c

# -rpath <dir> goes to the linker with its directory, which is no input file, and the argument after
# it stays the command line's own (here a -D the source needs).
cat > "$work/rpath.c" <<'EOF'
#ifndef AFTER_RPATH
#error the argument after -rpath <dir> did not reach the compiler
#endif
int main(void) { return 0; }
EOF
rpath_link() {
  local dynamic
  links rpath rpath.c -rpath /opt/qnx-mac-rpath -DAFTER_RPATH &&
    dynamic="$("$bin/qnx-readelf" -d rpath)" && grep -q 'RUNPATH.*\[/opt/qnx-mac-rpath\]' <<< "$dynamic"
}
check "-rpath <dir> goes to the linker, and the next argument stays" rpath_link

# -dumpdir <prefix>, which build tools pass for the compiler's auxiliary files, takes a value: in a
# link, the prefix is no input file, and -dumpdir doesn't take the next argument (here -c, which made
# Clang link for the bare-metal target with macOS's ld).
check_modes "-dumpdir <dir> in a link" links dumpdir a.c b.c -dumpdir ./
check_modes "-dumpdir before an argument that looks like an option" links dumpdir-dash a.c b.c -dumpdir -c
# A one-step build keeps each source's auxiliary files next to the output, as Clang does
# (<output>-<stem>.<ext>), rather than in the driver's temporary directory, which is removed: the
# .dwo files that -gsplit-dwarf's debug information is in, and -ftime-trace's reports.
auxiliary_files() {
  rm -rf aux && mkdir aux &&
    links aux/prog -g -gsplit-dwarf -ftime-trace a.c b.c &&
    [[ -s aux/prog-a.dwo && -s aux/prog-b.dwo && -s aux/prog-a.json && -s aux/prog-b.json ]]
}
check_modes "a one-step build keeps the .dwo and -ftime-trace files next to the output" auxiliary_files
# Without -ftime-trace too: ccache doesn't cache a compile with it, but would one without.
split_dwarf_files() {
  rm -rf aux-split && mkdir aux-split &&
    links aux-split/prog -g -gsplit-dwarf a.c b.c &&
    [[ -s aux-split/prog-a.dwo && -s aux-split/prog-b.dwo ]]
}
check_modes "a one-step build with -gsplit-dwarf keeps the .dwo files next to the output" split_dwarf_files
given_dumpdir() {
  rm -rf aux-given && mkdir aux-given &&
    links aux-given/prog -g -gsplit-dwarf a.c -dumpdir aux-given/mine- b.c &&
    [[ -s aux-given/mine-a.dwo && -s aux-given/mine-b.dwo && ! -e aux-given/prog-a.dwo ]]
}
check_modes "a one-step build with -dumpdir uses its prefix" given_dumpdir
# Compiling only, -dumpdir places the .dwo too.
given_dumpdir_compile() {
  rm -rf aux-compile && mkdir aux-compile &&
    "$bin/qnx-clang" -c -g -gsplit-dwarf -dumpdir aux-compile/mine- b.c -o aux-compile/b.o &&
    [[ -s aux-compile/b.o && -s aux-compile/mine-b.dwo ]]
}
check_modes "-c with -gsplit-dwarf and -dumpdir writes the .dwo at its prefix" given_dumpdir_compile
# -fsave-optimization-record's file, next to the object.
optimization_record() {
  rm -rf opt-record && mkdir opt-record &&
    "$bin/qnx-clang" -c -O2 -fsave-optimization-record b.c -o opt-record/b.o &&
    [[ -s opt-record/b.o && -s opt-record/b.opt.yaml ]]
}
check_modes "-c with -fsave-optimization-record writes the .opt.yaml" optimization_record

# Compiling without linking doesn't need lld.
check "-c works without lld" env QNX_MAC_LLD=/nonexistent "$bin/qnx-clang" -c b.c -o no-lld.o

# --print-compile-flags, which `qnx-mac editor` writes into .clangd, prints every flag the driver
# compiles with: Clang given only those flags predefines the same macros as the driver.
printed_flags() {
  local driver="$1" lang="$2" flags=() flag
  while IFS= read -r flag; do
    flags+=("$flag")
  done < <("$bin/$driver" --print-compile-flags)
  [[ ${#flags[@]} -gt 10 ]] &&
    "${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/clang" "${flags[@]}" -E -dM -x "$lang" /dev/null > "printed-$lang.txt" &&
    "$bin/$driver" -E -dM -x "$lang" /dev/null > "driver-$lang.txt" &&
    diff "driver-$lang.txt" "printed-$lang.txt"
}
check "qnx-clang --print-compile-flags gives the driver's macros" printed_flags qnx-clang c
check "qnx-clang++ --print-compile-flags gives the driver's macros" printed_flags qnx-clang++ c++
extra_arguments() {
  ! "$bin/qnx-clang" --print-compile-flags -O2 2>/dev/null
}
check "--print-compile-flags with other arguments is refused" extra_arguments

# The printed flags name no LLVM path or version, so that an editor's clangd, whichever it is, uses
# its own builtin headers.
no_llvm_path() {
  local flags
  flags="$("$bin/qnx-clang" --print-compile-flags && "$bin/qnx-clang++" --print-compile-flags)" ||
    return 1
  printf '%s\n' "$flags"
  ! grep -E '/opt/homebrew|Cellar|lib/clang' <<< "$flags"
}
check "--print-compile-flags names no LLVM path" no_llvm_path

# The printed flags are exactly those the driver compiles with, in the same order, but for one
# substitution: a build has -nostdinc and names Clang's headers last, through $QNX_MAC_LLVM (the
# opt/llvm link), where the printed flags have -nostdlibinc. A one-step build prints its compile
# command, `[<launcher>] clang <driver flags> -c <source> -o <object>`.
printed_flags_compile() {
  local driver="$1" source="$2" printed compiled output line words=() word llvm launcher_words=() first
  llvm="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}"
  read -r -a launcher_words <<< "${QNX_MAC_COMPILER_LAUNCHER:-}"
  printed="$("$bin/$driver" --print-compile-flags)" || return 1
  output="$(QNX_MAC_VERBOSE=1 "$bin/$driver" "$source" -o verbose-build 2>&1)" ||
    { echo "$output"; return 1; }
  line="$(sed -n '/^+ .* -c /{p;q;}' <<< "$output")"
  [[ -n "$line" ]] || { echo "no compile command in: $output"; return 1; }
  # The driver prints each argument with printf %q, so the line is shell input.
  eval "words=(${line#+ })"
  # The launcher's words, if one is set, then Clang, then the flags.
  first=${#launcher_words[@]}
  [[ "${words[*]:0:first}" == "${launcher_words[*]+"${launcher_words[*]}"}" && "${words[$first]}" == "$llvm/bin/clang"* ]] ||
    { echo "the compile command must be the launcher (${launcher_words[*]+"${launcher_words[*]}"}), then Clang: $line"; return 1; }
  [[ " ${words[*]} " == *" -nostdinc "* && " ${words[*]} " != *" -nostdlibinc "* ]] ||
    { echo "the compile command must have -nostdinc, not -nostdlibinc: $line"; return 1; }
  [[ " ${words[*]} " == *" -isystem $llvm/lib/clang/"*"/include -c "* ]] ||
    { echo "Clang's headers must come last, through $llvm: $line"; return 1; }
  compiled="$(i=$((first + 1))
    while [[ $i -lt ${#words[@]} && "${words[$i]}" != -c ]]; do
      word="${words[$i]}"
      if [[ "$word" == -nostdinc ]]; then
        echo -nostdlibinc
      elif [[ "$word" == -isystem && "${words[$((i + 1))]:-}" == "$llvm"/lib/clang/*/include ]]; then
        i=$((i + 1))
      else
        echo "$word"
      fi
      i=$((i + 1))
    done)"
  diff <(echo "$printed") <(echo "$compiled")
}
printf 'int main(void) { return 0; }\n' > "$work/c-main.c"
printf 'int main() { return 0; }\n' > "$work/cxx-main.cpp"
check_modes "qnx-clang compiles with every printed flag, and -nostdinc" printed_flags_compile qnx-clang c-main.c
check_modes "qnx-clang++ compiles with every printed flag, and -nostdinc" \
  printed_flags_compile qnx-clang++ cxx-main.cpp

# Dependency files name Clang's headers through the opt/llvm link, not the versioned Cellar folder,
# so that a Makefile that includes them still works after `brew upgrade llvm`.
dependency_paths() {
  local llvm="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}"
  printf '#include <arm_neon.h>\n#include <float.h>\nint x;\n' > deps.c &&
    rm -f deps.d && "$bin/qnx-clang" -c -MD deps.c -o deps.o && cat deps.d &&
    grep -q " $llvm/lib/clang/[^/]*/include/arm_neon.h" deps.d && ! grep -q Cellar deps.d
}
check_modes "-MD names Clang's headers through \$QNX_MAC_LLVM" dependency_paths

# fails <arguments>: qnx-clang fails with these arguments.
fails() {
  ! "$bin/qnx-clang" "$@"
}

# refused_value <option>: the option at the end of the command line, without its value, is refused.
refused_value() {
  ! "$bin/qnx-clang" -c b.c -o t.o "$1" > refused.log 2>&1 && grep -q -e "$1 needs" refused.log
}

# The user's include directories go where qcc puts them, wherever they are on the command line:
# -I first, then -isystem in order, then libc++'s and the SDP's headers, the compiler's own, and
# -idirafter last; -iquote only for "...". qnx-mac's override directory comes just before the SDP's.
mkdir -p "$work/order/inc" "$work/order/sys1" "$work/order/sys2" "$work/order/quote" "$work/order/after"
user_search_order() {
  local driver="$1" lang="$2" list expected
  shift 2
  list="$("$bin/$driver" -isystem order/sys1 -I order/inc -iquote order/quote -idirafter order/after \
    -isystemorder/sys2 "$@" -E -v -x "$lang" /dev/null -o /dev/null 2>&1 |
    sed -n '/^#include "..." search starts here:$/,/^End of search list\.$/p' | sed 's/^ //')"
  printf '%s\n' "$list"
  expected="$(printf '%s\n' '#include "..." search starts here:' order/quote '#include <...> search starts here:' \
    order/inc order/sys1 order/sys2)"
  [[ "$lang" == c++ ]] && expected="$expected"$'\n'"$sysroot/target/qnx/usr/include/c++/v1"
  expected="$expected"$'\n'"$root/share/qnx-mac/include"$'\n'"$sysroot/target/qnx/usr/include"
  expected="$expected"$'\n'"$(sed -n '/lib\/clang\/[^/]*\/include$/p' <<< "$list")"$'\n'order/after$'\n''End of search list.'
  diff <(echo "$expected") <(echo "$list")
}
check "the user's -I, -iquote, -isystem and -idirafter are where qcc puts them (C)" user_search_order qnx-clang c
check "the user's -I, -iquote, -isystem and -idirafter are where qcc puts them (C++)" user_search_order qnx-clang++ c++
check "the user's include directories are where qcc puts them, with -c" user_search_order qnx-clang c -c
# A one-step build compiles with the same order.
user_isystem_link() {
  local line
  line="$(QNX_MAC_VERBOSE=1 "$bin/qnx-clang" -isystem order/sys1 c-main.c -o isystem-link 2>&1)" || return 1
  line="$(grep -- ' -c ' <<< "$line")"
  printf '%s\n' "$line"
  [[ "$line" == *"-isystem order/sys1 -isystem $root/share/qnx-mac/include -isystem "* ]]
}
check "a one-step build puts the user's -isystem before the driver's" user_isystem_link
check "-isystem without a directory is refused" refused_value -isystem
# As with qcc, a header in the user's -isystem replaces the SDP's and the compiler's of that name,
# such as a vendored zlib.h from a CMake imported target, and a user's -I or -isystem
# <aarch64/atomic.h> replaces qnx-mac's.
mkdir -p "$work/vendor/aarch64"
echo '#define VENDORED_ZLIB 1' > "$work/vendor/zlib.h"
echo '#define USER_FLOAT_H 1' > "$work/vendor/float.h"
printf '#define USER_ATOMIC 1\n' > "$work/vendor/aarch64/atomic.h"
printf '#include <zlib.h>\n#include <float.h>\n#ifndef VENDORED_ZLIB\n#error the SDP zlib.h won\n#endif\n#ifndef USER_FLOAT_H\n#error the compiler float.h won\n#endif\n' \
  > "$work/vendor.c"
check "a user's -isystem header replaces the SDP's and the compiler's" "$bin/qnx-clang" -isystem vendor -c vendor.c -o vendor.o
printf '#include <atomic.h>\n#ifndef USER_ATOMIC\n#error qnx-mac aarch64/atomic.h won\n#endif\n' > "$work/user-atomic.c"
check "a user's -isystem <aarch64/atomic.h> replaces qnx-mac's" "$bin/qnx-clang" -isystem vendor -c user-atomic.c -o user-atomic.o
check "a user's -I <aarch64/atomic.h> replaces qnx-mac's" "$bin/qnx-clang" -I vendor -c user-atomic.c -o user-atomic.o
check "a user's -isystem <aarch64/atomic.h> replaces qnx-mac's (C++)" \
  "$bin/qnx-clang++" -isystem vendor -x c++ -c user-atomic.c -o user-atomic.o
check "a user's -nostdinc doesn't warn" "$bin/qnx-clang" -nostdinc -Werror -c deps.c -o nostdinc.o

# Printing the flags needs the headers, not the libraries.
headers_only() {
  mkdir -p headers-only/target/qnx/usr &&
    ln -sf "${QNX_MAC_SYSROOT:-$HOME/.qnx-mac/qnx800}/target/qnx/usr/include" headers-only/target/qnx/usr/ &&
    QNX_MAC_SYSROOT="$PWD/headers-only" "$bin/qnx-clang" --print-compile-flags &&
    ! QNX_MAC_SYSROOT="$PWD/headers-only" "$bin/qnx-clang" -c b.c -o headers-only.o
}
check "--print-compile-flags doesn't need crt1.o" headers_only

# The SDP's headers come first, libc++'s before the C library's and qnx-mac's <aarch64/atomic.h>
# before both of the SDP's directories' C headers, and Clang's own (stddef.h, arm_neon.h) last;
# nothing from the Mac.
search_order() {
  local list
  list="$("$bin/qnx-clang++" -E -v -x c++ /dev/null -o /dev/null 2>&1 |
    sed -n '/^#include <...> search starts here:$/,/^End of search list\.$/p' | sed '1d;$d;s/^ //')"
  printf '%s\n' "$list"
  [[ "$(sed -n 1p <<< "$list")" == */target/qnx/usr/include/c++/v1 &&
    "$(sed -n 2p <<< "$list")" == "$root/share/qnx-mac/include" &&
    "$(sed -n 3p <<< "$list")" == */target/qnx/usr/include &&
    "$(sed -n 4p <<< "$list")" == "${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}"/lib/clang/*/include &&
    "$(wc -l <<< "$list" | tr -d ' ')" == 4 ]]
}
check "include search order: libc++, qnx-mac's override, the SDP, Clang's own headers" search_order

# Shared libraries: what qcc -shared does, by comparing -v output and readelf. Its link line has
# crti.o and crtbegin.o but no crt1.o, the libraries an executable gets, and no program interpreter.
dynamic_names() {
  "$bin/qnx-readelf" -d "$2" | sed -n "s/.*($1).*\\[\\(.*\\)\\]/\\1/p" | paste -sd, -
}
is_qnx_library() {
  grep -q 'ELF 64-bit LSB shared object, ARM aarch64' <<<"$(file -b "$1")"
}
shared_c() {
  "$bin/qnx-clang" -shared -Wl,-soname,libb.so.1 b.c -o shared-c.so &&
    is_qnx_library shared-c.so &&
    [[ "$(dynamic_names NEEDED shared-c.so)" == libc.so.6,libgcc_s.so.1 ]] &&
    [[ "$(dynamic_names SONAME shared-c.so)" == libb.so.1 ]] &&
    ! grep -q INTERP <<<"$("$bin/qnx-readelf" -l shared-c.so)"
}
check "-shared: DT_NEEDED, soname and no interpreter match qcc (C)" shared_c
printf 'int shared_cxx() { try { throw 1; } catch (int value) { return value; } }\n' > "$work/b.cpp"
shared_cxx() {
  "$bin/qnx-clang++" -shared -Wl,-soname,libb.so.1 b.cpp -o shared-cxx.so &&
    is_qnx_library shared-cxx.so &&
    [[ "$(dynamic_names NEEDED shared-cxx.so)" == libc++.so.2,libm.so.3,libc.so.6,libgcc_s.so.1 ]]
}
check "-shared: libc++ and libm are linked as qcc links them (C++)" shared_cxx
shared_link_line() {
  local line
  line="$(QNX_MAC_VERBOSE=1 "$bin/qnx-clang" -shared b.c -o shared-v.so 2>&1)" || return 1
  line="$(grep 'ld.lld' <<< "$line")"
  printf '%s\n' "$line"
  [[ "$line" == *" -shared "* && "$line" == */crti.o\ */crtbegin.o\ * && "$line" == */crtend.o\ */crtn.o ]] &&
    [[ "$line" != *crt1.o* && "$line" != *" -pie"* && "$line" != *--dynamic-linker* ]]
}
check "-shared: start objects are qcc's: crti.o, crtbegin.o, not crt1.o" shared_link_line
shared_macros() {
  local macros
  macros="$("$bin/qnx-clang" -shared -E -dM -x c /dev/null)" || return 1
  grep -qx '#define __PIC__ 1' <<< "$macros" && grep -qx '#define __pic__ 1' <<< "$macros" &&
    grep -qx '#define PIC 1' <<< "$macros" && ! grep -q '__PIE__' <<< "$macros" &&
    ! grep -q '__AARCH64_CMODEL_SMALL__' <<< "$macros"
}
check "-shared predefines qcc's PIC macros, without -c" shared_macros
shared_compile_only() {
  local relocations
  # -Werror: Clang warns that -shared is unused when compiling, so the driver mustn't pass it on.
  "$bin/qnx-clang" -shared -Werror -c b.c -o shared-pic.o || return 1
  # A definition reached through the GOT rather than directly is what PIC changes for a global.
  printf 'int g; int f(void) { return g; }\n' > got.c
  "$bin/qnx-clang" -shared -Werror -c got.c -o got.o || return 1
  relocations="$("$bin/qnx-readelf" -r got.o)" && grep -q GOT <<< "$relocations"
}
check "-shared -c compiles as PIC and doesn't warn" shared_compile_only
user_pic_wins() {
  local macros
  macros="$("$bin/qnx-clang" -shared -fPIC -E -dM -x c /dev/null)" && grep -qx '#define __PIC__ 2' <<< "$macros"
}
check "-shared with the user's -fPIC: the user's wins" user_pic_wins
# __AARCH64_CMODEL_SMALL__, as qcc defines it: not when the last of the PIC options is -fpic or -fpie
# (-shared counts as -fpic before the user's), and not for another code model. tests/abi-check.sh
# compares these with qcc's.
cmodel_small() {
  local expected="$1" macros
  shift
  macros="$("$bin/qnx-clang" "$@" -E -dM -x c /dev/null)" || return 1
  if [[ "$expected" == yes ]]; then
    grep -qx '#define __AARCH64_CMODEL_SMALL__ 1' <<< "$macros"
  elif grep -q '__AARCH64_CMODEL_SMALL__' <<< "$macros"; then
    return 1
  fi
}
check "__AARCH64_CMODEL_SMALL__ with -shared -fPIC, as qcc" cmodel_small yes -shared -fPIC
check "__AARCH64_CMODEL_SMALL__ with -shared -fno-pic, as qcc" cmodel_small yes -shared -fno-pic
check "no __AARCH64_CMODEL_SMALL__ with -fpic, as qcc" cmodel_small no -fpic
check "no __AARCH64_CMODEL_SMALL__ with -fPIC -fpie, as qcc" cmodel_small no -fPIC -fpie
check "no __AARCH64_CMODEL_SMALL__ with -mcmodel=tiny -fPIC" cmodel_small no -mcmodel=tiny -fPIC
linker_value_is_not_shared() {
  local macros
  macros="$("$bin/qnx-clang" -Xlinker -shared -E -dM -x c /dev/null)" && grep -q '__PIE__' <<< "$macros"
}
check "-Xlinker -shared is left to the linker" linker_value_is_not_shared
shared_nostartfiles() {
  local line
  line="$(QNX_MAC_VERBOSE=1 "$bin/qnx-clang" -shared -nostartfiles b.c -o shared-nostart.so 2>&1)" &&
    line="$(grep ld.lld <<< "$line")" && [[ "$line" != *crti.o* && "$line" != *crtbegin.o* ]] && is_qnx_library shared-nostart.so
}
check "-shared -nostartfiles leaves out the start objects" shared_nostartfiles
shared_nodefaultlibs() {
  "$bin/qnx-clang" -shared -nodefaultlibs b.c -o shared-nolibs.so &&
    [[ -z "$(dynamic_names NEEDED shared-nolibs.so)" ]]
}
check "-shared -nodefaultlibs links no libraries" shared_nodefaultlibs
program_uses_library() {
  "$bin/qnx-clang" -shared -Wl,-soname,libb.so.1 b.c -o libb.so.1 &&
    "$bin/qnx-clang" a.c libb.so.1 -o needs-so && is_qnx_program needs-so &&
    [[ "$(dynamic_names NEEDED needs-so)" == libb.so.1,libc.so.6,libgcc_s.so.1 ]]
}
check "a program linked against a -shared library names it by soname" program_uses_library
# A C library's call to its own function with default visibility stays a call, as with GCC, so that
# a program's definition can replace it: -fsemantic-interposition. CMake compiles a library's objects
# with -fPIC alone, so it must hold without -shared.
printf 'int iop_value(void) { return 1; }\nint iop_call(void) { return iop_value(); }\n' > "$work/iop.c"
interposable_call() {
  local code
  "$bin/qnx-clang" -O2 "$@" iop.c -o iop.out && code="$("$bin/qnx-objdump" -dr iop.out)" || return 1
  code="$(sed -n '/<iop_call>:/,/^$/p' <<< "$code")"
  printf '%s\n' "$code"
  grep -qE 'R_AARCH64_(JUMP|CALL)26[[:space:]]+iop_value|<iop_value@plt>' <<< "$code"
}
check "-O2 -fPIC -c: a library's call to its own C function isn't inlined" interposable_call -fPIC -c
check "-O2 -shared: a library's call to its own C function goes through the PLT" \
  interposable_call -shared -Wl,-soname,libiop.so
# C++ keeps Clang's inlining: -fsemantic-interposition would stop it for inline functions too.
printf 'inline int cxx_inline() { return 1; }\nint cxx_call() { return cxx_inline(); }\n' > "$work/iop.cpp"
cxx_inlines() {
  local code
  "$bin/qnx-clang++" -O2 -fPIC -c iop.cpp -o iop-cpp.o && code="$("$bin/qnx-objdump" -dr iop-cpp.o)" &&
    printf '%s\n' "$code" && ! grep -q 'cxx_inline' <<< "$code"
}
check "-O2 -fPIC (C++): inline functions are still inlined" cxx_inlines
# The flag changes code generation only, no predefined macro.
interposition_macros() {
  local flags=() flag
  while IFS= read -r flag; do
    [[ "$flag" == -fsemantic-interposition ]] || flags+=("$flag")
  done < <("$bin/qnx-clang" --print-compile-flags)
  "${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/clang" "${flags[@]}" -E -dM -x c /dev/null > no-interposition.txt &&
    "$bin/qnx-clang" -E -dM -x c /dev/null > interposition.txt &&
    "$bin/qnx-clang" -fPIC -E -dM -x c /dev/null > interposition-pic.txt &&
    "${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/clang" "${flags[@]}" -fPIC -E -dM -x c /dev/null > no-interposition-pic.txt &&
    diff no-interposition.txt interposition.txt && diff no-interposition-pic.txt interposition-pic.txt
}
check "-fsemantic-interposition changes no predefined macro" interposition_macros

# A version script that names a symbol the library doesn't define links, as with GNU ld, and the
# defined symbols get the version. -Wl,--no-undefined-version still turns the check on.
printf 'V1 { global: present_one; missing_one; local: *; };\n' > "$work/v.map"
printf 'int present_one(void) { return 1; }\nint hidden_one(void) { return 2; }\n' > "$work/v.c"
version_script() {
  local symbols
  "$bin/qnx-clang" -shared v.c -Wl,--version-script=v.map -o v.so &&
    symbols="$("$bin/qnx-readelf" --dyn-syms -W v.so)" && printf '%s\n' "$symbols" &&
    grep -q 'present_one@@V1' <<< "$symbols" && ! grep -q hidden_one <<< "$symbols"
}
check "a version script naming a missing symbol links, as with GNU ld" version_script
check "-Wl,--no-undefined-version still refuses it" \
  fails -shared v.c -Wl,--version-script=v.map -Wl,--no-undefined-version -o v-strict.so

# qcc also compiles an object for -shared with no source: a .o needs -fPIC.
shared_objects() {
  "$bin/qnx-clang" -fPIC -c b.c -o pic.o && "$bin/qnx-clang" -shared pic.o -o from-objects.so &&
    is_qnx_library from-objects.so
}
check "-shared from -fPIC objects, as CMake does" shared_objects
shared_response_file() {
  printf -- '-shared b.c -o from-rsp.so\n' > shared.rsp && "$bin/qnx-clang" @shared.rsp && is_qnx_library from-rsp.so
}
check "-shared in a response file" shared_response_file

# qnx-mac's override directory, ahead of the SDP's headers, holds only its <aarch64/atomic.h> and
# <setjmp.h>. Below: the whole <atomic.h> API, the libc functions and the two inline families, with
# their exact types.
override_files() {
  local files
  files="$(cd "$root/share/qnx-mac/include" && find . -type f | LC_ALL=C sort | paste -sd' ' -)" || return 1
  [[ "$files" == "./aarch64/atomic.h ./setjmp.h" ]] || { echo "unexpected files: $files"; return 1; }
}
check "the override directory holds only <aarch64/atomic.h> and <setjmp.h>" override_files

# <csetjmp>: QNX's libc++ defines longjmp() with [[noreturn]] after <setjmp.h> declared it with the
# GNU attribute, which Clang rejects without qnx-mac's <setjmp.h>. In every C++ standard, and with
# <setjmp.h> before, after and both.
printf '#include <csetjmp>\nint main() { std::jmp_buf b; if (setjmp(b) == 0) std::longjmp(b, 1); return 0; }\n' \
  > "$work/csetjmp.cpp"
printf '#include <setjmp.h>\n#include <csetjmp>\n#include <setjmp.h>\nint f(jmp_buf b) { if (setjmp(b)) return 1; longjmp(b, 2); }\n' \
  > "$work/setjmp-order.cpp"
csetjmp_compiles() {
  local std
  for std in c++98 c++11 c++14 gnu++17 c++20 c++23; do
    "$bin/qnx-clang++" -std="$std" -Wall -Wextra -pedantic -Werror -c csetjmp.cpp -o csetjmp.o ||
      { echo "fails with -std=$std"; return 1; }
  done
  "$bin/qnx-clang++" -Wall -Wextra -Werror -c setjmp-order.cpp -o setjmp-order.o &&
    "$bin/qnx-clang++" -Wall -Wextra -Werror -x c++ -c setjmp-order.cpp -o setjmp-order.o
}
check "<csetjmp> compiles in every C++ standard, with <setjmp.h> before and after" csetjmp_compiles
# std::longjmp is still libc++'s inline longjmp(), which calls siglongjmp(): the same symbols as q++.
csetjmp_symbols() {
  local symbols
  symbols="$("$bin/qnx-nm" csetjmp.o)" || return 1
  printf '%s\n' "$symbols"
  grep -q ' W longjmp$' <<< "$symbols" && grep -q ' U siglongjmp$' <<< "$symbols" &&
    grep -q ' U __sigjmp_prolog$' <<< "$symbols"
}
check "<csetjmp>: longjmp() is libc++'s, calling siglongjmp()" csetjmp_symbols
printf '#include <setjmp.h>\nint f(jmp_buf b) { if (setjmp(b)) return 1; longjmp(b, 2); }\n' > "$work/setjmp.c"
check "<setjmp.h> compiles as C" "$bin/qnx-clang" -std=c99 -pedantic -Wall -Wextra -Werror -c setjmp.c -o setjmp-c.o
setjmp_macros() {
  local driver="$1" lang="$2"
  printf '#include <setjmp.h>\n' > "setjmp-include.$lang" &&
    "$bin/$driver" -E -dM -x "$lang" /dev/null | LC_ALL=C sort > "setjmp-before-$lang.txt" &&
    "$bin/$driver" -E -dM -x "$lang" "setjmp-include.$lang" | LC_ALL=C sort > "setjmp-after-$lang.txt" &&
    [[ -z "$(LC_ALL=C comm -23 "setjmp-before-$lang.txt" "setjmp-after-$lang.txt")" ]] &&
    ! grep -i 'qnx_mac' "setjmp-after-$lang.txt"
}
check "including <setjmp.h> changes no predefined macro (C)" setjmp_macros qnx-clang c
check "including <setjmp.h> changes no predefined macro (C++)" setjmp_macros qnx-clang++ c++
{
  echo '#include <atomic.h>'
  echo 'typedef void plain(volatile unsigned *, unsigned);'
  echo 'typedef unsigned value(volatile unsigned *, unsigned);'
  for family in atomic llsc_atomic lse_atomic; do
    for op in add sub set clr toggle; do
      echo "_Static_assert(__builtin_types_compatible_p(__typeof__(${family}_$op), plain), \"${family}_$op\");"
      echo "_Static_assert(__builtin_types_compatible_p(__typeof__(${family}_${op}_value), value), \"${family}_${op}_value\");"
      echo "void use_${family}_$op(volatile unsigned *w) { ${family}_$op(w, 1); }"
      echo "unsigned use_${family}_${op}_value(volatile unsigned *w) { return ${family}_${op}_value(w, 1); }"
    done
  done
} > "$work/atomic-api.c"
check "<atomic.h>: every function compiles, with the right types (C)" \
  "$bin/qnx-clang" -Wall -Wextra -Werror -c atomic-api.c -o atomic-api.o
printf '#include <atomic.h>\nvoid f(volatile unsigned *w) { atomic_add(w, 1); llsc_atomic_toggle(w, 2); }\n' > "$work/atomic-api.cpp"
check "<atomic.h> compiles as C++" "$bin/qnx-clang++" -Wall -Wextra -Werror -c atomic-api.cpp -o atomic-api-cpp.o
atomic_direct() {
  printf '#include <aarch64/atomic.h>\n' > direct.c &&
    ! "$bin/qnx-clang" -c direct.c -o direct.o > direct.log 2>&1 && grep -q 'Include <atomic.h>' direct.log
}
check "<aarch64/atomic.h> included directly gives an error" atomic_direct
# The instructions decide the memory ordering: acquire and release, as the SDP's header has.
atomic_ordering() {
  local march="$1" disassembly
  shift
  printf '#include <atomic.h>\nunsigned f(volatile unsigned *w) { return llsc_atomic_add_value(w, 1) + lse_atomic_clr_value(w, 2) + llsc_atomic_set_value(w, 4) + lse_atomic_toggle_value(w, 8) + llsc_atomic_sub_value(w, 16); }\n' > atomic-order.c
  "$bin/qnx-clang" -O2 -march="$march" -c atomic-order.c -o "atomic-order-$march.o" &&
    disassembly="$("$bin/qnx-objdump" -d "atomic-order-$march.o")" || return 1
  local instruction
  for instruction in "$@"; do
    grep -q "$instruction" <<< "$disassembly" || { echo "no $instruction in: $disassembly"; return 1; }
  done
}
check "atomic operations keep acquire and release (armv8-a: ldaxr, stlxr)" atomic_ordering armv8-a ldaxr stlxr
check "atomic operations keep acquire and release (armv8.1-a: -al instructions)" \
  atomic_ordering armv8.1-a ldaddal ldclral ldsetal ldeoral
atomic_macros() {
  printf '#include <atomic.h>\n' > atomic-include.c &&
    "$bin/qnx-clang" -E -dM -x c /dev/null | LC_ALL=C sort > before.txt &&
    "$bin/qnx-clang" -E -dM atomic-include.c | LC_ALL=C sort > after.txt &&
    grep -q '^#define _AARCH64_ATOMIC_H_INCLUDED' after.txt &&
    { ! grep -q '__QNX_MAC' after.txt; } &&
    [[ -z "$(LC_ALL=C comm -23 before.txt after.txt)" ]]
}
check "including <atomic.h> changes no predefined macro" atomic_macros

# <aarch64/inline.h>: README's known limitation. The header and its base helpers compile; the
# hint forms README gives for esb, psb csync and tsb csync assemble to those instructions, and sb
# works in a function with the target feature.
printf '#include <aarch64/inline.h>\nvoid f(void) { isb(); dmb(); dmb_ishst(); csdb(); ssbb(); pssbb(); }\n' \
  > "$work/inline-base.c"
check "<aarch64/inline.h>: the base barrier helpers compile" "$bin/qnx-clang" -Werror -c inline-base.c -o inline-base.o
inline_workarounds() {
  local code
  printf '%s\n' 'void hints(void) { __asm__ __volatile__("hint #16" ::: "memory"); __asm__ __volatile__("hint #17" ::: "memory"); __asm__ __volatile__("hint #18" ::: "memory"); }' \
    '__attribute__((target("sb"))) void barrier(void) { __asm__ __volatile__("sb" ::: "memory"); }' > inline-hints.c &&
    "$bin/qnx-clang" -Werror -c inline-hints.c -o inline-hints.o &&
    code="$("$bin/qnx-objdump" -d inline-hints.o)" && printf '%s\n' "$code" || return 1
  grep -qE '[[:space:]]esb$' <<< "$code" && grep -qE 'psb[[:space:]]+csync' <<< "$code" &&
    grep -qE 'tsb[[:space:]]+csync' <<< "$code" && grep -qE '[[:space:]]sb$' <<< "$code"
}
check "<aarch64/inline.h>: README's replacements for esb, psb csync, tsb csync and sb" inline_workarounds
# If the drivers ever accept esb() at -march=armv8-a, README's limitation is out of date.
printf '#include <aarch64/inline.h>\nvoid f(void) { esb(); }\n' > "$work/inline-esb.c"
check "<aarch64/inline.h>: esb() is still refused, as README says" fails -c inline-esb.c -o inline-esb.o

# Options that change the target are refused in every mode.
refused() {
  ! "$bin/qnx-clang" "$@" > refused.log 2>&1 && grep -q 'is not supported' refused.log
}
check "-c --target=aarch64-linux-gnu is refused" refused -c --target=aarch64-linux-gnu b.c -o t.o
check "-E -target aarch64-linux-gnu is refused" refused -E -target aarch64-linux-gnu b.c
check "-arch arm64 is refused when linking" refused -arch arm64 a.c b.c -o t
check "-c -target x86_64-pc-qnx is refused" refused -c -target x86_64-pc-qnx b.c -o t.o
check "--target=aarch64-unknown-linux-gnu is refused when linking" refused --target=aarch64-unknown-linux-gnu a.c b.c -o t
check "-Vgcc_ntox86_64 is refused" refused -c -Vgcc_ntox86_64 b.c -o t.o

# The targets that name what the driver builds anyway are taken out, as Rust's cc crate passes them
# (--target=aarch64-unknown-unknown, the LLVM target of aarch64-unknown-qnx, and qcc's -V): in every
# mode, and the output is still a QNX program.
for value in aarch64-unknown-unknown aarch64-unknown-qnx aarch64-unknown-nto-qnx800 aarch64-unknown-nto-qnx8.0.0; do
  check "-c --target=$value is accepted" "$bin/qnx-clang" -c "--target=$value" b.c -o "target-$value.o"
  check "-target $value is accepted when linking" links "target-$value" -target "$value" a.c b.c
done
check "-E --target= is accepted" "$bin/qnx-clang" -E --target=aarch64-unknown-qnx b.c -o target-e.i
check "-Vgcc_ntoaarch64le_cxx is accepted in a compile" "$bin/qnx-clang++" -c -Vgcc_ntoaarch64le_cxx b.c -o v-cxx.o
check "-V12.2.0,gcc_ntoaarch64le is accepted when linking" links v-version -V12.2.0,gcc_ntoaarch64le a.c b.c
# As the cc crate runs it: the target, -V, its own flags, then the source.
check "the cc crate's command line" "$bin/qnx-clang" -O0 -ffunction-sections -fdata-sections -fPIC -g -gdwarf-4 \
  -fno-omit-frame-pointer --target=aarch64-unknown-unknown -Vgcc_ntoaarch64le_cxx -Wall -Wextra -o cc-crate.o -c b.c
same_object() {
  "$bin/qnx-clang" -c b.c -o plain.o && "$bin/qnx-clang" -c --target=aarch64-unknown-qnx -Vgcc_ntoaarch64le b.c -o targeted.o &&
    cmp plain.o targeted.o
}
check "an accepted target changes nothing in the object" same_object
check "an option's value isn't taken for a target" "$bin/qnx-clang" -c -MD -MT -Vgcc_ntox86_64 b.c -o mt-value.o

# What stays unsupported is still refused with a message, before anything is built.
check "-static is refused" refused -static a.c b.c -o t
check "-no-pie is refused" refused -no-pie a.c b.c -o t
check "-flto is refused" refused -flto a.c b.c -o t
check "-shared -static is refused" refused -shared -static b.c -o t

# UBSan: -fsanitize=undefined and its checks are taken, with QNX's libubsan.so.1 as the runtime, or
# none with -fsanitize-trap; the sanitizers that have no runtime for QNX are refused, each saying why.
# Usage: refused_with <message part> <driver arguments...>
refused_with() {
  local want="$1"
  shift
  ! "$bin/qnx-clang" "$@" > refused.log 2>&1 && grep -qF -- "$want" refused.log
}
# Usage: needs <file> <library>: whether the program or library needs <library>.
needs() {
  local dynamic
  dynamic="$("$bin/qnx-readelf" -d "$1")"
  [[ "$dynamic" == *"(NEEDED)"*"[$2]"* ]]
}
# Links, and checks whether the output needs libubsan.so.1, and that every UBSan handler it calls is
# one QNX's libubsan has (none in trap mode). Usage: ubsan_link <output> <yes|no> <driver> <arguments...>
ubsan_link() {
  local output="$1" want="$2" driver="$3" symbol missing="" undefined defined
  shift 3
  "$bin/$driver" "$@" -o "$output" || return 1
  if [[ "$want" == yes ]]; then needs "$output" libubsan.so.1; else ! needs "$output" libubsan.so.1; fi || {
    echo "libubsan.so.1 needed: expected $want"
    "$bin/qnx-readelf" -d "$output" | grep NEEDED
    return 1
  }
  undefined="$("$bin/qnx-nm" -u "$output" | awk '/__ubsan_/ { print $2 }')"
  defined="$("$bin/qnx-nm" -D --defined-only "$sysroot/target/qnx/aarch64le/lib/libubsan.so.1" | awk '{ print $3 }')"
  for symbol in $undefined; do
    [[ $'\n'"$defined"$'\n' == *$'\n'"$symbol"$'\n'* ]] || missing+=" $symbol"
  done
  [[ -z "$missing" ]] || { echo "not in libubsan.so.1:$missing"; return 1; }
  [[ "$want" == yes || -z "$undefined" ]] || { echo "trap mode calls the runtime: $undefined"; return 1; }
}
cat > "$work/ub.c" <<'EOF'
#include <stdlib.h>
static int twice(int x) { return 2 * x; }
int main(int argc, char **argv) {
  int (*f)(int) = twice;            /* an indirect call: what -fsanitize=function checks */
  int table[4] = {1, 2, 3, 4};
  return f(argc) + table[argc + 2] + (atoi(argv[0]) << argc);
}
EOF
cat > "$work/ub.cpp" <<'EOF'
struct Shape { virtual ~Shape() = default; virtual int sides() const = 0; };
struct Square : Shape { int sides() const override { return 4; } };
int main(int argc, char **) { Shape *s = new Square; int n = s->sides() << argc; delete s; return n; }
EOF
check "-fsanitize=undefined links with libubsan.so.1, though the program calls through a pointer" \
  ubsan_link ub-runtime yes qnx-clang -O0 -g -fsanitize=undefined ub.c
check "some of undefined's checks: -fsanitize=signed-integer-overflow,shift" ubsan_link ub-check yes qnx-clang -fsanitize=signed-integer-overflow,shift ub.c
check "-fsanitize=object-size, undefined's from -O1" ubsan_link ub-object-size yes qnx-clang -O2 -fsanitize=object-size "$root/tests/ubcheck.c"
check "checks beyond undefined: -fsanitize=unsigned-integer-overflow,float-divide-by-zero" \
  ubsan_link ub-more yes qnx-clang -fsanitize=unsigned-integer-overflow,float-divide-by-zero "$root/tests/ubcheck.c"
check "-fsanitize-trap=all traps the checks beyond undefined too" ubsan_link ub-more-trap no qnx-clang -O2 \
  -fsanitize=undefined,unsigned-integer-overflow,float-divide-by-zero -fsanitize-trap=all "$root/tests/ubcheck.c"
check "-fsanitize=undefined -fsanitize-trap=all needs no runtime" ubsan_link ub-trap no qnx-clang -fsanitize=undefined -fsanitize-trap=all ub.c
check "-fsanitize-trap alone traps every check" ubsan_link ub-trap-bare no qnx-clang -fsanitize=undefined -fsanitize-trap ub.c
check "-fsanitize-trap=undefined traps -fsanitize=bounds" ubsan_link ub-trap-group no qnx-clang -fsanitize=bounds -fsanitize-trap=undefined ub.c
check "a check left untrapped still needs the runtime" ubsan_link ub-trap-part yes qnx-clang -fsanitize=undefined -fsanitize-trap=signed-integer-overflow ub.c
check "-fno-sanitize-trap= after -fsanitize-trap=all needs the runtime" ubsan_link ub-untrap yes qnx-clang -fsanitize=undefined -fsanitize-trap=all -fno-sanitize-trap=shift ub.c
check "-fno-sanitize=undefined after it: no runtime" ubsan_link ub-off no qnx-clang -fsanitize=undefined -fno-sanitize=undefined ub.c
check "-fsanitize-recover and -fno-sanitize-merge are taken" ubsan_link ub-recover yes qnx-clang -fsanitize=undefined \
  -fno-sanitize-recover=all -fsanitize-recover=signed-integer-overflow -fno-sanitize-merge ub.c
check "qnx-clang++ -fsanitize=undefined, with virtual calls" ubsan_link ub-cpp yes qnx-clang++ -fsanitize=undefined ub.cpp
check "a shared library with -fsanitize=undefined needs the runtime" ubsan_link libub.so yes qnx-clang -shared -fPIC -fsanitize=undefined b.c
nodefault() { "$bin/qnx-clang" -fsanitize=undefined -nodefaultlibs a.c b.c -lc -o ub-nodefault && ! needs ub-nodefault libubsan.so.1; }
check "-nodefaultlibs: no runtime added, as with qcc" nodefault
compiled_object() {
  local undefined
  "$bin/qnx-clang" -c -fsanitize=undefined ub.c -o ub.o || return 1
  undefined="$("$bin/qnx-nm" -u ub.o)"
  [[ "$undefined" == *__ubsan_handle_* && "$undefined" != *function_type_mismatch* ]]
}
check "-c -fsanitize=undefined: an object without the function check" compiled_object
two_step() { "$bin/qnx-clang" -c -fsanitize=undefined ub.c -o ub2.o && ubsan_link ub-two-step yes qnx-clang -fsanitize=undefined ub2.o; }
check "-fsanitize=undefined compiled, then linked" two_step
asan="AddressSanitizer runtime is GCC's, which uses another shadow memory layout than Clang's code"
for sanitizer in address kernel-address hwaddress leak; do
  check "-fsanitize=$sanitizer is refused, with the reason" refused_with "$asan" "-fsanitize=$sanitizer" a.c b.c -o t
done
check "-c -fsanitize=address is refused too, naming qnx-mac run --memcheck" refused_with "Use qnx-mac run --memcheck" -c -fsanitize=address b.c -o t.o
check "-fsanitize=undefined,address is refused" refused_with "-fsanitize=address isn't available" -fsanitize=undefined,address a.c b.c -o t
check "-fsanitize=thread is refused" refused_with "has a ThreadSanitizer runtime for it" -fsanitize=thread a.c b.c -o t
check "-c -fsanitize=memory is refused" refused_with "has a MemorySanitizer runtime for it" -c -fsanitize=memory b.c -o t.o
check "-fsanitize=vptr is refused" refused_with "expects libstdc++'s type information" -fsanitize=vptr a.c b.c -o t
check "-fsanitize=function is refused" refused_with "lacks the handler Clang calls" -fsanitize=function a.c b.c -o t
check "-fsanitize=cfi is refused" refused_with "takes the UBSan checks that have been tried with QNX's libubsan" -fsanitize=cfi a.c b.c -o t
check "-fsanitize=implicit-conversion is refused, as not tried" refused_with "takes the UBSan checks that have been tried with QNX's libubsan" -fsanitize=implicit-conversion a.c b.c -o t
check "-fsanitize-minimal-runtime is refused" refused_with "minimal UBSan runtime" -fsanitize=undefined -fsanitize-minimal-runtime a.c b.c -o t
check "-fsanitize-coverage= is refused" refused -fsanitize-coverage=trace-pc a.c b.c -o t
check "an empty -fsanitize= is refused" refused_with "needs a sanitizer" -fsanitize= a.c b.c -o t
# gcov-style coverage is refused, naming the source-based coverage that qnx-mac offers instead; a
# one-step build leaves no notes file.
gcov="Compile and link with -fprofile-instr-generate -fcoverage-mapping instead"
check "--coverage is refused, naming the flags to use" refused_with "$gcov" --coverage a.c b.c -o t
check "-c --coverage is refused" refused_with "--coverage (gcov-style coverage) isn't supported for QNX" -c --coverage b.c -o t.o
check "-fprofile-arcs is refused" refused_with "$gcov" -fprofile-arcs a.c b.c -o t
check "-c -ftest-coverage is refused" refused_with "$gcov" -c -ftest-coverage b.c -o t.o
no_notes() {
  mkdir -p gcov-one-step && ! (cd gcov-one-step && "$bin/qnx-clang" --coverage ../a.c ../b.c -o prog 2>/dev/null) &&
    [[ -z "$(ls -A gcov-one-step)" ]]
}
check "a one-step --coverage build is refused, writing nothing" no_notes
# A link with -fprofile-instr-generate (or -fprofile-generate, or the flag with a file name) gets the
# profile runtime and -u __llvm_profile_runtime; one without it, or with -fno-profile-instr-generate
# after it, gets neither. A stand-in archive (QNX_MAC_COVERAGE_RUNTIME) is the runtime here, so that
# no runtime is built: it defines the writer, which a binary then has.
"$bin/qnx-clang" -c -x c - -o "$work/stub-runtime.o" <<'EOF'
int __llvm_profile_runtime;
int __llvm_profile_write_file(void) { return 0; }
EOF
"$bin/qnx-ar" rcs "$work/stub-runtime.a" "$work/stub-runtime.o"
export QNX_MAC_COVERAGE_RUNTIME="$work/stub-runtime.a"
# Links <output> with <flags...> and says whether it got the runtime: has_runtime <yes|no> <output> <flags...>
has_runtime() {
  local want="$1" output="$2" log got
  shift 2
  log="$(QNX_MAC_VERBOSE=1 "$bin/qnx-clang" "$@" -o "$output" 2>&1)" || { echo "$log"; return 1; }
  got=no
  grep -q ' T __llvm_profile_write_file$' <<<"$("$bin/qnx-nm" "$output")" && got=yes
  [[ "$log" == *"-u __llvm_profile_runtime $QNX_MAC_COVERAGE_RUNTIME"* ]] || [[ "$got" == no ]] || got=no-u
  [[ "$got" == "$want" ]] || { echo "runtime: $got, wanted $want"; echo "$log"; return 1; }
}
check "-fprofile-instr-generate -fcoverage-mapping, one step: the runtime, with -u __llvm_profile_runtime" \
  has_runtime yes cov-one -fprofile-instr-generate -fcoverage-mapping a.c b.c
compiled_then_linked() {
  "$bin/qnx-clang" -fprofile-instr-generate -fcoverage-mapping -c a.c -o cov-a.o &&
    "$bin/qnx-clang" -fprofile-instr-generate -fcoverage-mapping -c b.c -o cov-b.o &&
    has_runtime yes cov-two -fprofile-instr-generate cov-a.o cov-b.o
}
check "compiled with coverage, then linked with -fprofile-instr-generate: the runtime" compiled_then_linked
check "-shared with -fprofile-instr-generate: its own runtime" has_runtime yes libcov.so -fprofile-instr-generate -fcoverage-mapping -fPIC -shared b.c
check "-fprofile-instr-generate=<file>: the runtime" has_runtime yes cov-file -fprofile-instr-generate=x.profraw a.c b.c
check "-fprofile-generate: the runtime" has_runtime yes cov-ir -fprofile-generate a.c b.c
check "a link without -fprofile-instr-generate: no runtime" has_runtime no cov-none a.c b.c
check "-fno-profile-instr-generate after it: no runtime, and it links" has_runtime no cov-off -fprofile-instr-generate -fno-profile-instr-generate a.c b.c
unset QNX_MAC_COVERAGE_RUNTIME
print_flags_plain() {
  local flags
  flags="$("$bin/qnx-clang" --print-compile-flags)" || return 1
  [[ "$flags" != *sanitize* ]] && ! "$bin/qnx-clang" --print-compile-flags -fsanitize=undefined 2>/dev/null
}
check "--print-compile-flags is unchanged and takes no -fsanitize" print_flags_plain

# QNX_MAC_COMPILER_LAUNCHER, with the fake cache (above).
llvm="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}"
# Runs <driver args...> with the fake cache as the launcher (<launcher> may add its arguments), then
# prints its log. Usage: launched <launcher> <driver> <args...>
launched() {
  local launcher="$1" driver="$2"
  shift 2
  : > "$FAKE_CACHE_LOG"
  QNX_MAC_COMPILER_LAUNCHER="$launcher" "$bin/$driver" "$@" || return 1
  cat "$FAKE_CACHE_LOG"
}
launcher_compile() {
  local log
  log="$(launched "$work/fake-cache" qnx-clang -c b.c -o launched-b.o)" || return 1
  [[ "$(wc -l <<< "$log")" -eq 1 ]] || { echo "compiles launched: $log"; return 1; }
  [[ "$log" == "$llvm/bin/clang --target=aarch64-unknown-none-elf "* ]] || { echo "launched: $log"; return 1; }
  [[ "$log" == *" -isystem $sysroot/target/qnx/usr/include "* ]] || { echo "no SDP headers: $log"; return 1; }
  grep -q 'ELF 64-bit LSB relocatable, ARM aarch64' <<<"$(file -b launched-b.o)"
}
check "QNX_MAC_COMPILER_LAUNCHER: -c runs the launcher with Clang's path and the SDP's headers" launcher_compile
launcher_cxx() {
  local log
  log="$(launched "$work/fake-cache" qnx-clang++ -c -x c++ b.c -o launched-b-cxx.o)" || return 1
  [[ "$log" == "$llvm/bin/clang++ "* && "$log" == *" -isystem $sysroot/target/qnx/usr/include/c++/v1 "* ]] ||
    { echo "launched: $log"; return 1; }
}
check "QNX_MAC_COMPILER_LAUNCHER: qnx-clang++ gives it clang++ and libc++'s headers" launcher_cxx
launcher_one_step() {
  local log
  log="$(launched "$work/fake-cache" qnx-clang a.c b.c -o launched-prog)" || return 1
  [[ "$(wc -l <<< "$log")" -eq 2 ]] || { echo "two compiles wanted: $log"; return 1; }
  [[ "$log" != *ld.lld* ]] || { echo "the link went through the launcher: $log"; return 1; }
  is_qnx_program launched-prog
}
check "QNX_MAC_COMPILER_LAUNCHER: a one-step build launches each compile, not the link" launcher_one_step
launcher_arguments() {
  local log
  log="$(launched "$work/fake-cache --tag=qnx" qnx-clang -c b.c -o launched-tag.o)" || return 1
  [[ "$log" == "--tag=qnx $llvm/bin/clang "* ]] || { echo "launched: $log"; return 1; }
}
check "QNX_MAC_COMPILER_LAUNCHER: a command with arguments" launcher_arguments
launcher_questions() {
  local log
  log="$(launched "$work/fake-cache" qnx-clang --version)" || return 1
  log+="$(launched "$work/fake-cache" qnx-clang --print-compile-flags)" || return 1
  [[ "$log" != *"$llvm/bin/clang"* ]] || { echo "launched: $log"; return 1; }
}
check "QNX_MAC_COMPILER_LAUNCHER: --version and --print-compile-flags run without it" launcher_questions
launcher_blank() {
  : > "$FAKE_CACHE_LOG"
  QNX_MAC_COMPILER_LAUNCHER="  " "$bin/qnx-clang" -c b.c -o launched-blank.o && [[ ! -s "$FAKE_CACHE_LOG" ]]
}
check "QNX_MAC_COMPILER_LAUNCHER of spaces: no launcher" launcher_blank
launcher_missing() {
  local out
  rm -f launched-missing.o
  if out="$(QNX_MAC_COMPILER_LAUNCHER=qnx-mac-no-such-cache "$bin/qnx-clang" -c b.c -o launched-missing.o 2>&1)"; then
    echo "a missing launcher compiled"
    return 1
  fi
  [[ "$out" == *"QNX_MAC_COMPILER_LAUNCHER names qnx-mac-no-such-cache, which isn't a command"* && ! -e launched-missing.o ]] ||
    { echo "$out"; return 1; }
}
check "QNX_MAC_COMPILER_LAUNCHER that isn't installed: an error, nothing compiled" launcher_missing
# A compile that writes a file the cache wouldn't give back runs without the launcher: a -gsplit-dwarf
# .dwo that -dumpdir places (ccache looks for it at the object's name), in a one-step build too, which
# has a -dumpdir of the driver's, and -fsave-optimization-record's .opt.yaml. Other compiles keep it.
launcher_uncached() {
  local log out
  log="$(launched "$work/fake-cache" qnx-clang -g -gsplit-dwarf a.c b.c -o unlaunched-split)" &&
    log+="$(launched "$work/fake-cache" qnx-clang -c -gsplit-dwarf -dumpdir unlaunched- b.c -o unlaunched.o)" &&
    log+="$(launched "$work/fake-cache" qnx-clang -c -fsave-optimization-record b.c -o unlaunched-yaml.o)" &&
    log+="$(launched "$work/fake-cache" qnx-clang -c -foptimization-record-file=unlaunched.yaml b.c \
      -o unlaunched-yaml.o)" || return 1
  [[ -z "$log" ]] || { echo "launched: $log"; return 1; }
  log="$(launched "$work/fake-cache" qnx-clang -c -gsplit-dwarf b.c -o launched-split.o)" &&
    log+=$'\n'"$(launched "$work/fake-cache" qnx-clang -gsplit-dwarf -gno-split-dwarf b.c a.c -o launched-nosplit)" &&
    log+=$'\n'"$(launched "$work/fake-cache" qnx-clang -gsplit-dwarf=single -dumpdir x- -c b.c -o launched-single.o)" &&
    log+=$'\n'"$(launched "$work/fake-cache" qnx-clang -fsave-optimization-record -fno-save-optimization-record \
      -c b.c -o launched-noyaml.o)" || return 1
  [[ "$(grep -c . <<< "$log")" -eq 5 ]] || { echo "five compiles launched wanted: $log"; return 1; }
  out="$(QNX_MAC_VERBOSE=1 QNX_MAC_COMPILER_LAUNCHER="$work/fake-cache" "$bin/qnx-clang" -c -gsplit-dwarf \
    -dumpdir unlaunched- b.c -o unlaunched.o 2>&1)" || { echo "$out"; return 1; }
  [[ "$out" == *"qnx-clang: compiling without QNX_MAC_COMPILER_LAUNCHER: a cache wouldn't give back the files of -gsplit-dwarf with -dumpdir"* ]] ||
    { echo "no note with QNX_MAC_VERBOSE=1: $out"; return 1; }
}
check "QNX_MAC_COMPILER_LAUNCHER: a compile whose .dwo or .opt.yaml a cache can't give back runs without it" \
  launcher_uncached
# A compile with debug information through a launcher names its directory as an option, so that a
# cache that doesn't hash the directory (ccache's hash_dir off) can't give one checkout another's
# objects, whose debug information names the other's directory. Not without debug information,
# whose objects checkouts may share, nor without a launcher; a user's own option, after it, wins.
launcher_compilation_dir() {
  local log
  log="$(launched "$work/fake-cache" qnx-clang -c -g b.c -o dir-g.o)" || return 1
  [[ "$log" == *" -fdebug-compilation-dir=$PWD "* ]] || { echo "-g: $log"; return 1; }
  log="$(launched "$work/fake-cache" qnx-clang -g a.c b.c -o dir-one-step)" || return 1
  [[ "$(grep -c -- " -fdebug-compilation-dir=$PWD " <<< "$log")" -eq 2 ]] || { echo "one step: $log"; return 1; }
  log="$(launched "$work/fake-cache" qnx-clang -c -gline-tables-only b.c -o dir-lines.o)" || return 1
  [[ "$log" == *" -fdebug-compilation-dir=$PWD "* ]] || { echo "-gline-tables-only: $log"; return 1; }
  log="$(launched "$work/fake-cache" qnx-clang -c -gdwarf-4 -fdebug-compilation-dir=/mine b.c -o dir-mine.o)" ||
    return 1
  [[ "$log" == *" -fdebug-compilation-dir=$PWD "*" -fdebug-compilation-dir=/mine "* ]] || { echo "the user's: $log"; return 1; }
  log="$(launched "$work/fake-cache" qnx-clang -c b.c -o dir-none.o)" &&
    log+="$(launched "$work/fake-cache" qnx-clang -c -g -g0 b.c -o dir-g0.o)" || return 1
  [[ "$log" != *-fdebug-compilation-dir* ]] || { echo "no debug information: $log"; return 1; }
  log="$(QNX_MAC_VERBOSE=1 "$bin/qnx-clang" -g a.c b.c -o dir-unlaunched 2>&1)" || { echo "$log"; return 1; }
  [[ "$log" != *-fdebug-compilation-dir* ]] || { echo "no launcher: $log"; return 1; }
}
check "QNX_MAC_COMPILER_LAUNCHER: a compile with debug information names its directory" launcher_compilation_dir
# The same program built in two checkouts with ccache sharing objects between them (base_dir, and
# hash_dir off): the second's debug information names its own directory, not the first's.
ccache_checkouts() {
  local checkout dirs=""
  use_launcher ccache
  export CCACHE_BASEDIR="$work/checkouts" CCACHE_NOHASHDIR=1
  for checkout in first second; do
    mkdir -p "checkouts/$checkout/build" && cp a.c b.c "checkouts/$checkout/" &&
      (cd "checkouts/$checkout/build" && "$bin/qnx-clang" -g -c ../a.c -o a.o && "$bin/qnx-clang" -g -c ../b.c -o b.o &&
        "$bin/qnx-clang" a.o b.o -o prog) || return 1
  done
  dirs="$("$llvm/bin/llvm-dwarfdump" --debug-info checkouts/second/build/prog |
    sed -n 's/.*DW_AT_comp_dir[[:space:]]*("\(.*\)")/\1/p' | grep -F "$work" | sort -u)"
  [[ "$dirs" == "$PWD/checkouts/second/build" ]] || { echo "the second checkout's program names: $dirs"; return 1; }
}
case " $launcher_modes " in
  *" ccache "*) check "ccache, two checkouts sharing objects: each program names its own directory" ccache_checkouts ;;
esac
# ccache, in the test's cache, serves the second of two one-step builds, so that the checks in its
# mode above test what it gives back.
ccache_serves() {
  local stats hits
  use_launcher ccache
  ccache -z > /dev/null && links ccache-served a.c b.c && links ccache-served a.c b.c || return 1
  stats="$(ccache --print-stats)" || return 1
  hits="$(awk -F '\t' '$1 == "direct_cache_hit" || $1 == "preprocessed_cache_hit" { n += $2 } END { print n + 0 }' \
    <<< "$stats")"
  [[ "$hits" -eq 2 ]] || { echo "ccache hits: $hits, wanted 2"; printf '%s\n' "$stats"; return 1; }
}
case " $launcher_modes " in
  *" ccache "*) check "ccache serves the second build's compiles from its cache" ccache_serves ;;
esac
unset FAKE_CACHE_LOG

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "driver-args: FAILED ${#failed[@]} of $((passed + ${#failed[@]}))"
  exit 1
fi
echo "driver-args: PASS ($passed checks)"
