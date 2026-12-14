#!/bin/bash
# Checks the codelab docs/codelabs/ai-agents.md on real QNX 8.0 in QEMU, in a persistent VM of its own
# (a scratch QNX_MAC_HOME under build/tests): what the codelab shows of its starting project and of the
# finished one. The starting project crashes with SIGSEGV, and its core file has the frames the codelab
# shows; QNX's heap checker finds its two leaked names. The finished project passes its three tests on
# QNX, prints the table the codelab shows, leaks nothing, and its coverage names the two functions the
# test never reaches. The agent sessions aren't replayed: their results are what this checks. Needs the
# installed SDP and cmake; the coverage check needs QNX_MAC_COVERAGE_SOURCES (an llvm-project checkout)
# and is skipped without it. Takes about two minutes.
# shellcheck disable=SC2016  # the Perl expressions given to query are in single quotes on purpose
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd -P)"
out="$root/build/tests/codelab-ai-agents"
qnx_mac="$root/bin/qnx-mac"
lab="$root/docs/codelabs/ai-agents"
doc="$root/docs/codelabs/ai-agents.md"
failures=0

if ! command -v cmake >/dev/null; then
  echo "codelab-ai-agents: SKIP (cmake isn't installed: brew install cmake)"
  exit 0
fi

# The target files are found from the person's QNX_MAC_HOME, before it points at the scratch one.
export QNX_MAC_SYSROOT="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}"
# Tests never write to the person's core store: the crash below is kept in a store of this test's own,
# and the person's is checked to be unchanged at the end.
user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null)"
# A VM that an interrupted run left in the scratch home is stopped before the home is removed.
[[ ! -d "$out/home" ]] || QNX_MAC_HOME="$out/home" "$qnx_mac" vm stop >/dev/null 2>&1
rm -rf "$out"
mkdir -p "$out"
export QNX_MAC_HOME="$out/home" QNX_MAC_CORE_STORE="$out/cores"
# QNX_MAC_CMAKE_TOOLCHAIN, which the projects' cmake/qnx-mac.cmake reads, and the drivers on PATH.
eval "$("$qnx_mac" env)"

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}
# Evaluates a Perl expression with $j, the file's JSON; prints the result, arrays joined with ",".
# Usage: query <file> <expression>
query() {
  perl -MJSON::PP -e '
    local $/; open(my $f, "<", $ARGV[0]) or die "cannot read $ARGV[0]\n";
    our $j = JSON::PP->new->utf8->decode(<$f>);
    sub b { JSON::PP::is_bool($_[0]) ? ($_[0] ? "true" : "false") : defined $_[0] ? $_[0] : "null" }
    my @r = eval $ARGV[1]; die $@ if $@;
    print join(",", map { b($_) } @r);' "$1" "$2" 2>&1
}
# The codelab names these lines of the projects' sources by number: they must still be there.
line() { sed -n "$2p" "$1"; }
contains() { [[ "$(cat "$1")" == *"$2"* ]] && echo yes || echo no; }

check "start: line 25 is the check that crashes" "    if (eq == line || eq[1] == '\\0')" "$(line "$lab/start/src/tally.c" 25)"
check "start: line 44 copies the name" "        char *name = strndup(line, name_len);" "$(line "$lab/start/src/tally.c" 44)"
check "start: line 30 calls isfinite" "    if (*end != '\\0' || !isfinite(value))" "$(line "$lab/start/src/tally.c" 30)"
check "start: main calls tally_add at line 16" "        if (tally_add(&t, argv[i]) != 0) {" "$(line "$lab/start/src/main.c" 16)"
check "finished: by_name at line 66, tally_print at line 71" \
  "static int by_name(const void *a, const void *b) {|void tally_print(const struct tally *t, FILE *out) {" \
  "$(line "$lab/finished/src/tally.c" 66)|$(line "$lab/finished/src/tally.c" 71)"
check "the codelab shows the starting tally_add" yes \
  "$(contains "$doc" "$(sed -n 22,26p "$lab/start/src/tally.c")")"
check "the codelab shows the finished tally_free" yes \
  "$(contains "$doc" "$(printf '%s\n' "+    for (size_t i = 0; i < t->len; i++)" "+        free(t->sensors[i].name);")")"
check "finished: tally_free frees the names" yes \
  "$(contains "$lab/finished/src/tally.c" "$(printf '%s\n' "    for (size_t i = 0; i < t->len; i++)" "        free(t->sensors[i].name);")")"

trap '"$qnx_mac" vm stop >/dev/null 2>&1' EXIT
"$qnx_mac" vm start --json >"$out/vm.json" 2>"$out/vm.err"
check "vm start in a home of its own" 0 "$?"

# configure_and_build <project dir>: cmake --preset qnx and its build, as the codelab runs them.
configure_and_build() {
  (cd "$1" && cmake --preset qnx && cmake --build --preset qnx) >"$1.build.log" 2>&1
}
crash_args=(temp=21.5 temp=19 humidity pressure=101.3)

# The starting project: the crash of step 5 and its core.
cp -R "$lab/start" "$out/start"
configure_and_build "$out/start"
check "start: cmake --preset qnx and its build" 0 "$?"
(cd "$out/start" && "$qnx_mac" run --json build/tally "${crash_args[@]}" >"$out/crash.json" 2>"$out/crash.err")
check "start: the crash's status" 139 "$?"
check "start: SIGSEGV, confirmed by a core, in the persistent VM" "SIGSEGV core persistent" \
  "$(query "$out/crash.json" 'join " ", map { b($j->{$_}) } qw(signal signal_source vm)')"
