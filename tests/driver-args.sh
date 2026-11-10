#!/bin/bash
# Check how qnx-clang, qnx-clang++ and the qnx- binary tools handle the command lines that build
# systems use. Runs on the Mac only: it needs LLVM and the target files from `qnx-mac setup`, but no
# QNX target. Exits 0 when every check passes.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
bin="$root/bin"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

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

# A QNX aarch64le executable, as lld writes it.
is_qnx_program() {
  file -b "$1" | grep -q 'ELF 64-bit LSB pie executable, ARM aarch64'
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
    "$bin/qnx-nm" libb.a | grep -q ' T b$' &&
    "$bin/qnx-clang" a.c -L. -lb -o static-lib && is_qnx_program static-lib &&
    "$bin/qnx-strip" static-lib && ! "$bin/qnx-readelf" -S static-lib | grep -q '\.symtab'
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
  "$bin/qnx-clang" -E -dM @flags.rsp -x c /dev/null | grep -qx '#define GREETING "a b"'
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
  mkdir -p deps &&
    "$bin/qnx-clang" -MMD a.c dep.c -o deps/prog.elf &&
    grep -qx 'deps/prog.elf: a.c' deps/prog.d && grep -qx 'deps/prog.elf: dep.c dep.h' deps/prog.d
}
check "-MMD writes <output>.d" dependency_file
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

# The SDP's headers come first, libc++'s before the C library's, and Clang's own (stddef.h,
# arm_neon.h) last; nothing from the Mac.
search_order() {
  local list
  list="$("$bin/qnx-clang++" -E -v -x c++ /dev/null -o /dev/null 2>&1 |
    sed -n '/^#include <...> search starts here:$/,/^End of search list\.$/p' | sed '1d;$d;s/^ //')"
  printf '%s\n' "$list"
  [[ "$(sed -n 1p <<< "$list")" == */target/qnx/usr/include/c++/v1 &&
    "$(sed -n 2p <<< "$list")" == */target/qnx/usr/include &&
    "$(sed -n 3p <<< "$list")" == */lib/clang/*/include &&
    "$(wc -l <<< "$list" | tr -d ' ')" == 3 ]]
}
check "include search order: libc++, the SDP, Clang's own headers" search_order

# Options that change the target are refused in every mode.
refused() {
  ! "$bin/qnx-clang" "$@" > refused.log 2>&1 && grep -q 'is not supported' refused.log
}
check "-c --target=aarch64-linux-gnu is refused" refused -c --target=aarch64-linux-gnu b.c -o t.o
check "-E -target aarch64-linux-gnu is refused" refused -E -target aarch64-linux-gnu b.c
check "-arch arm64 is refused when linking" refused -arch arm64 a.c b.c -o t

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "driver-args: FAILED ${#failed[@]} of $((passed + ${#failed[@]}))"
  exit 1
fi
echo "driver-args: PASS ($passed checks)"
