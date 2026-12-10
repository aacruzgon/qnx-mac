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
# doctor's coverage-runtime line, with a docker that isn't running (doctor's other checks don't
# matter here): doctor_says <environment assignments...>.
mkdir -p "$work/no-docker"
printf '#!/bin/sh\nexit 1\n' > "$work/no-docker/docker"
chmod +x "$work/no-docker/docker"
doctor_says() {
  env "$@" PATH="$work/no-docker:$PATH" "$qnx_mac" doctor --json 2>/dev/null |
    perl -MJSON::PP -e 'local $/; my ($c) = grep { $_->{name} eq "coverage-runtime" } @{ decode_json(<STDIN>)->{checks} }; print "$c->{status}: $c->{detail}"'
}
# A git that can't fetch, for the checks without the network: nothing here is fetched.
mkdir -p "$work/fake-bin"
printf '#!/bin/sh\necho "fatal: unable to access '"'"'https://github.com/llvm/llvm-project.git/'"'"': Could not resolve host: github.com" >&2\nexit 128\n' > "$work/fake-bin/git"
chmod +x "$work/fake-bin/git"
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
    "$(grep -q ' T __llvm_write_binary_ids' <<<"$(sed -n '/^InstrProfilingPlatformLinux.o:/,/^$/p' <<< "$symbols")" &&
      grep -q 'bl' <<<"$("$llvm/bin/llvm-objdump" -d "$runtime" 2>/dev/null | sed -n '/<__llvm_write_binary_ids>:/,/^$/p')" && echo yes)"
  # %m's merging of several processes' profiles is safe only with fcntl()'s locks.
  check "coverage runtime: fcntl() locking, for %m" "yes" \
    "$(grep -qE '^ +U fcntl$' <<<"$(sed -n '/^InstrProfilingUtil.o:/,/^$/p' <<< "$symbols")" && echo yes)"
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
  check "coverage runtime: --check: current" 0 "$("$root/libexec/qnx-mac/coverage-runtime" --check >/dev/null 2>&1; echo $?)"

  # Builds at once (make -j, a first cmake --build): one builds, under the lock, and the others wait
  # for it and find it built. Four first links, then three coverage runtime --json, in a home with no
  # runtime yet; what a build killed outright left (.build.<pid>) goes.
  race="$work/race"
  mkdir -p "$race/home/coverage/runtime/.build.99999/out"
  printf 'int main(void) { return 0; }\n' > "$race/m.c"
  for i in 1 2 3 4; do
    (cd "$race" && QNX_MAC_HOME="$race/home" "$root/bin/qnx-clang" -fprofile-instr-generate -fcoverage-mapping m.c -o "m$i" > "link$i.log" 2>&1
      echo "$?" > "link$i.status") &
  done
  wait
  check "coverage runtime: four first links at once all link" "0 0 0 0" \
    "$(cat "$race"/link{1,2,3,4}.status | tr '\n' ' ' | sed 's/ $//')"
  check "coverage runtime: built once by the four" "1" "$(cat "$race"/link*.log | grep -c "^qnx-mac: built ")"
  check "coverage runtime: a killed build's leftovers are removed" "$version" "$(ls -A "$race/home/coverage/runtime")"
  rm -rf "$race/home/coverage/runtime"
  for i in 1 2 3; do
    QNX_MAC_HOME="$race/home" "$qnx_mac" coverage runtime --json > "$race/runtime$i.json" 2>/dev/null &
  done
  wait
  check "coverage runtime: three coverage runtime --json at once: all ok, one built" "true true true 1" \
    "$(for i in 1 2 3; do q "$race/runtime$i.json" '$r->{ok} ? "true" : "false"'; printf ' '; done)$(cat "$race"/runtime*.json | grep -c '"built":true')"

  # Where the sources came from doesn't count: built from QNX_MAC_COVERAGE_SOURCES, the runtime stays
  # current without it, offline too (a fake git that can't fetch).
  env -u QNX_MAC_COVERAGE_SOURCES QNX_MAC_HOME="$race/home" PATH="$work/fake-bin:$PATH" "$qnx_mac" coverage runtime --json > "$race/unset.json" 2>/dev/null
  check "coverage runtime: QNX_MAC_COVERAGE_SOURCES unset, offline: still current" "0 true false" \
    "$? $(q "$race/unset.json" '($r->{ok} ? "true" : "false") . " " . ($r->{built} ? "true" : "false")')"
  (cd "$race" && env -u QNX_MAC_COVERAGE_SOURCES QNX_MAC_HOME="$race/home" PATH="$work/fake-bin:$PATH" \
    "$root/bin/qnx-clang" -fprofile-instr-generate -fcoverage-mapping m.c -o unset > unset.log 2>&1)
  check "coverage runtime: QNX_MAC_COVERAGE_SOURCES unset, offline: a link still links" "0 " "$? $(cat "$race/unset.log")"
  # Other sources at the same place: built again. A copy that isn't a git checkout of the tag is used
  # with a warning when its raw profile format is Homebrew's LLVM's, and refused when it isn't.
  mkdir -p "$race/other/compiler-rt/lib" "$race/other/compiler-rt/include"
  cp -R "$sources/compiler-rt/lib/profile" "$race/other/compiler-rt/lib/"
  cp -R "$sources/compiler-rt/include/profile" "$race/other/compiler-rt/include/"
  cp "$sources/compiler-rt/LICENSE.TXT" "$race/other/compiler-rt/"
  echo '/* changed */' >> "$race/other/compiler-rt/lib/profile/InstrProfiling.c"
  QNX_MAC_HOME="$race/home" QNX_MAC_COVERAGE_SOURCES="$race/other" "$root/libexec/qnx-mac/coverage-runtime" --check
  check "coverage runtime: --check: other sources than it was built from: not current" 1 "$?"
  QNX_MAC_HOME="$race/home" QNX_MAC_COVERAGE_SOURCES="$race/other" "$qnx_mac" coverage runtime --json > "$race/other.json" 2> "$race/other.err"
  check "coverage runtime: sources that aren't a checkout of the tag, in its format: built, with a warning" "0 true yes" \
    "$? $(q "$race/other.json" '$r->{built} ? "true" : "false"') $(grep -q "isn't a git checkout of $tag; its raw profile format (version [0-9]*) is the one Homebrew's LLVM reads" "$race/other.err" && echo yes)"
  sed -i '' 's/^#define INSTR_PROF_RAW_VERSION [0-9]*$/#define INSTR_PROF_RAW_VERSION 999/' "$race/other/compiler-rt/include/profile/InstrProfData.inc"
  QNX_MAC_HOME="$race/home" QNX_MAC_COVERAGE_SOURCES="$race/other" "$qnx_mac" coverage runtime --json > "$race/format.json" 2>/dev/null
  check "coverage runtime: sources in another raw profile format: refused with 126" "126 yes" \
    "$? $(q "$race/format.json" '$r->{error} =~ /raw profiles of format version 999, and Homebrew.s LLVM \S+ reads version \d+/ ? "yes" : $r->{error}')"
  # doctor says what building an out-of-date runtime again would take: here, sources the build
  # refuses; without QNX_MAC_COVERAGE_SOURCES, a fetch (the race's home has no sources of its own);
  # with sources it takes, a build at the next link.
  check "coverage runtime: --check, sources it refuses: 1, saying why" "1 yes" \
    "$(QNX_MAC_HOME="$race/home" QNX_MAC_COVERAGE_SOURCES="$race/other" "$root/libexec/qnx-mac/coverage-runtime" --check > "$race/check.out" 2>/dev/null; echo $?) $(grep -q '^refused: .*format version 999' "$race/check.out" && echo yes)"
  check "doctor: out of date, sources it refuses: says it can't be built, and why" "yes" \
    "$([[ "$(doctor_says QNX_MAC_HOME="$race/home" QNX_MAC_COVERAGE_SOURCES="$race/other")" == "ok: built for LLVM $version, but out of date, and can't be built: QNX_MAC_COVERAGE_SOURCES ($race/other) isn't a checkout of $tag: it writes raw profiles of format version 999"* ]] && echo yes)"
  sed -i '' 's/^key=.*/key=0/' "$race/home/coverage/runtime/$version/VERSION"
  check "doctor: out of date, no sources here: says the build fetches them, and what to do offline" "yes" \
    "$([[ "$(doctor_says -u QNX_MAC_COVERAGE_SOURCES QNX_MAC_HOME="$race/home")" == "ok: built for LLVM $version, but out of date (optional: built again at the next link with -fprofile-instr-generate, or by qnx-mac coverage runtime, once its sources are fetched from GitHub; offline, set QNX_MAC_COVERAGE_SOURCES to an llvm-project checkout at $tag)" ]] && echo yes)"
  check "doctor: out of date, with sources it takes: built again at the next link" "yes" \
    "$([[ "$(doctor_says QNX_MAC_HOME="$race/home" QNX_MAC_COVERAGE_SOURCES="$sources")" == "ok: built for LLVM $version, but out of date (optional: built again at the next link with -fprofile-instr-generate, or by qnx-mac coverage runtime)" ]] && echo yes)"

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