core_id="$(query "$out/crash.json" '$j->{core}{id}')"
"$qnx_mac" core show --json "$core_id" >"$out/core.json" 2>"$out/core.err"
check "start: core show" 0 "$?"
check "start: the core's frames" "tally_add src/tally.c:25|main src/main.c:16" \
  "$(query "$out/core.json" 'join "|", map { my ($p) = $_->{file} =~ m{(src/[^/]+)$}; "$_->{function} $p:$_->{line}" }
    @{$j->{threads}[0]{frames}}')"
check "start: the core is the build that crashed" true "$(query "$out/core.json" '$j->{build_id_match}')"

# memcheck_build <project dir>: the test built for the heap checker, as the agent built it in step 6.
memcheck_build() {
  (cd "$1" && mkdir -p build-memcheck &&
    "$qnx_mac" build -std=gnu11 -g -O0 -fno-builtin -Wall -Wextra -Iinclude tests/tally_test.c src/tally.c -lm \
      -o build-memcheck/tally_test) >/dev/null 2>"$out/build.err"
}

# The starting project under the heap checker: the leaks of step 6.
memcheck_build "$out/start"
check "start: the heap checker's build" 0 "$?"
(cd "$out/start" && "$qnx_mac" run --json --memcheck --memcheck-stacks build-memcheck/tally_test \
  >"$out/leaks.json" 2>"$out/leaks.err")
check "start: the test passes under the heap checker" 0 "$?"
check "start: two leaks, 14 bytes, no errors" "2 14 0" \
  "$(query "$out/leaks.json" 'my $m = $j->{memcheck}; "$m->{leak_count} $m->{leaked_bytes} $m->{error_count}"')"
check "start: the leaks' sizes" "5,9" "$(query "$out/leaks.json" 'sort map { $_->{bytes} } @{$j->{memcheck}{leaks}}')"
check "start: each leak was allocated by strndup in tally_add, at line 44" \
  "strndup tally_add 44,strndup tally_add 44" "$(query "$out/leaks.json" \
    'map { my @s = @{$_->{stack}}; "$s[0]{function} $s[1]{function} $s[1]{line}" } @{$j->{memcheck}{leaks}}')"

# The finished project: its tests, the crash's command line, and no leaks.
cp -R "$lab/finished" "$out/finished"
configure_and_build "$out/finished"
check "finished: cmake --preset qnx and its build" 0 "$?"
(cd "$out/finished" && ctest --preset qnx >"$out/ctest.log" 2>&1)
check "finished: ctest --preset qnx" 0 "$?"
check "finished: three tests passed" 1 "$(grep -c '^100% tests passed out of 3$' "$out/ctest.log")"
(cd "$out/finished" && "$qnx_mac" run build/tally "${crash_args[@]}" >"$out/table.out" 2>"$out/table.err")
check "finished: the crash's command line exits 0" 0 "$?"
check "finished: the table" "$(printf '%s\n' \
  "sensor           n       min       max      mean" \
  "pressure         1    101.30    101.30    101.30" \
  "temp             2     19.00     21.50     20.25")" "$(cat "$out/table.out")"
check "finished: humidity is skipped" 1 "$(grep -c '^tally: skipped humidity: not name=value$' "$out/table.err")"
memcheck_build "$out/finished" &&
  (cd "$out/finished" && "$qnx_mac" run --memcheck=leaks build-memcheck/tally_test >"$out/noleaks.out" 2>"$out/noleaks.err")
check "finished: the test under the heap checker, as step 7 runs it" 0 "$?"
check "finished: no leaks" "qnx-mac: memcheck found no leaks (--memcheck=leaks looks for nothing else)" \
  "$(tail -1 "$out/noleaks.err")"

# Coverage, as Claude Desktop measured it in step 8: by_name and tally_print never run.
if [[ -n "${QNX_MAC_COVERAGE_SOURCES:-}" ]]; then
  (cd "$out/finished" && mkdir -p build-cov &&
    "$qnx_mac" build -g -O0 -fprofile-instr-generate -fcoverage-mapping -Iinclude src/tally.c tests/tally_test.c -lm \
      -o build-cov/tally_test >/dev/null 2>"$out/build.err" &&
    "$qnx_mac" run --coverage=build-cov/qnx-coverage build-cov/tally_test >/dev/null 2>"$out/cov.err" &&
    "$qnx_mac" coverage report --format json --ignore 'tally_test\.c$' build-cov/qnx-coverage \
      >"$out/cov.json" 2>>"$out/cov.err")
  check "finished: coverage of the test" 0 "$?"
  check "finished: the functions the test never runs" "by_name 66,tally_print 71" \
    "$(query "$out/cov.json" 'my ($f) = grep { $_->{path} =~ m{/src/tally\.c$} } @{$j->{files}};
      map { "$_->{name} $_->{line}" } grep { !$_->{count} } @{$f->{functions}}')"
else
  echo "skip: coverage (set QNX_MAC_COVERAGE_SOURCES to an llvm-project checkout to check it)"
fi

check "the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null)"

if [[ $failures -gt 0 ]]; then
  echo "codelab-ai-agents: $failures check(s) failed"
  exit 1
fi
echo "codelab-ai-agents: all checks passed"
