#!/bin/bash
# Build tests/gonogo.c and tests/gonogo.cpp natively with qnx-mac, run each on QNX 8.0 in QEMU with
# `qnx-mac run`, and exit 0 only if every check passes. Each run boots QNX, so this takes about a
# minute.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests"
mkdir -p "$out"

"$root/bin/qnx-mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/gonogo.c" -o "$out/gonogo-c" -lm
"$root/bin/qnx-mac" build -std=gnu++17 -D_QNX_SOURCE -O2 -Wall -Wextra "$root/tests/gonogo.cpp" -o "$out/gonogo-cpp"

failed=()
for program in gonogo-c gonogo-cpp; do
  if ! "$root/bin/qnx-mac" run "$out/$program"; then
    failed+=("$program")
  fi
done

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "target-tests: FAILED ${failed[*]}"
  exit 1
fi
echo "target-tests: PASS"
