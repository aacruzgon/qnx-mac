#!/bin/bash
# Checks code coverage on the Mac: the profile runtime that libexec/qnx-mac/coverage-runtime builds for
# QNX (qnx-mac coverage runtime) from the llvm-project checkout that QNX_MAC_COVERAGE_SOURCES names,
# so that no check needs the network (without it, those checks are skipped), and the driver's link of
# it. Needs LLVM and the target files. Its runtimes and profiles go in a scratch QNX_MAC_HOME under
# build/tests/coverage, never the person's.
#
# With --target, also runs tests/coverage/covspike.c on QNX with qnx-mac run --coverage
# (tests/target-tests.sh does), in the persistent VM if one is running, else in one-shot boots, and
# checks the counts it gives, line by line: a program and its shared library, threads with atomic
# counters, fork(), 16 processes merging their profiles at once (three times), a crash and a timeout
# with and without continuous mode, a program not built with coverage. Its programs are built with
# the scratch home's runtime; the runs use the person's QNX_MAC_HOME, and crashes go to a core store
# of this test's own. Run it with and without a persistent VM to check both kinds of run.
#
# Exits 0 only if every check passes.
# shellcheck disable=SC2016  # the checks' Perl expressions are single-quoted on purpose
set -uo pipefail
trap 'exit 130' INT

run_on_qnx=false
[[ "${1:-}" != --target ]] || run_on_qnx=true
root="$(cd "$(dirname "$0")/.." && pwd)"
llvm="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}"
# The target files are found from the person's QNX_MAC_HOME, before it points at the scratch one;
# nothing here writes to them.
export QNX_MAC_SYSROOT="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}"
# The runs on QNX (--target) use the person's QNX_MAC_HOME and VM, and its core store is checked to be
# unchanged at the end.
caller_home="${QNX_MAC_HOME:-$HOME/.qnx-mac}"
user_cores="${QNX_MAC_CORE_STORE:-$caller_home/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null || true)"
out="$root/build/tests/coverage"
rm -rf "$out"
mkdir -p "$out"
export QNX_MAC_HOME="$out/home"
work="$out/work"
mkdir -p "$work"
qnx_mac="$root/bin/qnx-mac"
failures=0
sources="${QNX_MAC_COVERAGE_SOURCES:-}"
unset QNX_MAC_COVERAGE_SOURCES QNX_MAC_COVERAGE

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}
# A field of a JSON result: q <file> <Perl expression on $r>.
q() {
  perl -MJSON::PP -e 'local $/; my $r = eval { JSON::PP->new->decode(scalar <STDIN>) } or do { print "not JSON"; exit };
    my $v = eval $ARGV[0]; print ref $v eq "JSON::PP::Boolean" ? ($v ? "true" : "false") : $v // "null"' "$2" < "$1"
}

[[ -f "$QNX_MAC_SYSROOT/target/qnx/aarch64le/lib/crt1.o" ]] || { echo "coverage: no QNX target files in $QNX_MAC_SYSROOT: run qnx-mac setup"; exit 1; }

# --------------------------------------------------------------------------------------------- runtime
# The tag of Homebrew's Clang, as coverage-runtime reads it.
version="$("$llvm/bin/clang" --version | head -1 | sed -n 's/.*clang version \([0-9][0-9.]*\).*/\1/p')"
tag="llvmorg-$version"
runtime=""
if [[ -z "$sources" ]]; then
  echo "skip: the runtime's checks: QNX_MAC_COVERAGE_SOURCES isn't set (a checkout of llvm-project at $tag with compiler-rt/lib/profile, compiler-rt/include/profile and compiler-rt/LICENSE.TXT)"