# Without the sources and the network: git fails, and the message says what to do, with the fake git.
env -u QNX_MAC_COVERAGE_SOURCES QNX_MAC_HOME="$work/home-offline" PATH="$work/fake-bin:$PATH" "$qnx_mac" coverage runtime --json > "$work/offline.json" 2>"$work/offline.err"
check "coverage runtime: no network: 126, with git's reason and QNX_MAC_COVERAGE_SOURCES" "126 yes" \
  "$? $(q "$work/offline.json" '$r->{error} =~ /couldn.t fetch \Q'"$tag"'\E of llvm-project.*Could not resolve host.*QNX_MAC_COVERAGE_SOURCES/ ? "yes" : $r->{error}')"
check "coverage runtime: no network: nothing left behind" "" "$(ls -A "$work/home-offline/coverage/src" 2>/dev/null)"
check "doctor: not built, no sources here: says the build fetches them, and what to do offline" "yes" \
  "$([[ "$(doctor_says -u QNX_MAC_COVERAGE_SOURCES QNX_MAC_HOME="$work/home-offline")" == "ok: not built (optional: built at the first link with -fprofile-instr-generate, or by qnx-mac coverage runtime, once its sources are fetched from GitHub; offline, set QNX_MAC_COVERAGE_SOURCES to an llvm-project checkout at $tag)" ]] && echo yes)"
# A Clang built from a commit has no tag to fetch.
mkdir -p "$work/fake-llvm/bin"
printf '#!/bin/sh\necho "clang version 24.0.0git (https://github.com/llvm/llvm-project 0123abcd)"\n' > "$work/fake-llvm/bin/clang"
chmod +x "$work/fake-llvm/bin/clang"
QNX_MAC_HOME="$work/home-git" QNX_MAC_LLVM="$work/fake-llvm" "$qnx_mac" coverage runtime --json > "$work/git.json" 2>"$work/git.err"
check "coverage runtime: a Clang that isn't a release: 126, saying so" "126 yes" \
  "$? $(q "$work/git.json" '$r->{error} =~ /isn.t a release of LLVM.*QNX_MAC_COVERAGE_SOURCES/ ? "yes" : $r->{error}')"
# QNX_MAC_COVERAGE_RUNTIME: an archive of the person's own, used as it is, never built.
: > "$work/own.a"
QNX_MAC_HOME="$work/home-own" PATH="$work/fake-bin:$PATH" QNX_MAC_COVERAGE_RUNTIME="$work/own.a" "$qnx_mac" coverage runtime --json > "$work/own.json" 2>&1
check "coverage runtime: QNX_MAC_COVERAGE_RUNTIME is used as it is" "0 $work/own.a false no" \
  "$? $(q "$work/own.json" '$r->{path}') $(q "$work/own.json" '$r->{built} ? "true" : "false"') $([[ -e "$work/home-own/coverage" ]] && echo yes || echo no)"
