#!/bin/bash
# Compare the type, size, alignment and ABI macros that qnx-clang and qnx-clang++ predefine with the
# ones qcc's GCC predefines, for C and C++. Runs qcc in the tools container.
# Exits 0 when every macro that defines the ABI matches.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

# Macros that decide the ABI: type names, sizes and widths, byte order, char and wchar_t signedness,
# long double format, alignment, atomics, PIE, and the QNX and language macros.
pattern='^#define __(SIZEOF_|[A-Z0-9_]*_TYPE__|(INT|LONG|SHRT|WCHAR|WINT|SIZE|PTRDIFF|INTMAX|INTPTR|SIG_ATOMIC)[A-Z0-9_]*_WIDTH__|BYTE_ORDER__|CHAR_UNSIGNED__|BIGGEST_ALIGNMENT__|LDBL_|WCHAR_M|WINT_M|PIE__|pie__|PIC__|pic__|ELF__|ARM_PCS|AARCH64_CMODEL|GCC_ATOMIC_|GCC_HAVE_SYNC|STDC_HOSTED__|CHAR_BIT__|ORDER_|unix|QNX|LITTLEENDIAN|LANGUAGE_C|_LANGUAGE_C|EXCEPTIONS|GXX_RTTI|cpp_exceptions|cpp_rtti|DEPRECATED)'

# GCC and Clang spell some identical types and values differently. GCC also defines
# __*_IS_IEC_60559__, which Clang lacks; the format itself is checked by the other __LDBL_ macros.
normalize() {
  tr -d '\r' | sed 's/__LLONG_WIDTH__/__LONG_LONG_WIDTH__/' | grep -E "$pattern" | grep -v '_IS_IEC_60559__' |
    sed -E 's/short unsigned int/unsigned short/; s/short int/short/; s/0xffffffffU/4294967295U/; s/0x7fffffff/2147483647/' |
    LC_ALL=C sort
}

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
  if diff -q "$workdir/q" "$workdir/k" >/dev/null; then
    echo "abi-check: ok $lang ($count macros match qcc)"
  else
    echo "abi-check: FAIL $lang (< qcc, > qnx-clang)"
    diff "$workdir/q" "$workdir/k" | grep '^[<>]' || true
    status=1
  fi
done
exit $status