else
  export QNX_MAC_COVERAGE_SOURCES="$sources"
  # The patch applies to the tag's sources, as they are.
  mkdir -p "$work/apply/compiler-rt/lib"
  cp -R "$sources/compiler-rt/lib/profile" "$work/apply/compiler-rt/lib/"
  check "the patch for QNX applies to $tag" "applies" \
    "$(cd "$work/apply" && GIT_CEILING_DIRECTORIES="$work" git apply --check "$root/share/qnx-mac/coverage/qnx-profile-runtime.patch" 2>&1 && echo applies)"

  "$qnx_mac" coverage runtime --json > "$work/runtime.json" 2> "$work/runtime.err"
  check "coverage runtime: built, from the tag, patched" "0 true true $tag true" \
    "$? $(q "$work/runtime.json" 'join " ", map { ref $_ ? ($_ ? "true" : "false") : $_ } @$r{qw(ok built tag patched)}')"
  runtime="$(q "$work/runtime.json" '$r->{path}')"
  check "coverage runtime: in QNX_MAC_HOME, with the version" "$QNX_MAC_HOME/coverage/runtime/$version/libclang_rt.profile.a" "$runtime"
  check "coverage runtime: says what it builds and why" "yes" \
    "$(grep -q "building compiler-rt's profile runtime for QNX from $tag, for coverage" "$work/runtime.err" && echo yes)"
  check "coverage runtime: compiler-rt's license next to it" "yes" \
    "$(grep -q 'Apache License' "$(dirname "$runtime")/LICENSE.TXT" 2>/dev/null && grep -q 'LLVM Exceptions' "$(dirname "$runtime")/LICENSE.TXT" && echo yes)"
  members="$("$root/bin/qnx-ar" t "$runtime" 2>&1 | sort | tr '\n' ' ')"
  check "coverage runtime: the members of compiler-rt's list, without Windows'" \
    "GCDAProfiling.o InstrProfiling.o InstrProfilingBuffer.o InstrProfilingFile.o InstrProfilingInternal.o InstrProfilingMerge.o InstrProfilingMergeFile.o InstrProfilingNameVar.o InstrProfilingPlatformAIX.o InstrProfilingPlatformDarwin.o InstrProfilingPlatformFuchsia.o InstrProfilingPlatformGPU.o InstrProfilingPlatformLinux.o InstrProfilingPlatformOther.o InstrProfilingPlatformWindows.o InstrProfilingRuntime.o InstrProfilingUtil.o InstrProfilingValue.o InstrProfilingVersionVar.o InstrProfilingWriter.o " \
    "$members"
  symbols="$("$llvm/bin/llvm-nm" "$runtime" 2>/dev/null)"
  # The ELF platform's file finds the counters between the linker's section bounds; the other one,
  # which waits for each object to register its data, would find none on QNX.
  check "coverage runtime: QNX is an ELF platform with section bounds" "T __llvm_profile_begin_data" \
    "$("$llvm/bin/llvm-nm" "$runtime" 2>/dev/null | sed -n '/^InstrProfilingPlatformLinux.o:/,/^$/p' | grep -o 'T __llvm_profile_begin_data' | head -1)"
  check "coverage runtime: the build-ID writer, not the fallback that writes none" "yes" \
    "$(sed -n '/^InstrProfilingPlatformLinux.o:/,/^$/p' <<< "$symbols" | grep -q ' T __llvm_write_binary_ids' &&
      "$llvm/bin/llvm-objdump" -d "$runtime" 2>/dev/null | sed -n '/<__llvm_write_binary_ids>:/,/^$/p' | grep -q 'bl' && echo yes)"
  # %m's merging of several processes' profiles is safe only with fcntl()'s locks.
  check "coverage runtime: fcntl() locking, for %m" "yes" \
    "$(sed -n '/^InstrProfilingUtil.o:/,/^$/p' <<< "$symbols" | grep -qE '^ +U fcntl$' && echo yes)"
  check "coverage runtime: QNX's posix_madvise(), for continuous mode" "yes" \
    "$(grep -qE '^ +U posix_madvise$' <<< "$symbols" && echo yes)"
  # It needs libc alone: no C++ library, no libm.
  undefined="$(perl -e 'my (%def, %und); for (<STDIN>) { $def{$1} = 1 if /^[0-9a-f]+ [A-TV-Z] (\S+)$/; $und{$1} = 1 if /^ +U (\S+)$/ }
    print join(" ", grep { !$def{$_} && /^_Z|^(?:sqrt|exp|log|pow)f?$/ } sort keys %und)' <<< "$symbols")"
  check "coverage runtime: libc alone" "" "$undefined"
  "$qnx_mac" coverage runtime --json > "$work/runtime-again.json" 2> "$work/runtime-again.err"
  check "coverage runtime: built once" "0 false $runtime " \
    "$? $(q "$work/runtime-again.json" '$r->{built} ? "true" : "false"') $(q "$work/runtime-again.json" '$r->{path}') $(cat "$work/runtime-again.err")"
  check "coverage runtime: without --json, the path" "$runtime" "$("$qnx_mac" coverage runtime 2>/dev/null)"

  # A tag that already has the change (LLVM took it): built as it is.
  mkdir -p "$work/upstream/compiler-rt/lib" "$work/upstream/compiler-rt/include"
  cp -R "$sources/compiler-rt/lib/profile" "$work/upstream/compiler-rt/lib/"
  cp -R "$sources/compiler-rt/include/profile" "$work/upstream/compiler-rt/include/"
  cp "$sources/compiler-rt/LICENSE.TXT" "$work/upstream/compiler-rt/"
  (cd "$work/upstream" && GIT_CEILING_DIRECTORIES="$work" git apply "$root/share/qnx-mac/coverage/qnx-profile-runtime.patch")
  QNX_MAC_HOME="$work/home-upstream" QNX_MAC_COVERAGE_SOURCES="$work/upstream" "$qnx_mac" coverage runtime --json \
    > "$work/upstream.json" 2>"$work/upstream.err"
  check "coverage runtime: sources that already have the change are built as they are" "0 true false" \
    "$? $(q "$work/upstream.json" '$r->{ok} ? "true" : "false"') $(q "$work/upstream.json" '$r->{patched} ? "true" : "false"')"
  # Sources the patch doesn't fit: refused, saying so.
  cp -R "$work/upstream" "$work/changed"
  perl -0pi -e 's/QNX has no madvise\(\)\.\n//' "$work/changed/compiler-rt/lib/profile/InstrProfilingUtil.c"
  perl -0pi -e 's/posix_madvise/other_madvise/g' "$work/changed/compiler-rt/lib/profile/InstrProfilingUtil.c"
  QNX_MAC_HOME="$work/home-changed" QNX_MAC_COVERAGE_SOURCES="$work/changed" "$qnx_mac" coverage runtime --json \
    > "$work/changed.json" 2>"$work/changed.err"
  check "coverage runtime: sources the patch doesn't fit are refused with 126" "126 false yes" \
    "$? $(q "$work/changed.json" '$r->{ok} ? "true" : "false"') $(q "$work/changed.json" '$r->{error} =~ /doesn.t apply to \Q'"$tag"'\E/ ? "yes" : $r->{error}')"