QNX_MAC_COVERAGE_RUNTIME="$work/none.a" "$qnx_mac" coverage runtime > /dev/null 2>&1
check "coverage runtime: a QNX_MAC_COVERAGE_RUNTIME that isn't a file: 126" 126 "$?"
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
# Without the sources, a stand-in archive is the runtime (QNX_MAC_COVERAGE_RUNTIME), so that these
# checks always run: it defines the writer, which a binary then has.
driver_runtime="$runtime"
if [[ -z "$runtime" ]]; then
  mkdir -p "$work/stand-in"
  printf 'int __llvm_profile_runtime;\nint __llvm_profile_write_file(void) { return 0; }\n' > "$work/stand-in/runtime.c"
  if ! "$root/bin/qnx-clang" -c "$work/stand-in/runtime.c" -o "$work/stand-in/runtime.o" ||
    ! "$root/bin/qnx-ar" rcs "$work/stand-in/libclang_rt.profile.a" "$work/stand-in/runtime.o"; then
    echo "FAIL: building the stand-in for the profile runtime"
    exit 1
  fi
  driver_runtime="$work/stand-in/libclang_rt.profile.a"
  export QNX_MAC_COVERAGE_RUNTIME="$driver_runtime"
fi
if [[ -n "$driver_runtime" ]]; then
  mkdir -p "$work/driver/one" "$work/driver/two"
  (cd "$work/driver/one" && QNX_MAC_VERBOSE=1 "$root/bin/qnx-clang" "${cov[@]}" -I "$programs" "$programs/covspike.c" "$programs/covlib.c" -o covspike 2> link.log)
  check "driver: a one-step build with -fprofile-instr-generate links the runtime" "0 runtime counters" "$? $(has_runtime "$work/driver/one/covspike")"
  check "driver: the link names the archive, with -u __llvm_profile_runtime" "yes" \
    "$(grep -F -- "-u __llvm_profile_runtime $driver_runtime" "$work/driver/one/link.log" >/dev/null && echo yes)"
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
  # Without -fcoverage-mapping, which Clang refuses without -fprofile-instr-generate.
  (cd "$work/driver" && "$root/bin/qnx-clang" -g -fprofile-instr-generate -fno-profile-instr-generate -I "$programs" "$programs/covspike.c" "$programs/covlib.c" -o off)
  check "driver: -fno-profile-instr-generate after it: it links, with no runtime" "0 no-runtime no-counters" "$? $(has_runtime "$work/driver/off")"
  "$root/bin/qnx-clang" --print-compile-flags > "$work/driver/flags"
  check "driver: --print-compile-flags has no coverage flag" "" "$(grep -E '^-f.*(profile|coverage)' "$work/driver/flags")"
fi
unset QNX_MAC_COVERAGE_RUNTIME
# A runtime that can't be built (no sources, no network) fails the link, saying why.
(cd "$work" && env -u QNX_MAC_COVERAGE_SOURCES QNX_MAC_HOME="$work/home-offline" PATH="$work/fake-bin:$PATH" \
  "$root/bin/qnx-clang" "${cov[@]}" -I "$programs" "$programs/covspike.c" "$programs/covlib.c" -o no-runtime > no-runtime.log 2>&1)
check "driver: no runtime: the link fails, with the reason" "1 yes no" \
  "$? $(grep -q "needs compiler-rt's profile runtime for QNX, which couldn't be built" "$work/no-runtime.log" && grep -q 'Could not resolve host' "$work/no-runtime.log" && echo yes) $([[ -e "$work/no-runtime" ]] && echo yes || echo no)"

# ---------------------------------------------------------------------------------------------- report
# qnx-mac coverage report and clean, with no QNX: a coverage directory as qnx-mac run --coverage leaves
# it, with covspike and its library built for QNX (with a stand-in for the profile runtime, which
# isn't needed to read the mapping) and the profiles of the same sources built for macOS by
# Homebrew's Clang, whose macOS runtime it ships, run here.
rep="$work/report"
mkdir -p "$rep/qnx" "$rep/mac" "$rep/qnx-coverage/binaries"
printf 'int __llvm_profile_write_file(void) { return 0; }\nvoid __llvm_profile_set_filename(const char *n) { (void)n; }\n' > "$rep/runtime.c"
same=(-g -O0 -fprofile-instr-generate -fcoverage-mapping -fprofile-update=atomic -DCOVSPIKE_PROFILE)
if ! (cd "$rep/qnx" && "$root/bin/qnx-clang" "${same[@]}" -fPIC -c "$programs/covlib.c" -o covlib.o &&
    "$root/bin/qnx-clang" -fPIC -c ../runtime.c -o runtime.o && "$root/bin/qnx-clang" -shared covlib.o runtime.o -o libcovlib.so &&
    "$root/bin/qnx-clang" "${same[@]}" -I "$programs" -c "$programs/covspike.c" -o covspike.o &&
    "$root/bin/qnx-clang" covspike.o runtime.o -L. -lcovlib -o covspike) ||
  ! (cd "$rep/mac" && "$llvm/bin/clang" "${same[@]}" -dynamiclib "$programs/covlib.c" -o libcovlib.dylib &&
    "$llvm/bin/clang" "${same[@]}" -I "$programs" "$programs/covspike.c" -L. -lcovlib -o covspike &&
    LLVM_PROFILE_FILE="$rep/mac/%m.profraw" ./covspike all > /dev/null); then
  echo "FAIL: building covspike for the report's checks"
  exit 1
fi
# The binaries as a run keeps them: a copy of each in binaries/<build ID>/, and the builds file's line
# for each program's path.
build_id() { "$llvm/bin/llvm-readelf" -n "$1" 2>/dev/null | sed -n 's/^ *Build ID: //p'; }
for b in covspike libcovlib.so; do
  id="$(build_id "$rep/qnx/$b")"
  mkdir -p "$rep/qnx-coverage/binaries/$id"
  cp "$rep/qnx/$b" "$rep/qnx-coverage/binaries/$id/$b"
  printf '%s\tmapped\t%s\t%s\t%s\n' "$id" "$b" "$rep/qnx/$b" "$(date +%s)" >> "$rep/qnx-coverage/.qnx-coverage-builds"
