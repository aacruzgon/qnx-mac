#!/bin/bash
# Build the tests/gonogo programs natively with qnx-mac, run each on QNX 8.0 in QEMU with `qnx-mac
# run`, and exit 0 only if every check passes. Each run boots QNX, about 30 seconds.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests"
mkdir -p "$out"

"$root/bin/qnx-mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/gonogo.c" -o "$out/gonogo-c" -lm
"$root/bin/qnx-mac" build -std=gnu++17 -D_QNX_SOURCE -O2 -Wall -Wextra "$root/tests/gonogo.cpp" -o "$out/gonogo-cpp"

# Shared libraries, built both ways CMake and Makefiles do: -shared with a source, and from -fPIC
# objects. The libraries are installed next to the program with --file.
build_shared() {
  local suffix="$1" driver="$2" source="$3" std="$4" extra=("${@:5}")
  local flags=(-std="$std" -O2 -Wall -Wextra ${extra[@]+"${extra[@]}"})
  "$root/bin/$driver" "${flags[@]}" -shared -DGONOGO_LIBRARY "$source" \
    -Wl,-soname,"libgonogo-shared-$suffix.so.1" -o "$out/libgonogo-shared-$suffix.so.1"
  "$root/bin/$driver" "${flags[@]}" -fPIC -DGONOGO_PLUGIN -c "$source" -o "$out/plugin-$suffix.o"
  "$root/bin/$driver" -shared "$out/plugin-$suffix.o" "$out/libgonogo-shared-$suffix.so.1" \
    -o "$out/libgonogo-plugin-$suffix.so"
  "$root/bin/$driver" "${flags[@]}" "$source" "$out/libgonogo-shared-$suffix.so.1" -o "$out/gonogo-shared-$suffix"
}
build_shared c qnx-clang "$root/tests/gonogo-shared.c" gnu17
build_shared cpp qnx-clang++ "$root/tests/gonogo-shared.cpp" gnu++17 -D_QNX_SOURCE

failed=()
for program in gonogo-c gonogo-cpp; do
  if ! "$root/bin/qnx-mac" run "$out/$program"; then
    failed+=("$program")
  fi
done

for suffix in c cpp; do
  if ! "$root/bin/qnx-mac" run --file "$out/libgonogo-shared-$suffix.so.1" \
    --file "$out/libgonogo-plugin-$suffix.so" "$out/gonogo-shared-$suffix"; then
    failed+=("gonogo-shared-$suffix")
  fi
done

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "target-tests: FAILED ${failed[*]}"
  exit 1
fi
echo "target-tests: PASS"