fi

# Without the sources and the network: git fails, and the message says what to do. A fake git, so
# that nothing is fetched.
mkdir -p "$work/fake-bin"
printf '#!/bin/sh\necho "fatal: unable to access '"'"'https://github.com/llvm/llvm-project.git/'"'"': Could not resolve host: github.com" >&2\nexit 128\n' > "$work/fake-bin/git"
chmod +x "$work/fake-bin/git"
env -u QNX_MAC_COVERAGE_SOURCES QNX_MAC_HOME="$work/home-offline" PATH="$work/fake-bin:$PATH" "$qnx_mac" coverage runtime --json > "$work/offline.json" 2>"$work/offline.err"
check "coverage runtime: no network: 126, with git's reason and QNX_MAC_COVERAGE_SOURCES" "126 yes" \
  "$? $(q "$work/offline.json" '$r->{error} =~ /couldn.t fetch \Q'"$tag"'\E of llvm-project.*Could not resolve host.*QNX_MAC_COVERAGE_SOURCES/ ? "yes" : $r->{error}')"
check "coverage runtime: no network: nothing left behind" "" "$(ls -A "$work/home-offline/coverage/src" 2>/dev/null)"
# A Clang built from a commit has no tag to fetch.
mkdir -p "$work/fake-llvm/bin"
printf '#!/bin/sh\necho "clang version 24.0.0git (https://github.com/llvm/llvm-project 0123abcd)"\n' > "$work/fake-llvm/bin/clang"
chmod +x "$work/fake-llvm/bin/clang"
QNX_MAC_HOME="$work/home-git" QNX_MAC_LLVM="$work/fake-llvm" "$qnx_mac" coverage runtime --json > "$work/git.json" 2>"$work/git.err"
check "coverage runtime: a Clang that isn't a release: 126, saying so" "126 yes" \
  "$? $(q "$work/git.json" '$r->{error} =~ /isn.t a release of LLVM.*QNX_MAC_COVERAGE_SOURCES/ ? "yes" : $r->{error}')"