done
lib_copy="$rep/qnx-coverage/binaries/$(build_id "$rep/qnx/libcovlib.so")/libcovlib.so"
cp "$rep/mac"/*.profraw "$rep/qnx-coverage/"
echo "llvm=$version" > "$rep/qnx-coverage/.qnx-coverage"
# Usage: report <name> <coverage report arguments...>; the output is $work/<name>.out.
report() {
  local name="$1"
  shift
  (cd "$rep" && "$qnx_mac" coverage report "$@" > "$work/$name.out" 2> "$work/$name.err")
  echo "$?" > "$work/$name.status"
}
report text
check "report: the text report, per file, with a total" "0 yes yes yes" \
  "$(cat "$work/text.status") $(grep -q '^covspike.c ' "$work/text.out" && echo yes) $(grep -q '^covlib.c ' "$work/text.out" && echo yes) $(grep -q '^TOTAL ' "$work/text.out" && echo yes)"
report lcov --format lcov
perl "$programs/check-counts.pl" "$work/lcov.out" --expect even=1000 --expect odd-three=334 --expect other=666 --expect worker=2000000 \
  --expect lib-five=400 --expect lib-other=1600 "$programs/covspike.c" "$programs/covlib.c" > "$work/lcov.counts"
check "report: lcov, every marked line's count from the QNX binaries' mapping" "0 0" "$(cat "$work/lcov.status") $?"
report functions --format functions
check "report: per function" "0 yes yes" \
  "$(cat "$work/functions.status") $(grep -qE '^covspike\.c:never_called +1 +1 +0\.00%' "$work/functions.out" && echo yes) $(grep -qE '^covlib_unused ' "$work/functions.out" && echo yes)"
report json --format json
# main is left out, with a warning: <sys/wait.h>'s macros differ between QNX and macOS, so its
# profile from the macOS build doesn't fit the QNX build's mapping.
check "report: json, the summary, without the function whose profile doesn't fit" "true 9 7 2 yes" \
  "$(q "$work/json.out" '($r->{ok} ? "true" : "false") . " $r->{summary}{functions}{count} $r->{summary}{functions}{covered} " . scalar(@{ $r->{files} }) . " " . ($r->{warning} =~ /left out 1 function whose profile doesn.t fit the binary/ ? "yes" : $r->{warning})')"
check "report: json, covlib.c's uncovered lines and functions' counts (fork() counts covlib_sum twice)" "17-19 covlib_sum:5:2 covlib_unused:17:0" \
  "$(q "$work/json.out" 'my ($f) = grep { $_->{path} =~ /covlib\.c\z/ } @{ $r->{files} }; join(" ", (map { "$_->[0]-$_->[1]" } @{ $f->{uncovered} }), map { "$_->{name}:$_->{line}:$_->{count}" } @{ $f->{functions} })')"
check "report: json, a static function's name without its file" "classify 2000" \
  "$(q "$work/json.out" 'my ($f) = grep { $_->{path} =~ /covspike\.c\z/ } @{ $r->{files} }; my ($c) = grep { $_->{name} eq "classify" } @{ $f->{functions} }; "$c->{name} $c->{count}"')"
report uncovered --uncovered
check "report: --uncovered, as file:first-last" "0 yes" \
  "$(cat "$work/uncovered.status") $(grep -qx "$programs/covlib.c:17-19" "$work/uncovered.out" && echo yes)"
report html --format html
check "report: html in <dir>/html" "0 yes" "$(cat "$work/html.status") $([[ -s "$rep/qnx-coverage/html/index.html" ]] && echo yes)"
report output --output "$work/report.txt"
check "report: --output writes the file" "0 yes" "$(cat "$work/output.status") $(grep -q '^TOTAL ' "$work/report.txt" && echo yes)"
report ignore --format json --ignore 'covlib\.c$'
check "report: --ignore leaves the file out" "1 covspike.c" "$(q "$work/ignore.out" 'scalar(@{ $r->{files} }) . " " . ($r->{files}[0]{path} =~ s{.*/}{}r)')"
mv "$lib_copy" "$rep/libcovlib.so"
report object --format json --object "$rep/libcovlib.so"
check "report: --object adds a binary" "2" "$(q "$work/object.out" 'scalar @{ $r->{files} }')"
mv "$rep/libcovlib.so" "$lib_copy"
(cd "$work" && QNX_MAC_COVERAGE="$rep/qnx-coverage" "$qnx_mac" coverage report --format json > "$work/env.out" 2>/dev/null)
check "report: QNX_MAC_COVERAGE names the directory" "true" "$(q "$work/env.out" '$r->{ok} ? "true" : "false"')"
check "report: the SDP's headers and Rust's library are left out by default" "yes no no yes" \
  "$(perl -I"$root/libexec/qnx-mac" -MCoverage -e 'my $re = Coverage::system_regex("/x/qnx 800+");
    print join(" ", map { $_ =~ /$re/ ? "yes" : "no" } "/x/qnx 800+/target/qnx/usr/include/stdio.h", "/Users/me/app/main.c",
      "/x/qnx 8000/a.h", "/h/.rustup/toolchains/x/lib/rustlib/src/rust/library/std/src/lib.rs")')"
# Profiles that llvm-profdata can't read are left out of the report, and it says which and why: one
# in another LLVM's raw format (version 10), one cut short.
one_profile="$(find "$rep/qnx-coverage" -maxdepth 1 -name '*.profraw' | sort | head -1)"
perl -e 'local $/; open(my $i, "<:raw", $ARGV[0]) or die; my $d = <$i>; substr($d, 8, 4) = pack("V", 10);
  open(my $o, ">:raw", $ARGV[1]) or die; print $o $d' "$one_profile" "$rep/qnx-coverage/old-llvm.profraw"
