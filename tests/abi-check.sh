#!/bin/bash
# Compare the type, size, alignment, architecture and other ABI macros that qnx-clang and
# qnx-clang++ predefine with the ones qcc's GCC predefines, for C and C++. Runs qcc in the tools
# container. Exits 0 when every macro that defines the ABI matches.
set -euo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"
workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

# Macros that decide the ABI: type names, sizes and widths, byte order, char and wchar_t signedness,
# long double format, alignment, atomics, PIE, enum size, target architecture and features, the
# default language standard, and the QNX and language macros.
pattern='^#define __(STDC_VERSION__|cplusplus |STDCPP_DEFAULT_NEW_ALIGNMENT__|ARM_SIZEOF_|ARM_FEATURE_|ARM_ARCH |ARM_ARCH_ISA|ARM_NEON |ARM_FP |ARM_FP16_|SIZEOF_|[A-Z0-9_]*_TYPE__|(INT|LONG|SHRT|WCHAR|WINT|SIZE|PTRDIFF|INTMAX|INTPTR|SIG_ATOMIC)[A-Z0-9_]*_WIDTH__|BYTE_ORDER__|CHAR_UNSIGNED__|BIGGEST_ALIGNMENT__|LDBL_|WCHAR_M|WINT_M|PIE__|pie__|PIC__|pic__|ELF__|ARM_PCS|AARCH64_CMODEL|GCC_ATOMIC_|GCC_HAVE_SYNC|STDC_HOSTED__|CHAR_BIT__|ORDER_|unix|QNX|LITTLEENDIAN|LANGUAGE_C|_LANGUAGE_C|EXCEPTIONS|GXX_RTTI|cpp_exceptions|cpp_rtti|DEPRECATED)'

# GCC and Clang spell some identical types and values differently (__ARM_FP is 14 or 0xE). GCC also
# defines __*_IS_IEC_60559__, which Clang lacks; the format itself is checked by the other __LDBL_
# macros. Clang also names three features of the base architecture that GCC leaves implicit.
# grep exits 1 when nothing matches; the count check below reports that.
normalize() (
  set +o pipefail
  tr -d '\r' | sed 's/__LLONG_WIDTH__/__LONG_LONG_WIDTH__/' | grep -E "$pattern" | grep -v '_IS_IEC_60559__' |
    grep -v -E '^#define __ARM_FEATURE_(DIRECTED_ROUNDING|DIV|LDREX) ' |
    sed -E 's/short unsigned int/unsigned short/; s/short int/short/; s/0xffffffffU/4294967295U/; s/0x7fffffff/2147483647/' |
    sed -E -e 's/^(#define __ARM_FP) 0xE$/\1 14/' \
      -e 's/^(#define __STDCPP_DEFAULT_NEW_ALIGNMENT__ [0-9]+)UL$/\1/' |
    LC_ALL=C sort
)

: > "$workdir/empty.c"
cp "$workdir/empty.c" "$workdir/empty.cpp"
(
  cd "$workdir"
  "$root/bin/qnx-mac" container qcc -Vgcc_ntoaarch64le -E -dM empty.c </dev/null > qcc-c.txt
  "$root/bin/qnx-mac" container q++ -Vgcc_ntoaarch64le_cxx -E -dM empty.cpp </dev/null > qcc-c++.txt
)
"$root/bin/qnx-clang" -E -dM -x c "$workdir/empty.c" > "$workdir/clang-c.txt"
"$root/bin/qnx-clang++" -E -dM -x c++ "$workdir/empty.cpp" > "$workdir/clang-c++.txt"

status=0
for lang in c c++; do
  normalize < "$workdir/qcc-$lang.txt" > "$workdir/q"
  normalize < "$workdir/clang-$lang.txt" > "$workdir/k"
  count="$(wc -l < "$workdir/q" | tr -d ' ')"
  if [[ "$count" -lt 100 ]]; then
    echo "abi-check: FAIL $lang (qcc gave only $count of the macros checked; expected at least 100)"
    status=1
    continue
  fi
  if diff -q "$workdir/q" "$workdir/k" >/dev/null; then
    echo "abi-check: ok $lang ($count macros match qcc)"
  else
    echo "abi-check: FAIL $lang (< qcc, > qnx-clang)"
    diff "$workdir/q" "$workdir/k" | grep '^[<>]' || true
    status=1
  fi
done

# The position-independence and code-model macros, which depend on -shared and on the last of
# -fpic, -fPIC, -fpie, -fPIE and their -fno- forms: GCC leaves out __AARCH64_CMODEL_SMALL__ with
# -fpic or -fpie. CMake compiles a shared library's objects with -fPIC and links with -shared.
pic_options=("-shared" "-shared -fPIC" "-shared -fpic" "-shared -fPIE" "-shared -fno-pic" "-shared -fno-pie"
  "-fpic" "-fPIC" "-fpie" "-fPIC -fpic" "-fpic -fPIE" "-fpic -fno-pie" "-fno-pic" "-mcmodel=small -fpic"
  "-mcmodel=tiny" "-mcmodel=tiny -fpic")