"$qnx_mac" coverage runtime --bogus >/dev/null 2>&1
check "coverage runtime: an unknown option is a usage error" 2 "$?"
"$qnx_mac" coverage >/dev/null 2>&1
check "coverage: no command is a usage error" 2 "$?"

# ---------------------------------------------------------------------------------------------- driver
# A link with -fprofile-instr-generate gets the runtime, and -u __llvm_profile_runtime, which keeps
# the part that writes the profile at exit; one without it, neither.
programs="$root/tests/coverage"
cov=(-g -fprofile-instr-generate -fcoverage-mapping)
# Whether a binary has the runtime's writer (defined) and the counters (sections).
has_runtime() {
  local symbols sections
  symbols="$("$llvm/bin/llvm-nm" "$1" 2>/dev/null)"
  sections="$("$llvm/bin/llvm-readelf" -S "$1" 2>/dev/null)"
  printf '%s %s' "$(grep -qE ' [Tt] __llvm_profile_write_file$' <<< "$symbols" && echo runtime || echo no-runtime)" \
    "$(grep -q '__llvm_prf_cnts' <<< "$sections" && grep -q '__llvm_covfun' <<< "$sections" && echo counters || echo no-counters)"
}
if [[ -n "$runtime" ]]; then
  mkdir -p "$work/driver/one" "$work/driver/two"
  (cd "$work/driver/one" && QNX_MAC_VERBOSE=1 "$root/bin/qnx-clang" "${cov[@]}" -I "$programs" "$programs/covspike.c" "$programs/covlib.c" -o covspike 2> link.log)
  check "driver: a one-step build with -fprofile-instr-generate links the runtime" "0 runtime counters" "$? $(has_runtime "$work/driver/one/covspike")"
  check "driver: the link names the archive, with -u __llvm_profile_runtime" "yes" \
    "$(grep -F -- "-u __llvm_profile_runtime $runtime" "$work/driver/one/link.log" >/dev/null && echo yes)"
  (cd "$work/driver/two" && "$root/bin/qnx-clang" "${cov[@]}" -I "$programs" -c "$programs/covspike.c" -o covspike.o &&
    "$root/bin/qnx-clang" "${cov[@]}" -c "$programs/covlib.c" -o covlib.o &&
    "$root/bin/qnx-clang" -fprofile-instr-generate covspike.o covlib.o -o covspike)
  check "driver: compiled, then linked with -fprofile-instr-generate" "0 runtime counters" "$? $(has_runtime "$work/driver/two/covspike")"
  # A one-step build loses nothing: the coverage mapping is in the binary, with no file beside it, and
  # llvm-cov reads the same functions and lines from it as from a two-step build's.
  printf 'covspike.c:never_called\n0\n1\n0\n' > "$work/driver/empty.proftext"
  "$llvm/bin/llvm-profdata" merge -o "$work/driver/empty.profdata" "$work/driver/empty.proftext" 2>/dev/null
  mapping() { "$llvm/bin/llvm-cov" export -summary-only "$1" -instr-profile="$work/driver/empty.profdata" 2>/dev/null |
    perl -MJSON::PP -e 'local $/; my $t = decode_json(<STDIN>)->{data}[0]{totals}; print "$t->{functions}{count} functions, $t->{lines}{count} lines"'; }
  check "driver: a one-step build loses nothing: the same mapping as a two-step one" "$(mapping "$work/driver/two/covspike")" \
    "$(mapping "$work/driver/one/covspike")"
  check "driver: a one-step build leaves only the program" "./covspike ./link.log" "$(cd "$work/driver/one" && find . -mindepth 1 | sort | tr '\n' ' ' | sed 's/ $//')"
  (cd "$work/driver" && "$root/bin/qnx-clang" "${cov[@]}" -fPIC -shared "$programs/covlib.c" -o libcovlib.so)
  check "driver: a shared library gets its own copy of the runtime" "0 runtime counters" "$? $(has_runtime "$work/driver/libcovlib.so")"
  (cd "$work/driver" && "$root/bin/qnx-clang" -g -I "$programs" "$programs/covspike.c" "$programs/covlib.c" -o plain)
  check "driver: a link without -fprofile-instr-generate gets no runtime" "0 no-runtime no-counters" "$? $(has_runtime "$work/driver/plain")"
  (cd "$work/driver" && "$root/bin/qnx-clang" "${cov[@]}" -fno-profile-instr-generate -I "$programs" "$programs/covspike.c" "$programs/covlib.c" -o off 2>/dev/null)
  check "driver: -fno-profile-instr-generate after it: no runtime" "no-runtime" "$(has_runtime "$work/driver/off" | cut -d' ' -f1)"
  "$root/bin/qnx-clang" --print-compile-flags > "$work/driver/flags"
  check "driver: --print-compile-flags has no coverage flag" "" "$(grep -E '^-f.*(profile|coverage)' "$work/driver/flags")"