head -c 200 "$one_profile" > "$rep/qnx-coverage/cut.profraw"
report unreadable --format json
check "report: profiles that can't be read are left out, the rest reported, and said" "true 9 7 yes yes" \
  "$(q "$work/unreadable.out" '($r->{ok} ? "true" : "false") . " $r->{summary}{functions}{count} $r->{summary}{functions}{covered} " . ($r->{warning} =~ /1 profile is from another LLVM version and was left out: old-llvm\.profraw \(raw profile format version 10; Homebrew.s LLVM reads version \d+\)/ ? "yes" : $r->{warning}) . " " . ($r->{warning} =~ /1 profile is damaged and was left out: cut\.profraw \(/ ? "yes" : "no")')"
report unreadable-text
check "report: in text too, on standard error" "0 yes" \
  "$(cat "$work/unreadable-text.status") $(grep -q '^qnx-mac: coverage: warning: .*old-llvm\.profraw' "$work/unreadable-text.err" && echo yes)"
mkdir -p "$rep/only-bad"
cp -R "$rep/qnx-coverage/binaries" "$rep/qnx-coverage/.qnx-coverage-builds" "$rep/only-bad/"
mv "$rep/qnx-coverage/old-llvm.profraw" "$rep/qnx-coverage/cut.profraw" "$rep/only-bad/"
cp "$rep/qnx-coverage/.qnx-coverage" "$rep/only-bad/"
report only-bad only-bad --format json
check "report: nothing that can be read: 1, saying why" "1 yes yes" \
  "$(cat "$work/only-bad.status") $(q "$work/only-bad.out" '$r->{error} =~ /none of the profiles in .* can be read/ ? "yes" : $r->{error}') $(q "$work/only-bad.out" '$r->{warning} =~ /from another LLVM version/ ? "yes" : "no"')"
# What can't be reported: exit 1, saying why; usage errors: exit 2.
report missing "$work/nowhere"
check "report: no such directory: 1" "1 yes" "$(cat "$work/missing.status") $(grep -q 'no coverage directory at' "$work/missing.err" && echo yes)"
mkdir -p "$rep/empty/binaries"
report empty empty --format json
check "report: no profiles: 1, in JSON" "1 false yes" \
  "$(cat "$work/empty.status") $(q "$work/empty.out" '($r->{ok} ? "true" : "false") . " " . ($r->{error} =~ /there are no profiles in/ ? "yes" : $r->{error})')"
report bad-format --format pdf
check "report: an unknown format: 2" 2 "$(cat "$work/bad-format.status")"
report bad-uncovered --uncovered --format lcov
check "report: --uncovered with lcov: 2" 2 "$(cat "$work/bad-uncovered.status")"
report bad-object --object "$work/nowhere.so"
check "report: an --object that isn't there: 1" "1" "$(cat "$work/bad-object.status")"
# clean: the profiles go, the binaries stay; only in a directory that qnx-mac run wrote.
(cd "$rep" && "$qnx_mac" coverage clean --json > "$work/clean.out" 2>&1)
check "clean: the profiles and the merged file go, the binaries stay" "0 2 0 no 2" \
  "$? $(q "$work/clean.out" '$r->{removed}') $(find "$rep/qnx-coverage" -maxdepth 1 -name '*.profraw' | wc -l | tr -d ' ') $([[ -e "$rep/qnx-coverage/coverage.profdata" ]] && echo yes || echo no) $(find "$rep/qnx-coverage/binaries" -type f ! -name ".*" | wc -l | tr -d ' ')"
touch "$rep/empty/kept.profraw"
(cd "$rep" && "$qnx_mac" coverage clean empty > "$work/clean-other.out" 2>&1)
check "clean: a directory qnx-mac didn't write is left alone: 1" "1 yes" "$? $([[ -e "$rep/empty/kept.profraw" ]] && echo yes)"
report after-clean
check "report: after clean, no profiles: 1" 1 "$(cat "$work/after-clean.status")"

# ------------------------------------------------------------------------------------------ receiving
# What reads collect_script's lines on the Mac (Coverage::Receiver), given lines as a process the
# program left behind might print them: markers without the nonce of the script's coverage-begin
# aren't coverage, and a second coverage-begin makes the whole collection untrusted.
# Usage: [RECEIVE_MAX=<cap>] receive <profile> <lines...>; prints "<files received> <done> <forged>
# <damaged> <skipped as too large> <lines left to the program's output>". In the lines, "F:<prefix>" is the profile's file record (header,
# base64, end) with that prefix, and "B:<prefix>" the same with a size one byte more than it has.
receive() {
  QNX_MAC_LLVM="$llvm" perl -I"$root/libexec/qnx-mac" -MCoverage -MIO::Compress::Gzip=gzip -MMIME::Base64 -e '
    my $profile = shift;
    open(my $f, "<:raw", $profile) or die; my $data = do { local $/; <$f> }; close $f;
    gzip(\$data => \my $z) or die;
    my $r = Coverage::Receiver->new("qnx-mac-tok", $ENV{RECEIVE_MAX} || 1 << 20);
    my $left = 0;
    for my $line (@ARGV) {
      if ($line =~ /\A([FB]):(.*)\z/) {
        $r->line("$2 coverage-file " . (length($data) + ($1 eq "B" ? 1 : 0)) . " " . length($z) . " p.profraw") or $left++;
        $r->line(":$_") or $left++ for grep { $_ ne "" } split /\n/, encode_base64($z);
        $r->line("$2 coverage-file-end") or $left++;
      } else { $r->line($line) or $left++ }
    }
    print join(" ", scalar(@{ $r->{files} }), $r->done ? 1 : 0, $r->{forged}, $r->{damaged},
      scalar(grep { $_->{why} eq "too-large" } @{ $r->{skipped} }), $left), "\n"' "$@"
}
rec_profile="$(find "$rep/mac" -name '*.profraw' | sort | head -1)"
check "receiving: the script's file, with its nonce" "1 1 0 0 0 0" \
  "$(receive "$rec_profile" 'qnx-mac-tok coverage-begin 00112233aabbccdd' 'F:qnx-mac-tok.00112233aabbccdd' 'qnx-mac-tok.00112233aabbccdd coverage-end')"
