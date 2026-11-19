#!/bin/bash
# Reproduces the results of docs/design/coverage.md: compiler-rt's profile runtime built for QNX, a
# program built with coverage by qnx-clang and run on QNX, and its counts checked on the Mac.
#
# Usage: reproduce.sh [--vm] [--rust]
#   (none)   build the runtime and the spike; run `covspike dump` in a one-shot boot, bring the
#            profile back over QNX's console and check its counts with llvm-profdata and llvm-cov
#   --vm     also run the hard cases in a persistent VM of a scratch QNX_MAC_HOME (fork, threads,
#            a crash, a timeout, _exit, continuous mode, gcov), fetch the files over SSH and check
#            each case's counts against what the design says it gives; then time the benchmark
#   --rust   with --vm: cargo test of rust/ with -C instrument-coverage and profiler_builtins built
#            by -Z build-std from the runtime; set QNX_MAC_SPIKE_CARGO_LOCK to a directory to take
#            as a lock (mkdir) around the cargo command
#
# Everything goes under build/coverage at the repository's root: the llvm-project checkout, the
# runtime, the builds and a scratch QNX_MAC_HOME whose qnx800 links to the target files, which
# qnx-mac run only reads. Needs the installed SDP (qnx-mac doctor), git and the network once.
# Exits 1 if a check fails. A spike for the design, not part of qnx-mac.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../../.." && pwd)"
# The programs, which tests/coverage.sh uses too.
programs="$root/tests/coverage"
work="$root/build/coverage"
llvm="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin"
qnx_mac="$root/bin/qnx-mac"
rt="$work/runtime/libclang_rt.profile.a"
vm=false
rust=false
for arg in "$@"; do
  case "$arg" in
    --vm) vm=true ;;
    --rust) rust=true ;;
    *) echo "usage: reproduce.sh [--vm] [--rust]" >&2; exit 2 ;;
  esac
done
[[ "$rust" == false || "$vm" == true ]] || { echo "reproduce.sh: --rust needs --vm" >&2; exit 2; }

failures=0
note() { printf '\n== %s\n' "$*"; }
fail() { echo "  FAILED: $*"; failures=$((failures + 1)); }

note "the runtime"
/bin/bash "$here/build-runtime.sh" "$work"

# Builds the spike program and its shared library. Usage: build <dir> instr|gcov|none <compile flags...>
# The runtime goes into both, as Clang's driver does on Linux: each module has its own copy, with
# hidden symbols, and writes its own profile. -u pulls in the part that writes it at exit, which
# qnx-clang's link (lld, without Clang's driver) doesn't ask for itself.
build() {
  local dir="$work/$1" kind="$2" link=()
  shift 2
  case "$kind" in
    instr) link=("$rt" -u __llvm_profile_runtime) ;;
    gcov) link=("$rt") ;;
  esac
  rm -rf "$dir"
  mkdir -p "$dir"
  (
    cd "$dir"
    "$root/bin/qnx-clang" "$@" -fPIC -c "$programs/covlib.c" -o covlib.o
    "$root/bin/qnx-clang" -shared covlib.o -o libcovlib.so ${link[@]+"${link[@]}"}
    "$root/bin/qnx-clang" "$@" -I "$programs" -c "$programs/covspike.c" -o covspike.o
    "$root/bin/qnx-clang" covspike.o -o covspike -L. -lcovlib ${link[@]+"${link[@]}"}
  )
}
source_based=(-g -O0 -fprofile-instr-generate -fcoverage-mapping -DCOVSPIKE_PROFILE)
note "the spike, built seven ways"
build instr instr "${source_based[@]}"
build atomic instr "${source_based[@]}" -fprofile-update=atomic
build continuous instr "${source_based[@]}" -fprofile-continuous
build gcov gcov -g -O0 --coverage
build plain-O2 none -O2
build instr-O2 instr -O2 -fprofile-instr-generate -fcoverage-mapping -DCOVSPIKE_PROFILE
build gcov-O2 gcov -O2 --coverage
for dir in plain-O2 instr-O2 gcov-O2; do
  cp "$work/$dir/covspike" "$work/$dir/covspike.stripped"
  "$root/bin/qnx-strip" "$work/$dir/covspike.stripped"
  printf '  %-9s covspike %6d bytes, stripped %6d; libcovlib.so %6d\n' "$dir" "$(wc -c < "$work/$dir/covspike")" \
    "$(wc -c < "$work/$dir/covspike.stripped")" "$(wc -c < "$work/$dir/libcovlib.so")"
