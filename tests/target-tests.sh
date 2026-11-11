#!/bin/bash
# Build tests/gonogo.c and tests/gonogo.cpp natively with qnx-mac, run each on QNX 8.0 in QEMU with
# `qnx-mac run`, check that a program has sockets, and exit 0 only if every check passes.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/build/tests"
mkdir -p "$out"

"$root/bin/qnx-mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/gonogo.c" -o "$out/gonogo-c" -lm
"$root/bin/qnx-mac" build -std=gnu++17 -D_QNX_SOURCE -O2 -Wall -Wextra "$root/tests/gonogo.cpp" -o "$out/gonogo-cpp"
"$root/bin/qnx-mac" build -std=gnu17 -O2 -Wall -Wextra "$root/tests/sockets.c" -o "$out/sockets" -lsocket

failed=()
for program in gonogo-c gonogo-cpp; do
  if ! "$root/bin/qnx-mac" run "$out/$program"; then
    failed+=("$program")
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