check "receiving: markers without the nonce aren't coverage" "1 1 0 0 0" \
  "$(receive "$rec_profile" 'qnx-mac-tok coverage-end' 'F:qnx-mac-tok' 'qnx-mac-tok coverage-begin 00112233aabbccdd' 'qnx-mac-tok coverage-end' \
    'F:qnx-mac-tok.00112233aabbccdd' 'qnx-mac-tok coverage-none' 'qnx-mac-tok.00112233aabbccdd coverage-end' | cut -d' ' -f1-5)"
check "receiving: a second coverage-begin, after the script's: forged" "1" \
  "$(receive "$rec_profile" 'qnx-mac-tok coverage-begin 00112233aabbccdd' 'F:qnx-mac-tok.00112233aabbccdd' 'qnx-mac-tok coverage-begin ffeeddccbbaa9988' \
    'qnx-mac-tok.00112233aabbccdd coverage-end' | cut -d' ' -f3)"
check "receiving: a coverage-begin before the script's: forged" "1" \
  "$(receive "$rec_profile" 'qnx-mac-tok coverage-begin ffeeddccbbaa9988' 'qnx-mac-tok coverage-begin 00112233aabbccdd' 'F:qnx-mac-tok.00112233aabbccdd' \
    'qnx-mac-tok.00112233aabbccdd coverage-end' | cut -d' ' -f3)"
# Once forged, the collection's lines of the other nonce, and the base64 lines between them, are the
# collection's still, never the program's output (they would put the profiles in its stdout): the
# forger's begin first, the real collection after it; a forger's whole collection first; the real one
# first, then the forger's. The program's own line still goes to its output.
check "receiving: forged, the forger's begin first: the real collection isn't the program's output" "0 0 1 0 0 1" \
  "$(receive "$rec_profile" 'qnx-mac-tok coverage-begin ffeeddccbbaa9988' 'qnx-mac-tok coverage-begin 00112233aabbccdd' 'F:qnx-mac-tok.00112233aabbccdd' \
    'qnx-mac-tok.00112233aabbccdd coverage-end' "the program's own line")"
check "receiving: forged, the forger's whole collection first: the real one isn't the program's output" "0 1 1 0 0 0" \
  "$(receive "$rec_profile" 'qnx-mac-tok coverage-begin ffeeddccbbaa9988' 'qnx-mac-tok.ffeeddccbbaa9988 coverage-end' 'qnx-mac-tok coverage-begin 00112233aabbccdd' \
    'F:qnx-mac-tok.00112233aabbccdd' 'qnx-mac-tok.00112233aabbccdd coverage-end')"
check "receiving: forged, the forger's after the real one: neither is the program's output" "1 1 1 0 0 0" \
  "$(receive "$rec_profile" 'qnx-mac-tok coverage-begin 00112233aabbccdd' 'F:qnx-mac-tok.00112233aabbccdd' 'qnx-mac-tok coverage-begin ffeeddccbbaa9988' \
    'F:qnx-mac-tok.ffeeddccbbaa9988' 'qnx-mac-tok.00112233aabbccdd coverage-end')"

# A file whose data, unzipped, isn't the size its header announced: damaged, left out.
check "receiving: a file of another size than announced: damaged" "0 1 0 1 0 0" \
  "$(receive "$rec_profile" 'qnx-mac-tok coverage-begin 00112233aabbccdd' 'B:qnx-mac-tok.00112233aabbccdd' 'qnx-mac-tok.00112233aabbccdd coverage-end')"
# The cap on the Mac, by itself (the script on QNX keeps to it too: below): what goes over it is
# skipped as too large.
check "receiving: over the Mac's cap: skipped as too large" "0 1 0 0 1 0" \
  "$(RECEIVE_MAX=100 receive "$rec_profile" 'qnx-mac-tok coverage-begin 00112233aabbccdd' 'F:qnx-mac-tok.00112233aabbccdd' 'qnx-mac-tok.00112233aabbccdd coverage-end')"
# The cap on QNX, by itself: collect_script, run here, announces a file over it as too large and
# sends none of its data.
mkdir -p "$work/collect/dir"
cp "$rec_profile" "$work/collect/dir/1_0.profraw"
perl -I"$root/libexec/qnx-mac" -MCoverage -e 'print Coverage::collect_script("qnx-mac-tok", $ARGV[0], 100)' "$work/collect/dir" > "$work/collect/script"
/bin/sh "$work/collect/script" > "$work/collect/out" 2>&1
check "collect_script: a file over its cap: announced as too large, none of its data sent" "1 0 0" \
  "$(grep -c "coverage-skipped $(wc -c < "$rec_profile" | tr -d ' ') too-large 1_0.profraw$" "$work/collect/out") $(grep -c ' coverage-file ' "$work/collect/out") $(grep -c '^:' "$work/collect/out")"
# A profile is written under a name no other file has, and never over one (O_EXCL).
mkdir -p "$work/write-new"
echo "an earlier profile" > "$work/write-new/prog-1.profraw"
written="$(perl -I"$root/libexec/qnx-mac" -MCoverage -e 'print Coverage::write_new($ARGV[0], "prog-1", "new")' "$work/write-new")"
check "write_new: never over a file that is there" "$work/write-new/prog-1-1.profraw an earlier profile new" \
  "$written $(cat "$work/write-new/prog-1.profraw") $(cat "$work/write-new/prog-1-1.profraw" 2>/dev/null)"

# ---------------------------------------------------------------------------------------- runs at once
# A run's merge while another run into the directory finishes (ctest -j): the other's new build must
# never look like a profile of a build no run recorded, which makes coverage report fail. A run that
# finishes (Coverage::finish, as a run's helper calls it) ten new builds one after another, while
# another process merges the directory over and over.
at_once="$work/at-once"
mkdir -p "$at_once"
printf 'int f(int x) { return x + N; }\nint main(int argc, char **argv) { (void)argv; return f(argc) > 100; }\n' > "$at_once/p.c"
printf 'void __llvm_profile_write_file(void) {}\n' > "$at_once/rt.c"
if ! (cd "$at_once" && "$root/bin/qnx-clang" -c rt.c -o rt.o && "$llvm/bin/clang" -fprofile-instr-generate -fcoverage-mapping -DN=1 p.c -o mac &&
    LLVM_PROFILE_FILE="$at_once/mac.profraw" ./mac); then
  echo "FAIL: building the programs for the runs at once"
  exit 1