fi
# A runtime that can't be built (no sources, no network) fails the link, saying why.
(cd "$work" && env -u QNX_MAC_COVERAGE_SOURCES QNX_MAC_HOME="$work/home-offline" PATH="$work/fake-bin:$PATH" \
  "$root/bin/qnx-clang" "${cov[@]}" -I "$programs" "$programs/covspike.c" "$programs/covlib.c" -o no-runtime > no-runtime.log 2>&1)
check "driver: no runtime: the link fails, with the reason" "1 yes no" \
  "$? $(grep -q "needs compiler-rt's profile runtime for QNX, which couldn't be built" "$work/no-runtime.log" && grep -q 'Could not resolve host' "$work/no-runtime.log" && echo yes) $([[ -e "$work/no-runtime" ]] && echo yes || echo no)"

# ---------------------------------------------------------------------------------------------- on QNX
if [[ "$run_on_qnx" == true && -z "$runtime" ]]; then
  echo "skip: coverage on QNX: the runtime wasn't built (QNX_MAC_COVERAGE_SOURCES isn't set)"
elif [[ "$run_on_qnx" == true ]]; then
  export QNX_MAC_CORE_STORE="$work/cores"
  qnx="$work/qnx"
  mkdir -p "$qnx/atomic" "$qnx/continuous" "$qnx/plain"
  # covspike and its library, as tests build them: -O0, so that every marked line keeps its own counter.
  build_covspike() {
    local dir="$1"
    shift
    (cd "$dir" && "$root/bin/qnx-clang" "$@" -fPIC -shared "$programs/covlib.c" -o libcovlib.so &&
      "$root/bin/qnx-clang" "$@" -I "$programs" "$programs/covspike.c" -L. -lcovlib -o covspike)
  }
  if ! { build_covspike "$qnx/atomic" "${cov[@]}" -O0 -DCOVSPIKE_PROFILE -fprofile-update=atomic &&
    build_covspike "$qnx/continuous" "${cov[@]}" -O0 -DCOVSPIKE_PROFILE -fprofile-continuous &&
    build_covspike "$qnx/plain" -g -O0; }; then
    echo "FAIL: building covspike for QNX"
    exit 1
  fi
  # Runs covspike on QNX with --json; the result is $work/<name>.json. Usage: qrun <name> <build> <run arguments...>
  qrun() {
    local name="$1" build="$2"
    shift 2
    (cd "$qnx/$build" && QNX_MAC_HOME="$caller_home" "$qnx_mac" run --json --no-core --file libcovlib.so "$@" \
      > "$work/$name.json" 2> "$work/$name.err")
    echo "$?" > "$work/$name.status"
  }
  # The counts of the marked lines: counts <name> <dir> [check-counts.pl's options...] prints
  # check-counts.pl's verdict per line ("name=count" for each), from <dir>'s profiles.
  counts() {
    local name="$1" dir="$2"
    shift 2
    "$llvm/bin/llvm-cov" export -format=lcov "$dir/binaries/covspike" -object "$dir/binaries/libcovlib.so" \
      -instr-profile="$dir/coverage.profdata" > "$work/$name.lcov" 2>/dev/null
    perl "$programs/check-counts.pl" "$work/$name.lcov" "$@" "$programs/covspike.c" "$programs/covlib.c" > "$work/$name.counts"
    local verdict=$?
    awk '{ printf "%s=%s ", $2, $8 }' "$work/$name.counts" | sed 's/ $//'
    [[ $verdict == 0 ]] && printf ' ok' || printf ' DIFFERS'
  }
  kind="$(QNX_MAC_HOME="$caller_home" "$qnx_mac" vm status >/dev/null 2>&1 && echo persistent || echo one-shot)"
  echo "coverage on QNX: in a $kind run"

  # A program and its library, threads with atomic counters, a forked child; no --env. fork() counts
  # what ran before it twice: the child inherits the counters and writes them again.
  qrun all atomic --coverage=all-cov covspike all
  check "QNX: run --coverage: the program's status, both modules' profiles, complete" "0 $kind 2 true true null" \
    "$(cat "$work/all.status") $(q "$work/all.json" '"$r->{vm} " . scalar(@{ $r->{coverage}{profiles} }) . " " . ($r->{coverage}{complete} ? "true" : "false") . " " . ($r->{coverage}{continuous} ? "false" : "true") . " " . ($r->{coverage}{error} // "null")')"
  check "QNX: every marked line's count, the lines before fork() twice" \
    "even=1000 odd-three=334 other=666 worker=2000000 thread-fail=0 child=7 fork-fail=0 child-exit=1 parent-wait=1 never=0 lib-five=400 lib-other=1600 lib-unused=0 ok" \
    "$(counts all "$qnx/atomic/all-cov" --expect even=1000 --expect odd-three=334 --expect other=666 --expect worker=2000000 --expect lib-five=400 --expect lib-other=1600)"
  check "QNX: the summary is llvm-cov's: 10 functions, 8 run" "10 8" \
    "$(q "$work/all.json" '"$r->{coverage}{summary}{functions}{count} $r->{coverage}{summary}{functions}{covered}"')"
  check "QNX: the program's output is its own" "covspike: all: branches 1834|covspike: library 400000, 200 fives; threads and child done " \
    "$(q "$work/all.json" '$r->{stdout} =~ s/\n/|/gr') $(q "$work/all.json" '$r->{stderr}')"
  # Runs accumulate in a directory: a second run doubles the counts.
  qrun all-again atomic --coverage=all-cov covspike all
  check "QNX: a second run into the directory: the counts add up" "even=2000 ok" \
    "$(counts all-again "$qnx/atomic/all-cov" --only even --expect even=2000)"
  check "QNX: the second run's summary covers both" "4 profiles" \
    "$(find "$qnx/atomic/all-cov" -name '*.profraw' | wc -l | tr -d ' ') profiles"
  # %m: 16 processes merge into one file at once, under the runtime's fcntl() lock; three times.
  for round in 1 2 3; do
    qrun "merge-$round" atomic --coverage="merge-$round" covspike merge 16
    check "QNX: 16 processes merging one profile at once, round $round: none lost" "0 even=8000 odd-three=2672 other=5328 ok" \
      "$(cat "$work/merge-$round.status") $(counts "merge-$round" "$qnx/atomic/merge-$round" --only even,odd-three,other --expect even=8000 --expect odd-three=2672 --expect other=5328)"
  done
  # A crash: plain mode writes nothing, and says what keeps the counts; continuous mode keeps them.
  qrun crash atomic --coverage=crash-cov covspike crash
  check "QNX: a crash in plain mode: no profile, not complete, the way to keep them" "139 SIGSEGV 0 false yes" \
    "$(cat "$work/crash.status") $(q "$work/crash.json" '"$r->{signal} " . scalar(@{ $r->{coverage}{profiles} }) . " " . ($r->{coverage}{complete} ? "true" : "false") . " " . ($r->{coverage}{error} =~ /killed by SIGSEGV.*--coverage-continuous/ ? "yes" : $r->{coverage}{error})')"
  qrun crash-continuous continuous --coverage=crash-cov --coverage-continuous covspike crash
  check "QNX: a crash in continuous mode: the counts kept" "139 true true even=500 odd-three=167 other=333 ok" \
    "$(cat "$work/crash-continuous.status") $(q "$work/crash-continuous.json" '($r->{coverage}{continuous} ? "true" : "false") . " " . ($r->{coverage}{complete} ? "true" : "false")') $(counts crash-continuous "$qnx/continuous/crash-cov" --only even,odd-three,other)"
  # A timeout: killed, so plain mode writes nothing. Continuous mode keeps the counts in the
  # persistent VM; a one-shot run's profiles come only after the program ends.
  qrun timeout atomic --timeout 20 --coverage=timeout-cov covspike hang
  check "QNX: a timeout in plain mode: no profile" "124 0 false" \
    "$(cat "$work/timeout.status") $(q "$work/timeout.json" 'scalar(@{ $r->{coverage}{profiles} }) . " " . ($r->{coverage}{complete} ? "true" : "false")')"
  qrun timeout-continuous continuous --timeout 20 --coverage=timeout-cov --coverage-continuous covspike hang
  if [[ "$kind" == persistent ]]; then
    check "QNX: a timeout in continuous mode, in the persistent VM: the counts kept" "124 true even=500 ok" \
      "$(cat "$work/timeout-continuous.status") $(q "$work/timeout-continuous.json" '$r->{coverage}{complete} ? "true" : "false"') $(counts timeout-continuous "$qnx/continuous/timeout-cov" --only even)"
  else
    check "QNX: a timeout in a one-shot run: no profile, and why" "124 0 yes" \
      "$(cat "$work/timeout-continuous.status") $(q "$work/timeout-continuous.json" 'scalar(@{ $r->{coverage}{profiles} }) . " " . ($r->{coverage}{error} =~ /one-shot run.s profiles come back only after/ ? "yes" : $r->{coverage}{error})')"
  fi
  # A program that writes its own profile, then hangs: in the persistent VM, the counts it wrote come
  # back after the timeout.
  if [[ "$kind" == persistent ]]; then
    qrun flush atomic --timeout 20 --coverage=flush-cov covspike flush
    check "QNX: a program that writes its profile itself, then times out: those counts" "124 even=500 ok" \
      "$(cat "$work/flush.status") $(counts flush "$qnx/atomic/flush-cov" --only even)"
  fi
  # _exit() skips the write at exit.
  qrun exit atomic --coverage=exit-cov covspike _exit
  check "QNX: _exit(): no profile, saying why" "3 yes" \
    "$(cat "$work/exit.status") $(q "$work/exit.json" '$r->{coverage}{error} =~ /_exit\(\)/ ? "yes" : $r->{coverage}{error}')"
  # A program not built with coverage: said, and its status stands.
  qrun plain plain --coverage=plain-cov covspike never
  check "QNX: a program not built with coverage: its status, the reason" "0 yes null" \
    "$(cat "$work/plain.status") $(q "$work/plain.json" '($r->{coverage}{error} =~ /built with coverage: build with -fprofile-instr-generate -fcoverage-mapping/ ? "yes" : $r->{coverage}{error}) . " " . ($r->{coverage}{summary} // "null")')"
  # The person's LLVM_PROFILE_FILE: a file name alone names the profiles; a directory is refused.
  qrun named atomic --coverage=named-cov --env 'LLVM_PROFILE_FILE=%p-%m.profraw' covspike never
  check "QNX: --env LLVM_PROFILE_FILE with a file name: the profiles come back" "0 2 null" \
    "$(cat "$work/named.status") $(q "$work/named.json" 'scalar(@{ $r->{coverage}{profiles} }) . " " . ($r->{coverage}{error} // "null")')"
  qrun elsewhere atomic --coverage=elsewhere-cov --env 'LLVM_PROFILE_FILE=/tmp/mine/%m.profraw' covspike never
  check "QNX: --env LLVM_PROFILE_FILE in a directory: none comes back, saying so" "0 yes" \
    "$(cat "$work/elsewhere.status") $(q "$work/elsewhere.json" '$r->{coverage}{error} =~ /brings back only those in its own directory/ ? "yes" : $r->{coverage}{error}')"
  # QNX_MAC_COVERAGE, as CMake's test preset sets it, turns coverage on into its directory.
  (cd "$qnx/atomic" && QNX_MAC_HOME="$caller_home" QNX_MAC_COVERAGE="$work/from-env" "$qnx_mac" run --json --no-core --file libcovlib.so covspike never \
    > "$work/env.json" 2>"$work/env.err")
  check "QNX: QNX_MAC_COVERAGE turns coverage on, into its directory" "$work/from-env 2" \
    "$(q "$work/env.json" '"$r->{coverage}{dir} " . scalar(@{ $r->{coverage}{profiles} })')"
  # Without --json: the summary after the exit status.
  (cd "$qnx/atomic" && QNX_MAC_HOME="$caller_home" "$qnx_mac" run --no-core --coverage=text-cov --file libcovlib.so covspike never \
    > "$work/text.out" 2>"$work/text.err")
  check "QNX: the summary on standard error" "yes" \
    "$(grep -qE '^qnx-mac: coverage: [0-9.]+% of [0-9]+ lines, [0-9]+ of [0-9]+ functions; qnx-mac coverage report .*/text-cov for the details$' "$work/text.err" && echo yes)"
  if [[ "$kind" == persistent ]]; then
    left="$(QNX_MAC_HOME="$caller_home" "$qnx_mac" vm shell -- sh -c 'ls -d /tmp/qnx-mac-*.coverage 2>/dev/null' 2>&1)"
    check "QNX: no profile directory is left on QNX" "" "$left"
  fi
  check "QNX: the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null || true)"
fi

if [[ $failures -gt 0 ]]; then
  echo "coverage: $failures FAILED"
  exit 1
fi
echo "coverage: PASS"