done

# Merges a case's raw profiles and checks the counts. Usage: check_profile <case> <build> <checker args...>
check_profile() {
  local name="$1" dir="$work/$2" out="$work/results"
  shift 2
  local files=("$out/files/$name"/*.profraw)
  if [[ ! -e "${files[0]}" ]]; then
    fail "$name: no profile was written"
    return
  fi
  "$llvm/llvm-profdata" merge -o "$out/$name.profdata" "${files[@]}"
  "$llvm/llvm-cov" export -format=lcov "$dir/covspike" -object "$dir/libcovlib.so" \
    -instr-profile="$out/$name.profdata" > "$out/$name.lcov"
  perl "$programs/check-counts.pl" "$out/$name.lcov" "$@" "$programs/covspike.c" "$programs/covlib.c" || fail "$name: counts"
}
# The same for gcov's .gcda files, read with the .gcno files from the build.
check_gcov() {
  local name="$1" out="$work/results"
  shift
  local files=("$out/files/$name"/*.gcda)
  if [[ ! -e "${files[0]}" ]]; then
    fail "$name: no .gcda file was written"
    return
  fi
  rm -rf "$out/$name.gcov"
  mkdir "$out/$name.gcov"
  cp "$work/gcov"/*.gcno "${files[@]}" "$out/$name.gcov/"
  (cd "$out/$name.gcov" && "$llvm/llvm-cov" gcov -o . "$programs/covspike.c" "$programs/covlib.c" > summary.txt)
  perl "$here/gcov-lcov.pl" "$out/$name.gcov"/*.gcov > "$out/$name.lcov"
  perl "$programs/check-counts.pl" "$out/$name.lcov" "$@" "$programs/covspike.c" "$programs/covlib.c" || fail "$name: counts"
}
# Checks that a case left no file. The runtime makes the directory as the program starts, so it may
# be there, empty. Usage: check_none <case>
check_none() {
  local found=""
  [[ ! -d "$work/results/files/$1" ]] || found="$(ls -A "$work/results/files/$1")"
  if [[ -n "$found" ]]; then
    fail "$1: files were written: $found"
  else
    echo "  no file, as expected"
  fi
}

# A scratch QNX_MAC_HOME, so that nothing touches the person's VM, image or core store.
home="$work/home"
mkdir -p "$home"
[[ -e "$home/qnx800" ]] || ln -s "${QNX_MAC_SYSROOT:-$HOME/.qnx-mac/qnx800}" "$home/qnx800"
export QNX_MAC_HOME="$home"
rm -rf "$work/results"
mkdir -p "$work/results/files"

note "one-shot boot: covspike dump, the profile back over the console"
(cd "$work/instr" && "$qnx_mac" run --no-core --file libcovlib.so covspike dump) > "$work/results/dump.out"
sed -n '/^covspike-profile [0-9]/,/^covspike-profile-end/p' "$work/results/dump.out" | sed -n 's/^://p' |
  base64 -d | gunzip > "$work/results/dump.profraw"
echo "  $(sed -n 's/^covspike-profile \([0-9]*\)$/\1/p' "$work/results/dump.out") bytes of profile, $(grep -c '^:' "$work/results/dump.out") lines of base64"
mkdir -p "$work/results/files/dump"
mv "$work/results/dump.profraw" "$work/results/files/dump/"
"$llvm/llvm-profdata" show --binary-ids "$work/results/files/dump/dump.profraw" | sed -n '/Binary IDs/,$p' | sed 's/^/  /'
check_profile dump instr --only even,odd-three,other,never

if [[ "$vm" == true ]]; then
  running="$(pgrep -x qemu-system-aarch64 | wc -l | tr -d ' ')"
  [[ "$running" -lt 2 ]] || { echo "reproduce.sh: $running QNX VMs are running; this Mac takes two at most" >&2; exit 1; }
  note "persistent VM (scratch QNX_MAC_HOME)"
  "$qnx_mac" vm start
  trap '"$qnx_mac" vm stop >/dev/null 2>&1 || true' EXIT
  "$qnx_mac" vm shell -- rm -rf /data/cov
  # Usage: case <name> <build> <timeout> [--env ...] <mode>. The status is the program's.
  case_run() {
    local name="$1" dir="$2" timeout="$3" status=0
    shift 3
    (cd "$work/$dir" && "$qnx_mac" run --no-core --timeout "$timeout" --file libcovlib.so "${@:1:$#-1}" covspike "${@: -1}") \
      > "$work/results/$name.out" 2> "$work/results/$name.err" || status=$?
    echo "  ran $name: status $status"
  }
  p=LLVM_PROFILE_FILE=/data/cov
  # gcov writes each .gcda at its object's path on the Mac; QNX gets the file name alone.
  strip="$(printf '%s' "$work/gcov" | tr -cd / | wc -c | tr -d ' ')"
  case_run pid instr 120 --env "$p/pid/%p.profraw" all
  case_run module instr 120 --env "$p/module/%m.profraw" all
  case_run threads instr 120 --env "$p/threads/%m.profraw" threads
  case_run atomic atomic 120 --env "$p/atomic/%m.profraw" threads
  case_run crash instr 120 --env "$p/crash/%m.profraw" crash
  case_run abort instr 120 --env "$p/abort/%m.profraw" abort
  case_run exit instr 120 --env "$p/exit/%m.profraw" _exit
  case_run timeout instr 15 --env "$p/timeout/%m.profraw" hang
  case_run flush instr 15 --env "$p/flush/%m.profraw" flush
  case_run continuous-crash continuous 120 --env "$p/continuous-crash/%c%m.profraw" crash
  case_run continuous-timeout continuous 15 --env "$p/continuous-timeout/%c%m.profraw" hang
  case_run continuous-all continuous 120 --env "$p/continuous-all/%c%m.profraw" all
  case_run gcov gcov 120 --env GCOV_PREFIX=/data/cov/gcov --env GCOV_PREFIX_STRIP="$strip" all
  case_run gcov-crash gcov 120 --env GCOV_PREFIX=/data/cov/gcov-crash --env GCOV_PREFIX_STRIP="$strip" crash
  # No LLVM_PROFILE_FILE: default.profraw in the working directory, which qnx-mac run removes.
  case_run default instr 120 all
  for dir in plain-O2 instr-O2 gcov-O2; do
    (cd "$work/$dir" && "$qnx_mac" run --json --no-core --file libcovlib.so --env LLVM_PROFILE_FILE=/tmp/bench.profraw \
      --env GCOV_PREFIX=/tmp/bench covspike bench 100000) > "$work/results/bench-$dir.json"
    printf '  bench %-9s %s s\n' "$dir" "$(perl -MJSON::PP -0e 'print decode_json(<>)->{run_seconds}' "$work/results/bench-$dir.json")"
  done
  if [[ "$rust" == true ]]; then
    note "Rust: cargo test with -C instrument-coverage"
    rust_work="$work/rust"
    rm -rf "$rust_work"
    cp -R "$programs/rust" "$rust_work"
    mkdir -p "$rust_work/.cargo"
    # qnx-mac cargo's settings, with profiler_builtins added to build-std, and coverage for this
    # package only (in RUSTFLAGS it would reach core, which can't be instrumented).
    "$qnx_mac" cargo --env "$p/rust/%m.profraw" --print-config |
      sed 's/^build-std = \["std", "panic_unwind", "panic_abort"\]$/build-std = ["std", "panic_unwind", "panic_abort", "profiler_builtins"]\
build-std-features = ["panic-unwind", "profiler"]\
profile-rustflags = true/' > "$rust_work/.cargo/config.toml"
    printf '\n[profile.dev.package.covspike]\nrustflags = ["-C", "instrument-coverage"]\n' >> "$rust_work/.cargo/config.toml"
    lock="${QNX_MAC_SPIKE_CARGO_LOCK:-}"
    if [[ -n "$lock" ]]; then until mkdir "$lock" 2> /dev/null; do sleep 20; done; fi
    status=0
    (cd "$rust_work" && RUSTC_BOOTSTRAP=1 LLVM_PROFILER_RT_LIB="$rt" cargo test --message-format=json-render-diagnostics) \
      > "$work/results/cargo.json" 2> "$work/results/cargo.err" || status=$?
    [[ -z "$lock" ]] || rmdir "$lock"
    echo "  cargo test: status $status"
    [[ "$status" == 0 ]] || fail "cargo test: status $status"
  fi
  "$qnx_mac" vm shell -- tar cf - -C /data/cov . > "$work/results/files.tar"
  tar xf "$work/results/files.tar" -C "$work/results/files"
  "$qnx_mac" vm stop
  trap - EXIT

  note "%p, the program and its library append to one file; fork() counts what ran before it twice"
  check_profile pid instr --expect even=1000 --expect odd-three=334 --expect other=666 --expect worker=any \
    --expect lib-five=400 --expect lib-other=1600
  note "%m, one file per module, merged across processes; the same counts"
  check_profile module instr --expect even=1000 --expect odd-three=334 --expect other=666 --expect worker=any \
    --expect lib-five=400 --expect lib-other=1600
  note "threads: plain counters race, counts are lost"
  check_profile threads instr --only worker --expect worker=any
  note "threads with -fprofile-update=atomic: exact"
  check_profile atomic atomic --only worker
  for name in crash abort exit timeout default; do
    note "$name: nothing written"
    check_none "$name"
  done
  note "flush: __llvm_profile_write_file() from the program, then killed at the timeout"
  check_profile flush instr --only even,odd-three,other
  note "continuous mode (%c): a crash keeps the counts"
  check_profile continuous-crash continuous --only even,odd-three,other
  note "continuous mode: a program killed at the timeout keeps them"
  check_profile continuous-timeout continuous --only even,odd-three,other
  note "continuous mode with fork(): one set of counters for both processes, and the parent's code after fork() shows 0"
  check_profile continuous-all continuous --expect worker=any --expect parent-wait=0
  note "gcov: exact in the program (Clang's __gcov_fork resets the child's counters); the library's doubled"
  check_gcov gcov --expect worker=any --expect lib-five=400 --expect lib-other=1600
  note "gcov: a crash writes nothing"
  check_none gcov-crash
  if [[ "$rust" == true ]]; then
    note "Rust: both test binaries' profiles merged"
    binaries=()
    while IFS= read -r line; do binaries+=("$line"); done < <(perl -MJSON::PP -ne \
      'my $m = eval { decode_json($_) } or next; print "$m->{executable}\n" if ($m->{reason} // "") eq "compiler-artifact" && $m->{executable} && $m->{target}{name} =~ /\A(covspike|threads)\z/' \
      "$work/results/cargo.json")
    "$llvm/llvm-profdata" merge -o "$work/results/rust.profdata" "$work/results/files/rust"/*.profraw
    objects=()
    for binary in "${binaries[@]:1}"; do objects+=(-object "$binary"); done
    "$llvm/llvm-cov" export -format=lcov "${binaries[0]}" ${objects[@]+"${objects[@]}"} \
      -instr-profile="$work/results/rust.profdata" > "$work/results/rust.lcov"
    perl "$programs/check-counts.pl" "$work/results/rust.lcov" "$programs/rust/src/lib.rs" || fail "rust: counts"
  fi
fi

if [[ "$failures" -gt 0 ]]; then
  printf '\n%d checks failed\n' "$failures"
  exit 1
fi
printf '\nall checks passed\n'
