#!/bin/bash
# Builds compiler-rt's profile runtime (libclang_rt.profile.a) for QNX 8.0 aarch64le with qnx-clang,
# from the llvm-project sources at the tag of Homebrew's Clang, with qnx-profile-runtime.patch.
# A spike for docs/design/coverage.md, not part of qnx-mac.
#
# Usage: build-runtime.sh [<work directory>]
#
# The work directory (default: build/coverage at the repository's root) gets the sparse checkout
# (llvm-project/, about 30 MB), the patched copy (src/) and the result (runtime/). Nothing goes
# outside it. The result is built from LLVM's sources and links against the SDP's headers, so it
# never goes into a repository.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../../.." && pwd)"
work="${1:-$root/build/coverage}"
llvm="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}"

die() { echo "build-runtime.sh: $*" >&2; exit 1; }

version_line="$("$llvm/bin/clang" --version | head -1)"
version="$(printf '%s\n' "$version_line" | sed -n 's/.*clang version \([0-9][0-9.]*\).*/\1/p')"
[[ -n "$version" ]] || die "can't read Clang's version from: $version_line"
tag="llvmorg-$version"

mkdir -p "$work"
src_tree="$work/llvm-project"
if [[ ! -d "$src_tree/.git" ]]; then
  echo "Fetching compiler-rt/lib/profile at $tag" >&2
  git clone --quiet --depth 1 --filter=blob:none --sparse --branch "$tag" \
    https://github.com/llvm/llvm-project.git "$src_tree"
  git -C "$src_tree" sparse-checkout set --no-cone \
    /compiler-rt/lib/profile /compiler-rt/include/profile /compiler-rt/LICENSE.TXT
fi
have="$(git -C "$src_tree" describe --tags --exact-match 2> /dev/null || true)"
[[ "$have" == "$tag" ]] || die "$src_tree is at ${have:-an unknown commit}, not $tag; remove it to fetch again"

src="$work/src"
rm -rf "$src"
mkdir -p "$src/compiler-rt/lib" "$src/compiler-rt/include"
cp -R "$src_tree/compiler-rt/lib/profile" "$src/compiler-rt/lib/"
cp -R "$src_tree/compiler-rt/include/profile" "$src/compiler-rt/include/"
(cd "$src" && patch -s -p1 < "$here/qnx-profile-runtime.patch")

out="$work/runtime"
rm -rf "$out"
mkdir -p "$out/obj"
# The flags compiler-rt's CMake gives the profile library on a Unix target with these checks true
# (atomics, fcntl locks, uname); QNX has flock() too, but fcntl locks come first.
flags=(-c -O2 -fPIC -fno-exceptions -fno-rtti -Wno-pedantic -Wno-unknown-warning-option
  -DCOMPILER_RT_HAS_ATOMICS=1 -DCOMPILER_RT_HAS_FCNTL_LCK=1 -DCOMPILER_RT_HAS_UNAME=1
  -I "$src/compiler-rt/lib" -I "$src/compiler-rt/include")
started="$(date +%s)"
for file in "$src"/compiler-rt/lib/profile/*.c "$src/compiler-rt/lib/profile/InstrProfilingRuntime.cpp"; do
  base="$(basename "$file")"
  case "$base" in
    *Windows* | *ROCm*) continue ;;
  esac
  driver="$root/bin/qnx-clang"
  [[ "$base" == *.cpp ]] && driver="$root/bin/qnx-clang++"
  "$driver" "${flags[@]}" "$file" -o "$out/obj/${base%.*}.o"
done
"$root/bin/qnx-ar" rcs "$out/libclang_rt.profile.a" "$out"/obj/*.o
cp "$src_tree/compiler-rt/LICENSE.TXT" "$out/LICENSE.TXT"
printf '%s\n' "$tag" > "$out/VERSION"
echo "Built $out/libclang_rt.profile.a ($(wc -c < "$out/libclang_rt.profile.a" | tr -d ' ') bytes) from $tag in $(($(date +%s) - started))s" >&2
