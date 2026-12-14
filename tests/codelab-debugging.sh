#!/bin/bash
# Follows the debugging codelab (docs/codelabs/debugging.md) on real QNX 8.0 in QEMU, in a persistent VM
# of its own (a scratch QNX_MAC_HOME under build/tests, so that it doesn't touch yours): a project from
# qnx-mac new c with the codelab's starting code (docs/codelabs/debugging/start), then each fix as the
# codelab makes it. It checks that each bug shows up as the codelab says and is gone after its fix:
#   the crash, SIGSEGV in atoi, its core and core show's line;
#   librcheck's four overruns in strcpy and four leaks, and none after the fix;
#   the wrong total, with GDB from the command line and through VS Code's debug adapter (skipped
#   without the Microsoft C/C++ extension): the workers' shares and main's split;
#   the workers waiting on the mutex in a kernel trace, and running together after the fix;
#   the lines the tests never run, with code coverage (skipped without QNX_MAC_COVERAGE_SOURCES, an
#   llvm-project checkout, as tests/coverage.sh does: no test fetches the runtime's sources).
# The fixes lead to docs/codelabs/debugging/src/tally.c byte for byte, and every C and CMake block of
# the codelab is in one of the states it passes through. Takes about four minutes. Needs the
# installed SDP.
# The queries are Perl, in single quotes, and so are the texts of GDB's values ($1 = 10).
# shellcheck disable=SC2016
set -uo pipefail
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd -P)"
qnx_mac="$root/bin/qnx-mac"
codelab="$root/docs/codelabs/debugging.md"
code="$root/docs/codelabs/debugging"
out="$root/build/tests/codelab-debugging"
failures=0

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}
has() {  # Usage: has <name> <text, which may hold newlines> <file>
  if TEXT="$2" perl -e 'local $/; open(my $f, "<", $ARGV[0]) or exit 1; exit(index(<$f>, $ENV{TEXT}) >= 0 ? 0 : 1)' "$3"; then
    echo "ok: $1"
  else
    echo "FAIL: $1: no [$2] in $3:"
    sed 's/^/    /' "$3" | tail -25
    failures=$((failures + 1))
  fi
}
has_line() {  # Usage: has_line <name> <extended regular expression for a whole line> <file>
  if grep -qxE -- "$2" "$3"; then
    echo "ok: $1"
  else
    echo "FAIL: $1: no line matching [$2] in $3:"
    sed 's/^/    /' "$3" | tail -25
    failures=$((failures + 1))
  fi
}
# Evaluates a Perl expression with $j, the file's JSON; prints the result, a list joined with ",".
query() {
  perl -MJSON::PP -e '
    local $/; open(my $f, "<", $ARGV[0]) or die "cannot read $ARGV[0]\n";
    our $j = JSON::PP->new->utf8->decode(<$f>);
    sub b { JSON::PP::is_bool($_[0]) ? ($_[0] ? "true" : "false") : defined $_[0] ? $_[0] : "null" }
    sub thread { my ($name) = @_; my ($x) = grep { ($_->{name} // "") eq $name } @{$j->{trace}{process}{threads}}; $x }
    my @r = eval $ARGV[1]; die $@ if $@;
    print join(",", map { b($_) } @r);' "$1" "$2" 2>&1
}
# Replaces the one place in <file> that holds <from> with <to>, as the codelab tells the reader to;
# fails if <from> isn't there exactly once. Usage: edit <file> <from> <to>
edit() {
  FROM="$2" TO="$3" perl -e '
    my $file = shift; open(my $f, "<", $file) or die "$file: $!\n"; my $t = do { local $/; <$f> };
    my $n = () = $t =~ /\Q$ENV{FROM}\E/g;
    die "the code to replace is in $file $n times, not once:\n$ENV{FROM}\n" unless $n == 1;
    substr($t, index($t, $ENV{FROM}), length $ENV{FROM}) = $ENV{TO};
    open(my $o, ">", $file) or die "$file: $!\n"; print $o $t;' "$1" || { echo "FAIL: an edit of the codelab doesn't apply"; exit 1; }
}

# The person's target files, found before QNX_MAC_HOME points at the scratch home. The scratch home
# gets target files of its own, as tests/new.sh makes them: qnx-mac new writes a .clangd at their
# root, and must never write it through a link into the person's.
real_sysroot="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}"
[[ -d "$real_sysroot/target/qnx/usr/include" ]] || { echo "codelab-debugging: no QNX target files in $real_sysroot: run qnx-mac setup"; exit 1; }
# Tests never write to the person's core store: the crash is kept in the scratch home's, and the
# person's is checked to be unchanged at the end.
user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null)"
coverage_sources="${QNX_MAC_COVERAGE_SOURCES:-}"
# A reader builds without a compiler cache: through one (QNX_MAC_COMPILER_LAUNCHER, ccache with a
# base_dir) the debug information names the sources by relative paths (../src/tally.c), which isn't
# what the codelab's reader sees in core show, GDB and librcheck's stacks.
unset QNX_MAC_SYSROOT QNX_MAC_CORE_STORE QNX_MAC_CMAKE_TOOLCHAIN QNX_MAC_COVERAGE QNX_MAC_COVERAGE_SOURCES TALLY_THREADS QNX_MAC_COMPILER_LAUNCHER
rm -rf "$out"
mkdir -p "$out/home/qnx800/target/qnx/usr" || exit 1
cp -R "$real_sysroot/target/qnx/usr/include" "$out/home/qnx800/target/qnx/usr/" || exit 1
ln -s "$real_sysroot/target/qnx/aarch64le" "$out/home/qnx800/target/qnx/aarch64le"
ln -s "$real_sysroot/gcc" "$out/home/qnx800/gcc"
export QNX_MAC_HOME="$out/home"

# The codelab's code, state by state: start, then after each fix.
states="$out/states"
mkdir -p "$states"
cp "$code/start/src/tally.c" "$states/0-start.c"
cp "$states/0-start.c" "$states/1-crash.c"
edit "$states/1-crash.c" '    int threads = atoi(getenv("TALLY_THREADS"));
' '    const char *setting = getenv("TALLY_THREADS");
    int threads = setting ? atoi(setting) : 4;
    if (threads < 1) {
        fprintf(stderr, "tally: TALLY_THREADS must be a number above 0, not %s\n", setting);
        return 2;
    }
'
cp "$states/1-crash.c" "$states/2-heap.c"
edit "$states/2-heap.c" 'malloc(strlen(name));' 'malloc(strlen(name) + 1);'
edit "$states/2-heap.c" '    for (int t = 0; t < threads; t++) pthread_join(jobs[t].thread, NULL);
' '    for (int t = 0; t < threads; t++) {
        pthread_join(jobs[t].thread, NULL);
        free(jobs[t].name);
    }
'
cp "$states/2-heap.c" "$states/3-split.c"
edit "$states/3-split.c" '    size_t share = n / threads;
' '    size_t share = n / threads, first = 0;
'
edit "$states/3-split.c" '        jobs[t].values = values + t * share;
        jobs[t].count = share;
' '        // The first n % threads workers take one number more, so that every number is taken.
        jobs[t].values = values + first;
        jobs[t].count = (size_t)t < n % threads ? share + 1 : share;
        first += jobs[t].count;
'
cp "$states/3-split.c" "$states/4-lock.c"
edit "$states/4-lock.c" '    for (size_t i = 0; i < job->count; i++) {
        pthread_mutex_lock(&total_lock);
        total += measure(job->values[i]);
        pthread_mutex_unlock(&total_lock);
    }
' '    long sum = 0;
    for (size_t i = 0; i < job->count; i++) sum += measure(job->values[i]);
    // Only the update of the shared total needs the lock.
    pthread_mutex_lock(&total_lock);
    total += sum;
    pthread_mutex_unlock(&total_lock);
'
check "the codelab's fixes lead to the finished src/tally.c" same "$(cmp -s "$states/4-lock.c" "$code/src/tally.c" && echo same || echo differs)"

# Every C block of the codelab is in one of those states, and every CMake block in the start's or the
# finished CMakeLists.txt, so that what the reader copies is what this test runs. The lines the
# codelab shows by number are checked the same way.
perl -e '
  my ($md, @files) = @ARGV;
  open(my $f, "<", $md) or die "$md: $!\n"; my $text = do { local $/; <$f> };
  my %have = map { my $p = $_; open(my $g, "<", $p) or die "$p: $!\n"; ($p => do { local $/; <$g> }) } @files;
  my ($n, $bad) = (0, 0);
  while ($text =~ /^```(c|cmake)\n(.*?)^```$/msg) {
    my ($lang, $block) = ($1, $2); $n++;
    my @in = grep { ($lang eq "c") == ($_ =~ /\.c\z/) && index($have{$_}, $block) >= 0 } @files;
    next if @in;
    $bad++; print "not in any state: ```$lang block $n:\n$block";
  }
  print "blocks: $n checked, $bad not found\n";' "$codelab" "$states"/*.c "$code/start/CMakeLists.txt" "$code/CMakeLists.txt" >"$out/blocks.out" 2>&1
has_line "every C and CMake block of the codelab is in the code it runs" 'blocks: [1-9][0-9]* checked, 0 not found' "$out/blocks.out"
line_of() { grep -nF -- "$2" "$states/$1" | head -1 | cut -d: -f1; }

# The reader's project: qnx-mac new c, the template's own code removed, the codelab's start put in.
(cd "$out" && "$qnx_mac" new c tally) >"$out/new.out" 2>&1 || { echo "FAIL: qnx-mac new c tally:"; cat "$out/new.out"; exit 1; }
project="$out/tally"
# The project's path as an extended regular expression, for the lines that name its sources.
project_re="$(printf '%s' "$project" | sed 's/[][\.*^$+?(){}|]/\\&/g')"
for file in CMakePresets.json cmake/qnx-mac.cmake .gitignore; do
  check "the codelab's $file is the one qnx-mac new writes" same \
    "$(cmp -s "$project/$file" "$code/$file" && echo same || echo differs)"
done
rm -r "$project/include" "$project/tests" "$project/src/main.c" "$project/README.md"
cp "$code/start/CMakeLists.txt" "$project/CMakeLists.txt"
cp "$states/0-start.c" "$project/src/tally.c"
build() {  # Usage: build <state>: puts it in the project and builds it with the qnx preset
  cp "$states/$1" "$project/src/tally.c"
  (cd "$project" && cmake --preset qnx && cmake --build --preset qnx) >"$out/build.out" 2>&1 ||
    { echo "FAIL: build of $1:"; tail -20 "$out/build.out"; exit 1; }
  check "$1 builds with no warning" "" "$(grep -i 'warning:' "$out/build.out")"
}
numbers=(1 2 3 4 5 6 7 8 9 10)
run() {  # Usage: run <name> [qnx-mac run options...]: build/tally with the codelab's numbers
  local name="$1"
  shift
  (cd "$project" && "$qnx_mac" run "$@" build/tally "${numbers[@]}") >"$out/$name.out" 2>"$out/$name.err"
  status=$?
}

before="$("$qnx_mac" vm status --json 2>/dev/null)"
if [[ "$before" == *'"state":"running"'* || "$before" == *'"state":"starting"'* ]]; then
  echo "codelab-debugging: the scratch home's VM is already running; stop it (QNX_MAC_HOME=$QNX_MAC_HOME qnx-mac vm stop)" >&2
  exit 2
fi
trap '"$qnx_mac" vm stop >/dev/null 2>&1' EXIT
"$qnx_mac" vm start >"$out/vm.out" 2>&1 || { echo "codelab-debugging: couldn't start the persistent VM:"; tail -5 "$out/vm.out"; exit 1; }

# 1. The crash: TALLY_THREADS isn't set, getenv gives NULL and atoi reads through it.
build 0-start.c
run crash
check "the start crashes with SIGSEGV" 139 "$status"
has "run says where the core is" "qnx-mac: core file kept as tally-" "$out/crash.err"
(cd "$project" && "$qnx_mac" core show latest) >"$out/core.out" 2>&1
check "core show succeeds" 0 "$?"
has "core show: the signal" "SIGSEGV, process" "$out/core.out"
has "core show: the crash is in atoi" " atoi (" "$out/core.out"
has_line "core show: main's line is the getenv's" "  #[0-9]+  0x[0-9a-f]+ main \(argc=11, argv=0x[0-9a-f]+\) at $project_re/src/tally\.c:$(line_of 0-start.c 'atoi(getenv')" "$out/core.out"

# 2. The heap: four strcpy overruns of an 8-byte block, and four leaks of 8 bytes.
build 1-crash.c
run total
check "after the crash's fix: the program runs" 0 "$status"
has_line "after the crash's fix: the total is wrong" 'tally: n=10 threads=4 total=36 time=[0-9.]+s' "$out/total.out"
run memcheck --json --memcheck --memcheck-stacks
check "memcheck: the program's status" 0 "$status"
check "memcheck: four errors, four leaks of 8 bytes" "4 4 32" "$(query "$out/memcheck.out" '"$j->{memcheck}{error_count} $j->{memcheck}{leak_count} $j->{memcheck}{leaked_bytes}"')"
check "memcheck: each error is in strcpy, at its line" \
  "strcpy:$(line_of 1-crash.c 'strcpy(jobs[t].name'),strcpy:$(line_of 1-crash.c 'strcpy(jobs[t].name'),strcpy:$(line_of 1-crash.c 'strcpy(jobs[t].name'),strcpy:$(line_of 1-crash.c 'strcpy(jobs[t].name')" \
  "$(query "$out/memcheck.out" 'map { "$_->{function}:$_->{stack}[0]{line}" } @{$j->{memcheck}{errors}}')"
check "memcheck: each leak is the name's malloc" \
  "$(line_of 1-crash.c 'malloc(strlen(name))'),$(line_of 1-crash.c 'malloc(strlen(name))'),$(line_of 1-crash.c 'malloc(strlen(name))'),$(line_of 1-crash.c 'malloc(strlen(name))')" \
  "$(query "$out/memcheck.out" 'map { $_->{stack}[0]{line} } @{$j->{memcheck}{leaks}}')"
build 2-heap.c
run memcheck-fixed --json --memcheck
check "after the heap's fix: memcheck finds nothing" "0 0 true" "$(query "$out/memcheck-fixed.out" '"$j->{memcheck}{error_count} $j->{memcheck}{leak_count} " . b($j->{memcheck}{complete})')"
check "after the heap's fix: the total is still wrong" 36 "$(query "$out/memcheck-fixed.out" '$j->{stdout} =~ /total=(\d+)/; $1')"

# 3. The wrong total, with GDB from the command line: main's split, then the workers' shares.
split_line="$(line_of 2-heap.c 'size_t share = n / threads;')"
measure_line="$(line_of 2-heap.c 'total += measure(job->values[i]);')"
join_line="$(line_of 2-heap.c 'pthread_join(jobs[t].thread, NULL);')"
printf '%s\n' "break $split_line" "break $measure_line" continue 'print n' 'print threads' next 'print share' \
  'print n % threads' continue 'print *job' 'print job->values[i]' continue 'print job->values[i]' 'info threads' \
  'thread 1' bt delete continue quit >"$out/gdb.in"
(cd "$project" && perl -e 'alarm 180; exec @ARGV' "$qnx_mac" debug build/tally "${numbers[@]}" <"$out/gdb.in") >"$out/gdb.raw" 2>&1
check "gdb: the session ends" 0 "$?"
# The program's output comes through pdebug's terminal, with \r\n line ends.
# GDB breaks a long frame line before its " at <file>:<line>", where depends on the path: one line again.
tr -d '\r' <"$out/gdb.raw" | perl -0pe 's/\n    at / at /g' >"$out/gdb.out"
has "gdb: stops at main's split" "$split_line	    size_t share = n / threads;" "$out/gdb.out"
has "gdb: ten numbers, four threads, a share of two and two left over" '$1 = 10
(gdb) $2 = 4' "$out/gdb.out"
has "gdb: share and remainder" '$3 = 2
(gdb) $4 = 2' "$out/gdb.out"
has "gdb: worker-1 stops at the measure" "Thread 2 \"worker-1\" hit Breakpoint 3, worker (" "$out/gdb.out"
has "gdb: worker-1 takes two numbers" ', count = 2}' "$out/gdb.out"
has "gdb: worker-1 measures 1" '$6 = 1' "$out/gdb.out"
has "gdb: worker-2 measures 3" '$7 = 3' "$out/gdb.out"
has_line "gdb: info threads shows the main thread in JOIN" '  1 +pid [0-9]+ tid 1 \(JOIN\) +ThreadJoin_r \(\)( at .*)?' "$out/gdb.out"
has_line "gdb: info threads shows worker-1 in MUTEX, waiting for the lock" '  2 +pid [0-9]+ tid 2 "worker-1" \(MUTEX\) +SyncMutexLock_r \(\)( at .*)?' "$out/gdb.out"
has_line "gdb: the main thread waits in pthread_join" "#2  0x[0-9a-f]+ in main \(argc=11, argv=0x[0-9a-f]+\) at $project_re/src/tally\.c:$join_line" "$out/gdb.out"
has_line "gdb: the program ends with the wrong total" 'tally: n=10 threads=4 total=36 time=[0-9.]+s' "$out/gdb.out"

# The same through VS Code's debug adapter, with the launch.json that qnx-mac new wrote and the
# numbers added to miDebuggerArgs as the codelab says.
adapter="${QNX_MAC_TEST_CPPTOOLS:-}"
if [[ -z "$adapter" ]]; then
  for candidate in "$HOME"/.vscode/extensions/ms-vscode.cpptools-*/debugAdapters/bin/OpenDebugAD7; do
    [[ ! -x "$candidate" ]] || adapter="$candidate"
  done
fi
if [[ -z "$adapter" || ! -x "$adapter" ]]; then
  echo "skip: VS Code's sessions (the Microsoft C/C++ extension isn't installed)"
else
  # shellcheck disable=SC2016  # VS Code's own variables
  edit "$project/.vscode/launch.json" '"miDebuggerArgs": "\"${workspaceFolder}/${input:qnxProgram}\"",' \
    '"miDebuggerArgs": "\"${workspaceFolder}/${input:qnxProgram}\" 1 2 3 4 5 6 7 8 9 10",'
  # The configuration as VS Code passes it to the adapter: comments gone, ${workspaceFolder} and the
  # program prompt's default answer in place.
  perl -MJSON::PP -e '
    my ($file, $folder) = @ARGV;
    open(my $f, "<", $file) or die "$file: $!\n"; my $text = do { local $/; <$f> };
    $text =~ s{^\s*//.*$}{}mg;
    my $j = JSON::PP->new->decode($text);
    my ($c) = grep { $_->{name} eq "QNX: debug a program" } @{$j->{configurations}} or die "no configuration\n";
    my ($in) = grep { $_->{id} eq "qnxProgram" } @{$j->{inputs}};
    my $walk; $walk = sub { my ($v) = @_;
      return { map { ($_ => $walk->($v->{$_})) } keys %$v } if ref $v eq "HASH";
      return [ map { $walk->($_) } @$v ] if ref $v eq "ARRAY";
      return $v if ref $v || !defined $v;
      $v =~ s/\$\{workspaceFolder\}/$folder/g; $v =~ s/\$\{input:qnxProgram\}/$in->{default}/g; $v };
    print JSON::PP->new->canonical->pretty->encode($walk->($c));' "$project/.vscode/launch.json" "$project" >"$out/vscode.json"
  source_file="$project/src/tally.c"
  # As the codelab says: the Variables and the Watch at the first stop, the Call Stack at the second,
  # then Continue until the program ends. Each stop is one number, in whichever worker got the lock.
  {
    printf '%s\n' "break $source_file $measure_line" stop variables 'evaluate job->name' 'evaluate job->values[i]' \
      continue stop 'evaluate job->name' 'evaluate job->values[i]' threads 'thread 1' stack
    for _ in 3 4 5 6 7 8; do printf '%s\n' continue stop 'evaluate job->name' 'evaluate job->values[i]'; done
    printf '%s\n' continue end
  } >"$out/vscode-workers.steps"
  (cd "$project" && perl "$root/tests/vscode-dap.pl" "$adapter" "$out/vscode.json" "$out/vscode-workers.transcript" 180 \
    "script:$out/vscode-workers.steps") >"$out/vscode-workers.out" 2>&1
  check "VS Code, the workers: the session ends" 0 "$?"
  check "VS Code: eight stops at the measure" 8 \
    "$(grep -cE "^stopped reason=breakpoint thread=[0-9]+ name=.* function=worker line=$measure_line\$" "$out/vscode-workers.out")"
  check "VS Code: worker-1 measures 1 and 2, worker-2 3 and 4, worker-3 5 and 6, worker-4 7 and 8" \
    "worker-1:1 worker-1:2 worker-2:3 worker-2:4 worker-3:5 worker-3:6 worker-4:7 worker-4:8" \
    "$(perl -ne '$w = $1 if /^evaluate job->name = .*"(worker-\d)"$/; push @p, "$w:$1" if /^evaluate job->values\[i\] = (\d+)$/;
      END { print join(" ", sort { ($a =~ /:(\d+)/)[0] <=> ($b =~ /:(\d+)/)[0] } @p) }' "$out/vscode-workers.out")"
  has_line "VS Code: worker-1's job takes two numbers" 'variable job\.count=2' "$out/vscode-workers.out"
  has_line "VS Code: the Call Stack lists the workers" 'thread [0-9]+ worker-2 \[[0-9]+\]' "$out/vscode-workers.out"
  has_line "VS Code: the main thread waits in pthread_join" "frame 2 main $source_file:$join_line" "$out/vscode-workers.out"
  has_line "VS Code: the Debug Console shows the wrong total" 'output tally: n=10 threads=4 total=36 time=[0-9.]+s' "$out/vscode-workers.out"
  has_line "VS Code: the program exits" 'exited code=0' "$out/vscode-workers.out"
  printf '%s\n' "break $source_file $split_line" stop variables next 'evaluate share' 'evaluate n % threads' \
    >"$out/vscode-main.steps"
  (cd "$project" && perl "$root/tests/vscode-dap.pl" "$adapter" "$out/vscode.json" "$out/vscode-main.transcript" 180 \
    "script:$out/vscode-main.steps") >"$out/vscode-main.out" 2>&1
  check "VS Code, main: the session ends" 0 "$?"
  has_line "VS Code: main stops at the split" "stopped reason=breakpoint thread=1 name=.* function=main line=$split_line" "$out/vscode-main.out"
  has_line "VS Code: n in the Variables view" 'variable n=10' "$out/vscode-main.out"
  has_line "VS Code: Step Over goes to the loop" "stepped reason=step thread=1 name=.* function=main line=$((split_line + 1))" "$out/vscode-main.out"
  has_line "VS Code: share" 'evaluate share = 2' "$out/vscode-main.out"
  has_line "VS Code: what is left over" 'evaluate n % threads = 2' "$out/vscode-main.out"
  has_line "VS Code: Stop ends the program" 'output \[Inferior 1 \(pid [0-9]+\) killed\]' "$out/vscode-main.out"
fi

# 4. The total is right, but four workers take as long as one: they wait on the mutex in turn.
build 3-split.c
run split
has_line "after the split's fix: the total is right" 'tally: n=10 threads=4 total=55 time=[0-9.]+s' "$out/split.out"
check "after the split's fix: it takes half a second, one number at a time" yes \
  "$(perl -ne 'print /time=([0-9.]+)s/ && $1 >= 0.45 ? "yes" : "no: $1" if /time=/' "$out/split.out")"
(cd "$project" && "$qnx_mac" trace --json build/tally "${numbers[@]}") >"$out/trace.json" 2>"$out/trace.err"
check "trace: succeeds" 0 "$?"
check "trace: each worker waits on the mutex longer than it sleeps" "yes,yes,yes,yes" \
  "$(query "$out/trace.json" 'map { my $t = thread("worker-$_"); $t && ($t->{seconds}{MUTEX} // 0) > ($t->{seconds}{NANOSLEEP} // 0) ? "yes" : "no" } 1 .. 4')"
check "trace: the file for Perfetto" yes "$(query "$out/trace.json" '-s $j->{trace}{path} ? "yes" : "no"')"
build 4-lock.c
run lock
has_line "after the lock's fix: the total is right" 'tally: n=10 threads=4 total=55 time=[0-9.]+s' "$out/lock.out"
check "after the lock's fix: the workers measure together" yes \
  "$(perl -ne 'print /time=([0-9.]+)s/ && $1 < 0.35 ? "yes" : "no: $1" if /time=/' "$out/lock.out")"
(cd "$project" && "$qnx_mac" trace --json build/tally "${numbers[@]}") >"$out/trace-fixed.json" 2>"$out/trace-fixed.err"
check "trace after the fix: no worker waits on the mutex" "0,0,0,0" \
  "$(query "$out/trace-fixed.json" 'map { my $t = thread("worker-$_"); $t ? sprintf("%.0f", 100 * ($t->{seconds}{MUTEX} // 0)) : "none" } 1 .. 4')"
(cd "$project" && ctest --preset qnx) >"$out/ctest.out" 2>&1
check "ctest: the codelab's first two tests pass" 0 "$?"
has "ctest: two tests" "100% tests passed out of 2" "$out/ctest.out"

# 5. The lines the tests never run: the error paths, until two tests reach them.
if [[ -z "$coverage_sources" ]]; then
  echo "skip: code coverage (QNX_MAC_COVERAGE_SOURCES isn't set: an llvm-project checkout at Homebrew LLVM's tag)"
else
  export QNX_MAC_COVERAGE_SOURCES="$coverage_sources"
  (cd "$project" && cmake --preset qnx-coverage && cmake --build --preset qnx-coverage && ctest --preset qnx-coverage) \
    >"$out/coverage-ctest.out" 2>&1
  check "coverage: the two tests pass" 0 "$?"
  (cd "$project" && "$qnx_mac" coverage report --uncovered build-coverage/coverage) >"$out/uncovered.out" 2>&1
  bad_threads="$(line_of 4-lock.c 'TALLY_THREADS must be')"
  not_a_number="$(line_of 4-lock.c 'tally: not a number')"
  check "coverage: the error paths are never run" \
    "$project/src/tally.c:$bad_threads-$((bad_threads + 2)) $project/src/tally.c:$not_a_number-$((not_a_number + 2))" \
    "$(tr '\n' ' ' <"$out/uncovered.out" | sed 's/ $//')"
  cp "$code/CMakeLists.txt" "$project/CMakeLists.txt"
  (cd "$project" && cmake --build --preset qnx-coverage && ctest --preset qnx-coverage) >"$out/coverage-ctest2.out" 2>&1
  check "coverage: the four tests pass" 0 "$?"
  has "coverage: four tests" "100% tests passed out of 4" "$out/coverage-ctest2.out"
  (cd "$project" && "$qnx_mac" coverage report build-coverage/coverage) >"$out/coverage.out" 2>&1
  has_line "coverage: every line runs" 'TOTAL .* 60 +0 +100\.00% .*' "$out/coverage.out"
  (cd "$project" && "$qnx_mac" coverage report --uncovered build-coverage/coverage) >"$out/uncovered2.out" 2>&1
  check "coverage: nothing left uncovered" "" "$(cat "$out/uncovered2.out")"
fi

"$qnx_mac" vm stop >/dev/null 2>&1
trap - EXIT
check "no debug container of this home is left" "" \
  "$(docker ps -q --filter name=qnx-mac-debug --filter "label=qnx-mac.home=$(cd "$QNX_MAC_HOME" && pwd -P)" 2>/dev/null)"
check "the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null)"

if [[ $failures -gt 0 ]]; then
  echo "codelab-debugging: $failures FAILED"
  exit 1
fi
echo "codelab-debugging: PASS"