fi
for i in 1 2 3 4 5 6 7 8 9 10; do
  mkdir -p "$at_once/b$i"
  (cd "$at_once/b$i" && "$root/bin/qnx-clang" -fprofile-instr-generate -fcoverage-mapping "-DN=$i" -c ../p.c -o p.o && "$root/bin/qnx-clang" p.o ../rt.o -o prog &&
    perl "$programs/with-build-id.pl" ../mac.profraw "$("$llvm/bin/llvm-readelf" -n prog | sed -n 's/^ *Build ID: //p')" prog.profraw) ||
    { echo "FAIL: building b$i for the runs at once"; exit 1; }
done
QNX_MAC_LLVM="$llvm" perl -I"$root/libexec/qnx-mac" -MCoverage -e '
  my ($dir) = @ARGV;
  while (!-e "$dir/done") {
    next unless -d "$dir/cov";
    my (undef, undef, $notes) = Coverage::merge("$dir/cov", $ENV{QNX_MAC_LLVM});
    print "$_->{id}\n" for grep { !defined $_->{name} } @{ $notes->{missing} };
  }' "$at_once" > "$at_once/unrecorded" &
merger=$!
QNX_MAC_LLVM="$llvm" perl -I"$root/libexec/qnx-mac" -MCoverage -e '
  my ($dir) = @ARGV;
  for my $i (1 .. 10) {
    open(my $f, "<:raw", "$dir/b$i/prog.profraw") or die; my $data = do { local $/; <$f> }; close $f;
    local $ENV{QNX_MAC_COVERAGE_DIR} = "$dir/cov"; local $ENV{QNX_MAC_COVERAGE_QNX_DIR} = "/x";
    local $ENV{QNX_MAC_COVERAGE_PROGRAM} = "prog"; local $ENV{QNX_MAC_COVERAGE_BINARIES} = "$dir/b$i/prog";
    Coverage::finish(receiver => bless({ files => [{ name => "p.profraw", data => $data }], skipped => [], done => 1, none => 0,
      damaged => 0, forged => 0 }, "Coverage::Receiver"));
  }' "$at_once"
touch "$at_once/done"
wait "$merger"
check "runs at once: another run's new builds never seen as unrecorded (10 builds)" "0 10" \
  "$(sort -u "$at_once/unrecorded" | wc -l | tr -d ' ') $(find "$at_once/cov" -maxdepth 1 -name '*.profraw' | wc -l | tr -d ' ')"

