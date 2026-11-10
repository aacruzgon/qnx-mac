#!/bin/bash
# Runs in the tools container, started by `qnx-mac setup`, with the Mac's target-files directory
# mounted at /out. Copies only what native compiling and linking needs: the target headers, the
# aarch64le target libraries, and GCC's aarch64 startup objects and runtime archives.
set -euo pipefail
# shellcheck disable=SC1091
source "$HOME/qnx800/qnxsdp-env.sh" >/dev/null

gcc_dirs=("$QNX_HOST"/usr/lib/gcc/aarch64-unknown-nto-qnx8.0.0/*)
gcc_dir="${gcc_dirs[0]}"
sources=("$QNX_TARGET/usr/include" "$QNX_TARGET/aarch64le/lib" "$QNX_TARGET/aarch64le/usr/lib")

# macOS file systems are usually case-insensitive, so names that differ only in case would collide.
collisions="$(find "${sources[@]}" | tr '[:upper:]' '[:lower:]' | sort | uniq -d)"
if [[ -n "$collisions" ]]; then
  echo "warning: these paths differ only in case and collide on a case-insensitive disk:" >&2
  printf '%s\n' "$collisions" | head -20 >&2
fi

mkdir -p /out/target/qnx/usr /out/target/qnx/aarch64le/usr /out/target/qnx/etc /out/gcc
rsync -a --delete --no-owner --no-group "$QNX_TARGET/usr/include" /out/target/qnx/usr/
rsync -a --delete --no-owner --no-group "$QNX_TARGET/aarch64le/lib" /out/target/qnx/aarch64le/
rsync -a --delete --no-owner --no-group "$QNX_TARGET/aarch64le/usr/lib" /out/target/qnx/aarch64le/usr/
cp -p "$QNX_TARGET/etc/qversion" /out/target/qnx/etc/
cp -p "$gcc_dir"/crtbegin.o "$gcc_dir"/crtend.o "$gcc_dir"/libgcc.a "$gcc_dir"/libgcc_eh.a /out/gcc/

echo "copied QNX $(cat "$QNX_TARGET/etc/qversion") target files, $(du -sh /out | cut -f1)"