printf '%s\n' "${pic_options[@]}" > "$workdir/pic-options.txt"
# The macros for each line of pic-options.txt, one line each, for qcc in the container and for
# qnx-clang here. The options are split into words on purpose.
cat > "$workdir/pic-macros.sh" <<'EOF'
while IFS= read -r options; do
  printf '%s|' "$options"
  "$@" $options -E -dM empty.c 2>&1 | grep -E '^#define (__AARCH64_CMODEL_[A-Z_]*__|__PIC__|__pic__|__PIE__|__pie__|PIC) ' |
    LC_ALL=C sort | tr '\n' ' '
  echo
done < pic-options.txt
EOF
(
  cd "$workdir"
  "$root/bin/qnx-mac" container sh pic-macros.sh qcc -Vgcc_ntoaarch64le </dev/null > qcc-pic.txt
  sh pic-macros.sh "$root/bin/qnx-clang" > clang-pic.txt
)
count="$(grep -c 'CMODEL' "$workdir/qcc-pic.txt" || true)"
if [[ "$(wc -l < "$workdir/qcc-pic.txt" | tr -d ' ')" == "${#pic_options[@]}" && "$count" -ge 3 ]] &&
  diff -q "$workdir/qcc-pic.txt" "$workdir/clang-pic.txt" >/dev/null; then
  echo "abi-check: ok position-independence and code-model macros match qcc for ${#pic_options[@]} option sets"
else
  echo "abi-check: FAIL position-independence and code-model macros (< qcc, > qnx-clang)"
  diff "$workdir/qcc-pic.txt" "$workdir/clang-pic.txt" | grep '^[<>]' || true
  status=1
fi

# The headers qnx-mac replaces or wraps add the same macros as qcc's: qnx-mac's must not leave helper
# macros behind or change a predefined one. <atomic.h> includes qnx-mac's <aarch64/atomic.h>; every
# <setjmp.h> goes through qnx-mac's, and in C++ <csetjmp> also #undefs longjmp. <csetjmp> is compared
# after <cstddef>, so that libc++'s configuration macros, which differ between GCC and Clang, are in
# both sides' baseline.
added_macros() {
  LC_ALL=C comm -13 <(LC_ALL=C sort "$1") <(LC_ALL=C sort "$2") | awk '{print $2}' | sed 's/(.*//' | LC_ALL=C sort
}
# header_macros <file name> <label> <c or cpp> <minimum> <baseline lines> <lines>: one case.
header_macros() {
  local name="$1" label="$2" ext="$3" minimum="$4" qcc_driver=(qcc -Vgcc_ntoaarch64le) driver=qnx-clang
  printf '%b' "$5" > "$workdir/$name-base.$ext"
  printf '%b' "$5$6" > "$workdir/$name.$ext"
  if [[ "$ext" == cpp ]]; then
    qcc_driver=(q++ -Vgcc_ntoaarch64le_cxx)
    driver=qnx-clang++
  fi
  (
    cd "$workdir"
    "$root/bin/qnx-mac" container "${qcc_driver[@]}" -E -dM "$name-base.$ext" </dev/null > "qcc-$name-base.txt"
    "$root/bin/qnx-mac" container "${qcc_driver[@]}" -E -dM "$name.$ext" </dev/null > "qcc-$name.txt"
  )
  "$root/bin/$driver" -E -dM "$workdir/$name-base.$ext" > "$workdir/clang-$name-base.txt"
  "$root/bin/$driver" -E -dM "$workdir/$name.$ext" > "$workdir/clang-$name.txt"
  added_macros "$workdir/qcc-$name-base.txt" "$workdir/qcc-$name.txt" > "$workdir/q"
  added_macros "$workdir/clang-$name-base.txt" "$workdir/clang-$name.txt" > "$workdir/k"
  count="$(wc -l < "$workdir/q" | tr -d ' ')"
  if [[ "$count" -ge "$minimum" ]] && diff -q "$workdir/q" "$workdir/k" >/dev/null; then
    echo "abi-check: ok $label adds the same $count macros as qcc"
  else
    echo "abi-check: FAIL $label macro names (< qcc, > qnx-clang, $count added)"
    diff "$workdir/q" "$workdir/k" | grep '^[<>]' || true
    status=1
  fi
}
header_macros atomic "<atomic.h>" c 2 '' '#include <atomic.h>\n'
header_macros setjmp-c "<setjmp.h>" c 5 '' '#include <setjmp.h>\n'
header_macros setjmp-cpp "<setjmp.h> (C++)" cpp 5 '' '#include <setjmp.h>\n'
header_macros csetjmp "<csetjmp>" cpp 3 '#include <cstddef>\n' '#include <csetjmp>\n'
exit $status
