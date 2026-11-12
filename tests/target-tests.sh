#!/bin/bash
# Build the tests/gonogo programs natively with qnx-mac, run each on QNX 8.0 in QEMU with `qnx-mac
# run`, check that a program has sockets, run the CMake and Rust projects on QNX (tests/cmake.sh and
# tests/cargo.sh with --target), and exit 0 only if every check passes. Passes with or
# without a persistent VM (`qnx-mac vm start`), which makes it much faster.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests"
mkdir -p "$out"

"$root/bin/qnx-mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/gonogo.c" -o "$out/gonogo-c" -lm
"$root/bin/qnx-mac" build -std=gnu++17 -D_QNX_SOURCE -O2 -Wall -Wextra "$root/tests/gonogo.cpp" -o "$out/gonogo-cpp"
"$root/bin/qnx-mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/sockets.c" -o "$out/sockets" -lsocket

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

# <atomic.h>: the same program built by qnx-clang (as C and as C++) and by qcc, compared on QNX.
"$root/bin/qnx-clang" -std=gnu17 -O2 -Wall -Wextra "$root/tests/gonogo-atomic.c" -o "$out/gonogo-atomic-c"
"$root/bin/qnx-clang++" -std=gnu++17 -D_QNX_SOURCE -O2 -Wall -Wextra -x c++ "$root/tests/gonogo-atomic.c" \
  -o "$out/gonogo-atomic-cpp"
(cd "$root" && bin/qnx-mac container qcc -Vgcc_ntoaarch64le -std=gnu17 -O2 -Wall -Wextra tests/gonogo-atomic.c \
  -o build/tests/gonogo-atomic-qcc)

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

if ! /bin/bash "$root/tests/cmake.sh" --target; then
  failed+=("cmake")
fi

# Rust: the project in tests/rust, built with qnx-mac cargo and run and tested on QNX. Skipped without
# a Rust toolchain that has rust-src.
if ! /bin/bash "$root/tests/cargo.sh" --target; then
  failed+=("cargo")
fi

# Each build's results must pass its own checks and match qcc's line for line.
for program in gonogo-atomic-c gonogo-atomic-cpp gonogo-atomic-qcc; do
  if ! "$root/bin/qnx-mac" run "$out/$program" | tee "$out/$program.out"; then
    failed+=("$program")
  fi
done
grep '^atomic-table:' "$out/gonogo-atomic-qcc.out" > "$out/atomic-table-qcc" || true
qcc_results="$(wc -l < "$out/atomic-table-qcc" | tr -d ' ')"
for program in gonogo-atomic-c gonogo-atomic-cpp; do
  grep '^atomic-table:' "$out/$program.out" > "$out/atomic-table-$program" || true
  if [[ "$qcc_results" -ge 500 ]] && diff "$out/atomic-table-qcc" "$out/atomic-table-$program" >/dev/null; then
    echo "target-tests: ok $program results match qcc ($qcc_results lines)"
  else
    echo "target-tests: FAIL $program results differ from qcc ($qcc_results lines)"
    failed+=("$program-versus-qcc")
  fi
done

# A listener on the Mac that sockets.c must not be able to reach from QNX. It accepts connections on
# every interface, so that a VM with an open network would get through.
listener_port="$out/listener-port"
rm -f "$listener_port"
perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 5, LocalAddr => "0.0.0.0", LocalPort => 0) or die $!;
  open(my $f, ">", $ARGV[0]) or die $!; print $f $s->sockport, "\n"; close $f; while (my $c = $s->accept) { close $c }' \
  "$listener_port" &
listener=$!
trap 'kill "$listener" 2>/dev/null || true' EXIT
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [[ -s "$listener_port" ]] && break
  sleep 0.2
done
if ! "$root/bin/qnx-mac" run "$out/sockets" "$(cat "$listener_port")"; then
  failed+=(sockets)
fi

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "target-tests: FAILED ${failed[*]}"
  exit 1
fi
echo "target-tests: PASS"