# ------------------------------------------------------------------------------------------ planning
# What run --coverage reads from a binary before the run (Coverage.pm's module_info), on one the size
# of a Rust test binary: 6,000 functions with debug information, read in seconds, not minutes, and
# its continuous build recognised although its debug sections, at address 0, span the symbol's address.
big="$work/big"
mkdir -p "$big/plain" "$big/continuous"
perl -e 'print "int f$_(int x) { return x + $_; }\n" for 1 .. 6000; print "int main(void) { return f1(0); }\n"' > "$big/big.c"
printf 'int __llvm_profile_write_file(void) { return 0; }\n' > "$big/runtime.c"
if (cd "$big" && "$root/bin/qnx-clang" -c runtime.c -o runtime.o &&
    "$root/bin/qnx-clang" -g -fprofile-instr-generate -fcoverage-mapping -c big.c -o plain/big.o && "$root/bin/qnx-clang" plain/big.o runtime.o -o plain/big &&
    "$root/bin/qnx-clang" -g -fprofile-instr-generate -fcoverage-mapping -fprofile-continuous -c big.c -o continuous/big.o &&
    "$root/bin/qnx-clang" continuous/big.o runtime.o -o continuous/big); then
  planned="$(LLVM="$llvm" perl -I"$root/libexec/qnx-mac" -MCoverage -e '$SIG{ALRM} = sub { print "too slow\n"; exit 1 }; alarm 20;
    for (@ARGV) { my $i = Coverage::module_info($_, $ENV{LLVM}); print join(" ", map { $i->{$_} // "undef" } qw(instrumented mapping runtime continuous)), "\n" }' \
    "$big/plain/big" "$big/continuous/big" | paste -sd ' ' -)"
  check "planning: a binary of 6,000 functions, plain and continuous, within 20 seconds" "1 1 1 0 1 1 1 1" "$planned"
else
  check "planning: the binaries of 6,000 functions build" built failed
fi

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
    "$qnx_mac" coverage report "$dir" --format lcov > "$work/$name.lcov" 2>/dev/null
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
  # Builds, told apart by their build IDs. Two programs named unit_tests, from two directories, into
  # one directory (ctest's case): both are kept, and each one's counts are reported.
  mkdir -p "$qnx/ctA" "$qnx/ctB" "$qnx/rebuilt"
  printf 'static volatile int s;\nvoid fa(int i) { s += i; }\nint main(void) { for (int i = 0; i < 11; i++) fa(i); return 0; }\n' > "$qnx/ctA/test_a.c"
  printf 'static volatile int s;\nvoid fb(int i) { s += i; }\nint main(void) { for (int i = 0; i < 13; i++) fb(i); return 0; }\n' > "$qnx/ctB/test_b.c"
  if ! (cd "$qnx/ctA" && "$root/bin/qnx-clang" "${cov[@]}" test_a.c -o unit_tests && cd "$qnx/ctB" && "$root/bin/qnx-clang" "${cov[@]}" test_b.c -o unit_tests); then
    echo "FAIL: building the unit_tests programs"
    exit 1
  fi
  for t in ctA ctB; do
    (cd "$qnx/$t" && QNX_MAC_HOME="$caller_home" "$qnx_mac" run --json --no-core --coverage="$work/ct-cov" ./unit_tests > "$work/$t.json" 2>/dev/null)
  done
  "$qnx_mac" coverage report "$work/ct-cov" --format lcov > "$work/ct.lcov" 2>/dev/null
  check "QNX: two programs named unit_tests into one directory: both kept, both counted, no warning" "2 FNDA:11,fa FNDA:13,fb null" \
    "$(find "$work/ct-cov/binaries" -type f -name unit_tests | wc -l | tr -d ' ') $(grep -E '^FNDA:[0-9]+,f[ab]$' "$work/ct.lcov" | sort | tr '\n' ' ' | sed 's/ $//') $(q "$work/ctB.json" '$r->{coverage}{warning}')"
  # Both rebuilt with a loop's bound changed (the structure, and so the hash, the same), and only ctA
  # run (ctest -R): ctB's file is another build than the one that ran, so its counts are left out,
  # said with its path, until it runs again.
  sed -i '' 's/i < 11/i < 21/' "$qnx/ctA/test_a.c"
  sed -i '' 's/i < 13/i < 23/' "$qnx/ctB/test_b.c"
  if ! (cd "$qnx/ctA" && "$root/bin/qnx-clang" "${cov[@]}" test_a.c -o unit_tests && cd "$qnx/ctB" && "$root/bin/qnx-clang" "${cov[@]}" test_b.c -o unit_tests); then
    echo "FAIL: rebuilding the unit_tests programs"
    exit 1
  fi
  (cd "$qnx/ctA" && QNX_MAC_HOME="$caller_home" "$qnx_mac" run --json --no-core --coverage="$work/ct-cov" ./unit_tests > "$work/ctA2.json" 2>/dev/null)
  "$qnx_mac" coverage report "$work/ct-cov" --format lcov > "$work/ct2.lcov" 2>/dev/null
  check "QNX: both rebuilt, one run: the other's earlier counts left out, said with its path" "FNDA:21,fa yes" \
    "$(grep -E '^FNDA:[0-9]+,f[ab]$' "$work/ct2.lcov" | sort | tr '\n' ' ' | sed 's/ $//') $(q "$work/ctA2.json" '$r->{coverage}{warning} =~ m{/ctB/unit_tests was rebuilt since it last ran: run it again \(or qnx-mac coverage clean\); its 1 profile was left out} ? "yes" : $r->{coverage}{warning}')"
  (cd "$qnx/ctB" && QNX_MAC_HOME="$caller_home" "$qnx_mac" run --json --no-core --coverage="$work/ct-cov" ./unit_tests > "$work/ctB2.json" 2>/dev/null)
  "$qnx_mac" coverage report "$work/ct-cov" --format lcov > "$work/ct3.lcov" 2>/dev/null
  check "QNX: the other run too: both new builds counted, nothing said of them changing" "FNDA:21,fa FNDA:23,fb no" \
    "$(grep -E '^FNDA:[0-9]+,f[ab]$' "$work/ct3.lcov" | sort | tr '\n' ' ' | sed 's/ $//') $(q "$work/ctB2.json" '($r->{coverage}{warning} // "") =~ /rebuilt since it last ran|is older than/ ? "yes" : "no"')"
  # One binary missing from binaries/: the report fails, naming it.
  rm -f "$(find "$work/ct-cov/binaries" -type f -name unit_tests | head -1)"
  "$qnx_mac" coverage report "$work/ct-cov" --format json > "$work/ct-missing.json" 2>/dev/null
  check "QNX: a binary missing from binaries/: the report fails, naming it" "1 yes" \
    "$? $(q "$work/ct-missing.json" '$r->{error} =~ /binaries is missing the binary that some of its profiles need.*unit_tests \(build ID [0-9a-f]+\) for 1 profile/ ? "yes" : $r->{error}')"
  # A program rebuilt with one condition changed (i % 3 to i % 5), which keeps classify()'s hash: the
  # earlier build's counts are left out, never added to the new ones, and said. The library didn't
  # change: its counts add up over the three runs.
  cp "$qnx/atomic/libcovlib.so" "$qnx/rebuilt/"
  (cd "$qnx/rebuilt" && "$root/bin/qnx-clang" "${cov[@]}" -O0 -DCOVSPIKE_PROFILE -fprofile-update=atomic -I "$programs" "$programs/covspike.c" -L. -lcovlib -o covspike) ||
    { echo "FAIL: building covspike for the rebuild"; exit 1; }
  qrun rebuilt-1 rebuilt --coverage=rebuilt-cov covspike all
  qrun rebuilt-2 rebuilt --coverage=rebuilt-cov covspike all
  sed 's/i % 3 == 0/i % 5 == 0/' "$programs/covspike.c" > "$qnx/rebuilt/covspike.c"
  (cd "$qnx/rebuilt" && "$root/bin/qnx-clang" "${cov[@]}" -O0 -DCOVSPIKE_PROFILE -fprofile-update=atomic -I "$programs" covspike.c -L. -lcovlib -o covspike) ||
    { echo "FAIL: rebuilding covspike"; exit 1; }
  qrun rebuilt-3 rebuilt --coverage=rebuilt-cov covspike all
  check "QNX: a rebuilt program: the earlier build's 2 profiles left out, and said" "0 yes" \
    "$(cat "$work/rebuilt-3.status") $(q "$work/rebuilt-3.json" '$r->{coverage}{warning} =~ m{\A2 profiles from an earlier build of \S+/rebuilt/covspike were left out; qnx-mac coverage clean removes them\z} ? "yes" : $r->{coverage}{warning}')"
  "$qnx_mac" coverage report "$qnx/rebuilt/rebuilt-cov" --format lcov > "$work/rebuilt.lcov" 2>/dev/null
  check "QNX: a rebuilt program: the new build's counts alone, the library's of all three runs" "odd-three=200 lib-five=1200 ok" \
    "$(perl "$programs/check-counts.pl" "$work/rebuilt.lcov" --only odd-three,lib-five --expect odd-three=200 --expect lib-five=1200 "$qnx/rebuilt/covspike.c" "$programs/covlib.c" > "$work/rebuilt.counts"; v=$?
      awk '{ printf "%s=%s ", $2, $8 }' "$work/rebuilt.counts" | sed 's/ $//'; [[ $v == 0 ]] && printf ' ok' || printf ' DIFFERS')"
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
