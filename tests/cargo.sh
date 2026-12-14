#!/bin/bash
# Checks qnx-mac cargo on the Mac, without QNX. First with fake cargo, rustc and rustup on PATH: the
# toolchain chosen, RUSTC_BOOTSTRAP, the configuration cargo gets and where a user's --config goes, the
# refusals, --json and the exit statuses. Then with the real toolchain, when rustup and a toolchain
# with rust-src are installed: the project in tests/rust built for QNX (std, threads, panics, C through
# the cc crate, a user's --config, clippy), --json, --print-config with plain cargo, a nightly, and a
# toolchain without rust-src. Needs LLVM and the target files. A few minutes with the real toolchain,
# which builds std several times. Exits 0 when every check passes; skips the real builds if rustup or
# rust-src is missing. With --target, also runs the program and its tests on QNX in QEMU, as
# tests/target-tests.sh does: much faster with a persistent VM.
set -uo pipefail
# Ctrl-C, or SIGINT to this script alone, ends the test: bash would otherwise only end the
# command running and carry on. The EXIT trap still cleans up.
trap 'exit 130' INT
run_on_qnx=false
[[ "${1:-}" != --target ]] || run_on_qnx=true

# The physical path: the drivers name their own files with readlink -f.
root="$(cd "$(dirname "$0")/.." && pwd -P)"
qnx_mac="$root/bin/qnx-mac"
tmp="$(mktemp -d)"
tmp="$(cd "$tmp" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT
failures=0
passed=0
# Tests never write to the person's core store: a crash here is kept in a store of this test's own,
# and the person's is checked to be unchanged at the end.
user_cores="${QNX_MAC_CORE_STORE:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/cores}"
user_cores_before="$(ls -A "$user_cores" 2>/dev/null)"
export QNX_MAC_CORE_STORE="$tmp/cores"
rm -rf "$QNX_MAC_CORE_STORE"

check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
    passed=$((passed + 1))
  else
    echo "FAIL: $1: expected [$2], got [$3]"
    failures=$((failures + 1))
  fi
}
contains() {  # Usage: contains <name> <fixed text> <file>
  if grep -qF -- "$2" "$3" 2>/dev/null; then
    echo "ok: $1"
    passed=$((passed + 1))
  else
    echo "FAIL: $1: no [$2] in $3"
    sed 's/^/    /' "$3" 2>/dev/null | tail -20
    failures=$((failures + 1))
  fi
}
lacks() {  # Usage: lacks <name> <fixed text> <file>
  if grep -qF -- "$2" "$3" 2>/dev/null; then
    echo "FAIL: $1: found [$2] in $3"
    failures=$((failures + 1))
  else
    echo "ok: $1"
    passed=$((passed + 1))
  fi
}
# A field of a JSON file, as text: a path like "artifacts/0/kind" goes into arrays and objects; true and
# false are printed as such, null and missing as null. Usage: json <file> <path>
json() {
  perl -MJSON::PP -e 'local $/; open(my $f, "<", $ARGV[0]) or die; my $v = JSON::PP->new->utf8->decode(<$f>);
    for my $k (split m{/}, $ARGV[1]) { $v = ref $v eq "ARRAY" ? $v->[$k] : $v->{$k} }
    print defined $v ? (JSON::PP::is_bool($v) ? ($v ? "true" : "false") : ref $v ? scalar(@$v) : $v) : "null"' "$1" "$2" 2>/dev/null
}
valid_json() {
  perl -MJSON::PP -e 'local $/; JSON::PP->new->utf8->decode(<STDIN>); print "valid"' < "$1" 2>/dev/null
}
# The file that holds what a package's build script printed, found from the out_dir of cargo's
# build-script-executed message (--message-format=json): <dir>/output beside it until cargo 1.99,
# <dir>/run/stdout from 1.100, where each unit's directory is build/<package>/<hash>/. Prints the
# path, or an error on standard error and exits 1 when there is no message or no file, rather than
# leaving an empty file to search. Usage: build_script_output <cargo's JSON messages> <package>
build_script_output() {
  perl -MJSON::PP -e '
    sub fail { print STDERR "build_script_output: @_\n"; exit 1 }
    my ($file, $package) = @ARGV;
    open(my $f, "<", $file) or fail("$file: $!");
    my @dirs;
    while (my $line = <$f>) {
      next unless $line =~ /^\{/;
      my $m = eval { JSON::PP->new->utf8->decode($line) } or next;
      next unless ($m->{reason} // "") eq "build-script-executed";
      # A package id is a URL ending in #<name>@<version>, or <name> <version> (<source>) before 1.77.
      my $id = $m->{package_id} // "";
      push @dirs, $m->{out_dir} if $id =~ /[#\/]\Q$package\E[@#]/ || $id =~ /^\Q$package\E /;
    }
    @dirs or fail("no build-script-executed message for $package in $file");
    @dirs == 1 or fail(scalar(@dirs) . " build scripts of $package ran: @dirs");
    (my $unit = $dirs[0]) =~ s{/out/?$}{} or fail("out_dir $dirs[0] does not end in /out");
    my @found = grep { -f } ("$unit/run/stdout", "$unit/output");
    @found or fail("neither $unit/run/stdout (cargo 1.100 and later) nor $unit/output (earlier) exists");
    print "$found[0]\n";
  ' "$1" "$2"
}

# build_script_output in both of cargo's layouts, and its refusals.
layout() {  # Usage: layout <unit directory> <file in it> <package id>: cargo's message for it.
  mkdir -p "$tmp/layout/$1/out" "$(dirname "$tmp/layout/$1/$2")"
  echo "printed by $1" > "$tmp/layout/$1/$2"
  printf '{"reason":"compiler-artifact","package_id":"%s"}\n{"reason":"build-script-executed","package_id":"%s","out_dir":"%s"}\n' \
    "$3" "$3" "$tmp/layout/$1/out" > "$tmp/layout/$1.json"
}
layout old/build/crate-0123456789abcdef output "path+file:///p#crate@0.1.0"
layout new/build/crate/0123456789abcdef run/stdout "path+file:///p#crate@0.1.0"
layout older/build/crate-fedcba9876543210 output "crate 0.1.0 (path+file:///p)"
check "build_script_output: <unit>/output, before cargo 1.100" "$tmp/layout/old/build/crate-0123456789abcdef/output" \
  "$(build_script_output "$tmp/layout/old/build/crate-0123456789abcdef.json" crate 2>&1)"
check "build_script_output: <unit>/run/stdout, from cargo 1.100" "$tmp/layout/new/build/crate/0123456789abcdef/run/stdout" \
  "$(build_script_output "$tmp/layout/new/build/crate/0123456789abcdef.json" crate 2>&1)"
check "build_script_output: an id before cargo 1.77" "$tmp/layout/older/build/crate-fedcba9876543210/output" \
  "$(build_script_output "$tmp/layout/older/build/crate-fedcba9876543210.json" crate 2>&1)"
rm "$tmp/layout/new/build/crate/0123456789abcdef/run/stdout"
unit="$tmp/layout/new/build/crate/0123456789abcdef"
found="$(build_script_output "$unit.json" crate 2>&1)"
check "build_script_output: no file is an error, not an empty file" \
  "1 build_script_output: neither $unit/run/stdout (cargo 1.100 and later) nor $unit/output (earlier) exists" "$? $found"
found="$(build_script_output "$unit.json" other-crate 2>&1)"
check "build_script_output: another package's message isn't the one" \
  "1 build_script_output: no build-script-executed message for other-crate in $unit.json" "$? $found"

printf 'int main(void) { return 0; }\n' > "$tmp/prog.c"
"$root/bin/qnx-clang" "$tmp/prog.c" -o "$tmp/prog" || exit 1

mkdir -p "$tmp/bin" "$tmp/sysroot/lib/rustlib/src/rust/library" "$tmp/no-src-sysroot"
# rustup: the toolchain for the directory is FAKE_TOOLCHAIN; "missing" isn't installed.
cat > "$tmp/bin/rustup" <<'EOF'
#!/bin/bash
echo "rustup $* RUSTUP_AUTO_INSTALL=${RUSTUP_AUTO_INSTALL:-}" >> "$FAKE_DIR/rustup-log"
case "$1" in
  show)
    [[ "${FAKE_TOOLCHAIN:-stable}" != none ]] || { echo "error: no default toolchain is configured" >&2; exit 1; }
    echo "${FAKE_TOOLCHAIN:-stable}-aarch64-apple-darwin (default)" ;;
  run)
    [[ "$2" != missing ]] || { echo "error: toolchain 'missing' is not installed" >&2; exit 1; }
    RUSTUP_TOOLCHAIN="$2" exec "$FAKE_DIR/bin/rustc" "${@:4}" ;;
  toolchain) printf '%s\n' "stable-aarch64-apple-darwin (active, default)" "1.99.1-aarch64-apple-darwin" "nightly-aarch64-apple-darwin" ;;
esac
EOF
# rustc: FAKE_RELEASE is its version and FAKE_LLVM its LLVM's (Homebrew's by default; the toolchain
# 1.99.1-aarch64-apple-darwin always has Homebrew's); FAKE_NO_QNX leaves the target out, FAKE_NO_SRC
# the std sources; FAKE_SYSROOT is its sysroot, which has them.
cat > "$tmp/bin/rustc" <<'EOF'
#!/bin/bash
case "$*" in
  -vV) llvm="${FAKE_LLVM:-$FAKE_BREW_LLVM}"
    [[ "${RUSTUP_TOOLCHAIN:-}" != 1.99.1-aarch64-apple-darwin ]] || llvm="$FAKE_BREW_LLVM"
    printf 'rustc %s\nbinary: rustc\n' "${FAKE_RELEASE:-1.99.1}"
    [[ "${FAKE_COMMIT-0123456789abcdef0123456789abcdef01234567}" == "" ]] ||
      printf 'commit-hash: %s\n' "${FAKE_COMMIT-0123456789abcdef0123456789abcdef01234567}"
    printf 'host: aarch64-apple-darwin\nrelease: %s\nLLVM version: %s\n' "${FAKE_RELEASE:-1.99.1}" "$llvm" ;;
  "--print target-list")
    echo aarch64-apple-darwin
    [[ -n "${FAKE_NO_QNX:-}" ]] || echo aarch64-unknown-qnx
    echo x86_64-pc-qnx ;;
  "--print sysroot") [[ -n "${FAKE_NO_SRC:-}" ]] && echo "$FAKE_DIR/no-src-sysroot" || echo "${FAKE_SYSROOT:-$FAKE_DIR/sysroot}" ;;
esac
EOF
# cargo: records its arguments, one per line, and its environment, then exits FAKE_CARGO_STATUS. With
# --message-format it prints messages as cargo does, and plays the runner's part: a run's result in the
# runner's results directory.
# cargo locate-project --workspace (qnx-mac's, not a user's, which has qnx-mac's --config after the command)
# prints FAKE_MANIFEST, the workspace's root manifest, and records its arguments.
# cargo -Zunstable-options config get --format json-value [--config ...] <key> (qnx-mac's own, to follow
# an alias, and build.target): appends its arguments to config-get-log, one call a line, and prints
# alias.<name> from FAKE_ALIASES, lines of <name>=<JSON value>, or says it isn't set; build.target is
# FAKE_BUILD_TARGET (JSON, QNX's by default), or FAKE_CONFIG_ERROR is cargo's error.
cat > "$tmp/bin/cargo" <<'EOF'
#!/bin/bash
if [[ "${1:-} ${2:-} ${3:-}" == "-Zunstable-options config get" ]]; then
  printf "%s\n" "$*" >> "$FAKE_DIR/config-get-log"
  key="${!#}"
  if [[ "$key" == build.target ]]; then
    [[ -z "${FAKE_CONFIG_ERROR:-}" ]] || { echo "error: $FAKE_CONFIG_ERROR" >&2; exit 101; }
    printf "%s\n" "${FAKE_BUILD_TARGET:-\"aarch64-unknown-qnx\"}"
    exit 0
  fi
  if [[ "$key" == alias.* ]]; then
    while IFS= read -r line; do
      [[ "${line%%=*}" != "${key#alias.}" ]] || { printf "%s\n" "${line#*=}"; exit 0; }
    done <<< "${FAKE_ALIASES:-}"
  fi
  echo "error: config value \`$key\` is not set" >&2
  exit 101
fi
if [[ "${1:-} ${2:-}" == "locate-project --workspace" ]]; then
  printf '%s\n' "$@" > "$FAKE_DIR/locate-args"
  [[ -z "${FAKE_MANIFEST:-}" ]] || printf '%s\n' "$FAKE_MANIFEST"
  exit 0
fi
printf '%s\n' "$@" > "$FAKE_DIR/cargo-args"
{
  echo "RUSTC_BOOTSTRAP=${RUSTC_BOOTSTRAP:-unset}"
  echo "RUSTUP_TOOLCHAIN=${RUSTUP_TOOLCHAIN:-unset}"
  echo "RUSTUP_AUTO_INSTALL=${RUSTUP_AUTO_INSTALL:-unset}"
  echo "PATH_RUSTC=$(command -v rustc)"
  echo "QNX_MAC_USER_PATH=${QNX_MAC_USER_PATH-unset}"
} > "$FAKE_DIR/cargo-env"
# FAKE_COVERAGE=1 (below): the runs were made with --coverage; the first brought a profile back.
if [[ "$*" == *--message-format=json-render-diagnostics* ]]; then
  echo '{"reason":"compiler-artifact","target":{"kind":["custom-build"],"name":"build-script-build"},"profile":{"test":false},"filenames":["/x/build-script-build"],"executable":"/x/build-script-build"}'
  printf '{"reason":"compiler-artifact","target":{"kind":["bin"],"name":"prog"},"profile":{"test":false},"filenames":["%s"],"executable":"%s"}\n' "$FAKE_DIR/prog" "$FAKE_DIR/prog"
  printf '{"reason":"compiler-artifact","target":{"kind":["lib"],"name":"prog"},"profile":{"test":true},"filenames":["%s"],"executable":"%s"}\n' "$FAKE_DIR/prog-test" "$FAKE_DIR/prog-test"
  echo '{"reason":"build-finished","success":true}'
  echo "   Compiling prog v0.1.0" >&2
  printf 'warning: unused \033[1mvariable\033[0m \xff\n' >&2
  results="$(sed -n 's/.*"--results", "\([^"]*\)".*/\1/p' "$FAKE_DIR/cargo-args")"
  if [[ -n "$results" && "${FAKE_RUNS:-0}" == 1 ]]; then
    printf '%s\n' "$results/run.1" "$results/run.2" > "$results/index"
    printf '["%s","--nocapture"]' "$FAKE_DIR/prog-test" > "$results/run.1.argv"
    echo '{"ok":false,"exit_code":101,"signal":null,"vm":"persistent","output":"running 3 tests\ntest result: FAILED. 2 passed; 1 failed; 1 ignored; 0 measured; 0 filtered out\n","stdout":"running 3 tests\ntest result: FAILED\u001b[m\u000f. 2 passed; 1 failed; 1 ignored; 0 measured; 0 filtered out\n","stderr":""}' > "$results/run.1"
    printf '["%s"]' "$FAKE_DIR/crashed" > "$results/run.2.argv"
    echo '{"ok":false,"exit_code":124,"signal":null,"vm":"persistent","output":"","stdout":"","stderr":"","error":"timed out"}' > "$results/run.2"
    printf '\nrunning 1 test\ntest src/lib.rs - add (line 3) ... ok\n\ntest result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.40s\n\n'
    echo "   Doc-tests prog" >&2
    # FAKE_MEMCHECK=1: the runs were checked with --memcheck, and the first had findings.
    if [[ "${FAKE_COVERAGE:-0}" == 1 ]]; then
      perl -pi -e 's/\}$/,"coverage":{"dir":"\/c","profiles":["\/c\/a.profraw"],"complete":true,"continuous":false,"error":null,"warning":"2 profiles from an earlier build of prog were left out","summary":null}}/' "$results/run.1"
      perl -pi -e 's/\}$/,"coverage":{"dir":"\/c","profiles":[],"complete":false,"continuous":false,"error":"the program was killed at the timeout","summary":null}}/' "$results/run.2"
    fi
    if [[ "${FAKE_MEMCHECK:-0}" == 1 ]]; then
      perl -pi -e 's/\}$/,"memcheck":{"mode":"report","error_count":1,"leak_count":2,"leaked_bytes":201,"errors":[],"leaks":[]}}/' "$results/run.1"
      perl -pi -e 's/\}$/,"memcheck":{"mode":"report","error_count":0,"leak_count":0,"leaked_bytes":0,"errors":[],"leaks":[]}}/' "$results/run.2"
    fi
  fi
fi
exit "${FAKE_CARGO_STATUS:-0}"
EOF
chmod +x "$tmp/bin/rustup" "$tmp/bin/rustc" "$tmp/bin/cargo"
fake_path="$tmp/bin:/usr/bin:/bin:/usr/sbin:/sbin"
# Homebrew's LLVM, which --coverage needs the toolchain's to match, and a stand-in for the profile
# runtime (QNX_MAC_COVERAGE_RUNTIME), so that none is built.
FAKE_BREW_LLVM="$("${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/clang" --version | head -1 | sed -n 's/.*clang version \([0-9][0-9.]*\).*/\1/p')"
export FAKE_BREW_LLVM
: > "$tmp/libclang_rt.profile.a"
sysroot="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}"
fake_cargo_home=""
fcargo() {  # Runs qnx-mac cargo with the fakes, CARGO_HOME $fake_cargo_home. Leaves $status, $tmp/out, $tmp/err.
  rm -f "$tmp/cargo-args" "$tmp/cargo-env" "$tmp/rustup-log" "$tmp/locate-args" "$tmp/config-get-log" "$tmp/brew-log"
  (
    unset CARGO_HOME
    [[ -z "$fake_cargo_home" ]] || export CARGO_HOME="$fake_cargo_home"
    cd "$tmp" && PATH="$fake_path" HOME="$tmp/home" QNX_MAC_HOME="$tmp/home/.qnx-mac" QNX_MAC_SYSROOT="$sysroot" FAKE_DIR="$tmp" "$qnx_mac" cargo "$@"
  ) >"$tmp/out" 2>"$tmp/err"
  status=$?
}
args_have() { grep -qxF -- "$1" "$tmp/cargo-args" 2>/dev/null && echo yes || echo no; }

# The toolchain: rustup's for the directory, else the one named, and RUSTC_BOOTSTRAP for a release.
fcargo build
check "a release: cargo's status" 0 "$status"
contains "a release: rustup's toolchain" "RUSTUP_TOOLCHAIN=stable-aarch64-apple-darwin" "$tmp/cargo-env"
contains "a release: RUSTC_BOOTSTRAP" "RUSTC_BOOTSTRAP=1" "$tmp/cargo-env"
contains "a release: says so once" "building std from source with RUSTC_BOOTSTRAP=1 on Rust 1.99.1 (stable)" "$tmp/err"
check "a release: one line on stderr" 1 "$(grep -c . "$tmp/err")"
contains "rustup never installs a toolchain" "RUSTUP_AUTO_INSTALL=0" "$tmp/cargo-env"
check "rustup is asked with RUSTUP_AUTO_INSTALL=0" "" "$(grep -v 'RUSTUP_AUTO_INSTALL=0$' "$tmp/rustup-log")"
FAKE_RELEASE=1.101.0-nightly FAKE_TOOLCHAIN=nightly-2026-11-06 fcargo build
contains "a nightly: its toolchain" "RUSTUP_TOOLCHAIN=nightly-2026-11-06-aarch64-apple-darwin" "$tmp/cargo-env"
contains "a nightly: no RUSTC_BOOTSTRAP" "RUSTC_BOOTSTRAP=unset" "$tmp/cargo-env"
check "a nightly: nothing on stderr" "" "$(cat "$tmp/err")"
QNX_MAC_RUST_TOOLCHAIN=1.92 fcargo build
contains "QNX_MAC_RUST_TOOLCHAIN picks the toolchain" "RUSTUP_TOOLCHAIN=1.92" "$tmp/cargo-env"
QNX_MAC_RUST_TOOLCHAIN=1.92 fcargo +nightly build
contains "+toolchain picks it, over QNX_MAC_RUST_TOOLCHAIN" "RUSTUP_TOOLCHAIN=nightly" "$tmp/cargo-env"
check "+toolchain isn't passed on to cargo as an argument" no "$(args_have +nightly)"
fcargo +missing build
check "a toolchain that isn't installed: 126" 126 "$status"
contains "a toolchain that isn't installed: the command to install it" "rustup toolchain install missing --component rust-src" "$tmp/err"
check "a toolchain that isn't installed: cargo isn't run" no "$([[ -f "$tmp/cargo-args" ]] && echo yes || echo no)"
FAKE_TOOLCHAIN=none fcargo build
check "no toolchain for the directory: 126" 126 "$status"
contains "no toolchain for the directory: says so" "rustup found no Rust toolchain" "$tmp/err"
FAKE_NO_SRC=1 fcargo build
check "no rust-src: 126" 126 "$status"
contains "no rust-src: the command to add it" "rustup component add rust-src --toolchain stable-aarch64-apple-darwin" "$tmp/err"
FAKE_NO_QNX=1 fcargo build
check "a toolchain without the QNX target: 126" 126 "$status"
contains "a toolchain without the QNX target: says so" "doesn't know the target aarch64-unknown-qnx" "$tmp/err"
FAKE_NO_SRC=1 fcargo --json build
check "--json, no rust-src: valid JSON" valid "$(valid_json "$tmp/out")"
check "--json, no rust-src: exit_code" "126 false" "$(json "$tmp/out" exit_code) $(json "$tmp/out" ok)"
contains "--json, no rust-src: the error" "rust-src" "$tmp/out"

# Homebrew's cargo and rustc first on PATH (its rust formula is a build dependency of qnx-mac's):
# with rustup installed, rustup's proxies run all the same, found in Cargo's bin directory
# ($CARGO_HOME/bin, ~/.cargo/bin) or on PATH, and go first on cargo's PATH; without rustup,
# Homebrew's run, named on stderr, and a toolchain can't be chosen. FAKE_BREW_RELEASE is the
# version of Homebrew's Rust, whose sysroot is brew-sysroot.
mkdir -p "$tmp/brew" "$tmp/brew-sysroot/lib/rustlib/src/rust/library"
for tool in cargo rustc; do
  # shellcheck disable=SC2016  # expanded by the fake
  printf '#!/bin/bash\necho "%s $*" >> "$FAKE_DIR/brew-log"\nFAKE_SYSROOT="$FAKE_DIR/brew-sysroot" FAKE_RELEASE="${FAKE_BREW_RELEASE:-1.100.1}" exec "$FAKE_DIR/bin/%s" "$@"\n' \
    "$tool" "$tool" > "$tmp/brew/$tool"
  chmod +x "$tmp/brew/$tool"
done
proxies() {  # Usage: proxies <dir> <tool>...: rustup, a copy (qnx-mac follows a link to its file), and
  # links to the other fakes beside it, as rustup's proxies are.
  local dir="$1" tool
  shift
  mkdir -p "$dir"
  for tool in "$@"; do
    if [[ "$tool" == rustup ]]; then
      cp "$tmp/bin/rustup" "$dir/rustup"
    else
      ln -s "$tmp/bin/$tool" "$dir/$tool"
    fi
  done
}
brew_never_ran() { [[ -s "$tmp/brew-log" ]] && echo "ran: $(head -1 "$tmp/brew-log")" || echo "never"; }
plain_path="$fake_path"
fake_path="$tmp/brew:/usr/bin:/bin:/usr/sbin:/sbin"
proxies "$tmp/home/.cargo/bin" rustup cargo rustc
for case in "rustup in ~/.cargo/bin" "rustup in \$CARGO_HOME/bin" "rustup on PATH after it"; do
  case "$case" in
    *CARGO_HOME*) mv "$tmp/home/.cargo" "$tmp/cargo-home"; fake_cargo_home="$tmp/cargo-home" ;;
    *PATH*) rm -rf "$tmp/cargo-home"; fake_cargo_home=""; fake_path="$tmp/brew:$tmp/bin:/usr/bin:/bin:/usr/sbin:/sbin" ;;
  esac
  rustup_dir="$tmp/home/.cargo/bin"
  [[ -z "$fake_cargo_home" ]] || rustup_dir="$tmp/cargo-home/bin"
  [[ "$case" != *PATH* ]] || rustup_dir="$tmp/bin"
  fcargo build
  check "Homebrew's first, $case: cargo's status" 0 "$status"
  check "Homebrew's first, $case: Homebrew's cargo and rustc never run" never "$(brew_never_ran)"
  contains "Homebrew's first, $case: rustup's toolchain" "RUSTUP_TOOLCHAIN=stable-aarch64-apple-darwin" "$tmp/cargo-env"
  check "Homebrew's first, $case: rustup's rustc is cargo's" "PATH_RUSTC=$rustup_dir/rustc" "$(grep '^PATH_RUSTC=' "$tmp/cargo-env")"
  check "Homebrew's first, $case: the PATH qnx-mac cargo was given, for the runner" "QNX_MAC_USER_PATH=$fake_path" \
    "$(grep '^QNX_MAC_USER_PATH=' "$tmp/cargo-env")"
  contains "Homebrew's first, $case: the toolchain named is rustup's" "on Rust 1.99.1 (stable)" "$tmp/err"
  fcargo +nightly build
  contains "Homebrew's first, $case: +nightly is rustup's nightly" "RUSTUP_TOOLCHAIN=nightly" "$tmp/cargo-env"
  check "Homebrew's first, $case, +nightly: Homebrew's cargo and rustc never run" never "$(brew_never_ran)"
  FAKE_NO_SRC=1 fcargo +beta build
  check "Homebrew's first, $case, a toolchain without rust-src: 126" 126 "$status"
  contains "Homebrew's first, $case, a toolchain without rust-src: rustup's command to add it" \
    "rustup component add rust-src --toolchain beta" "$tmp/err"
done
rm -rf "$tmp/home/.cargo" "$tmp/cargo-home"
# Homebrew's rustup formula: keg-only, but its rustup is linked into Homebrew's bin, beside rust's cargo
# and rustc, while its proxies are env scripts in the keg's bin, which exec the real ones in its
# libexec/bin. The link is followed to them, whatever comes first on PATH.
keg="$tmp/hb/Cellar/rustup/1.29.3"
proxies "$keg/libexec/bin" rustup cargo rustc
mkdir -p "$keg/bin"
for tool in rustup cargo rustc; do
  printf '#!/bin/bash\nexec "%s" "$@"\n' "$keg/libexec/bin/$tool" > "$keg/bin/$tool"
  chmod +x "$keg/bin/$tool"
done
mkdir -p "$tmp/hb/bin"
ln -s ../Cellar/rustup/1.29.3/bin/rustup "$tmp/hb/bin/rustup"
ln -s "$tmp/brew/cargo" "$tmp/hb/bin/cargo"
ln -s "$tmp/brew/rustc" "$tmp/hb/bin/rustc"
fake_path="$tmp/hb/bin:/usr/bin:/bin:/usr/sbin:/sbin"
fcargo build
check "Homebrew's rustup, linked beside Homebrew's cargo: cargo's status" 0 "$status"
check "Homebrew's rustup, linked beside Homebrew's cargo: Homebrew's cargo and rustc never run" never "$(brew_never_ran)"
check "Homebrew's rustup, linked beside Homebrew's cargo: the keg's rustc is cargo's" "PATH_RUSTC=$keg/bin/rustc" \
  "$(grep '^PATH_RUSTC=' "$tmp/cargo-env")"
fcargo +nightly build
contains "Homebrew's rustup, linked beside Homebrew's cargo: +nightly is rustup's nightly" "RUSTUP_TOOLCHAIN=nightly" "$tmp/cargo-env"
check "Homebrew's rustup, linked beside Homebrew's cargo, +nightly: Homebrew's cargo and rustc never run" never "$(brew_never_ran)"
# A rustc beside rustup that isn't its proxy (here Homebrew's): refused, since cargo would build with
# another Rust than the toolchain named.
proxies "$tmp/mixed/bin" rustup cargo
ln -s "$tmp/brew/rustc" "$tmp/mixed/bin/rustc"
fake_path="$tmp/mixed/bin:/usr/bin:/bin:/usr/sbin:/sbin"
fcargo build
check "a rustc beside rustup that isn't rustup's: 126, cargo not run" "126 none" \
  "$status $([[ -e "$tmp/cargo-args" ]] && echo ran || echo none)"
contains "a rustc beside rustup that isn't rustup's: says which, and both Rusts" \
  "the rustc that cargo would run, $tmp/mixed/bin/rustc, isn't rustup's stable: its Rust is in $tmp/brew-sysroot, and stable's in $tmp/sysroot." "$tmp/err"
# Homebrew's rustup without Homebrew's rust, the keg's bin after Homebrew's on PATH: the link alone is
# found first, and its keg's proxies run.
rm "$tmp/hb/bin/cargo" "$tmp/hb/bin/rustc"
fake_path="$tmp/hb/bin:/usr/bin:/bin:/usr/sbin:/sbin:$keg/bin"
fcargo +nightly build
check "Homebrew's rustup alone, its keg's bin last on PATH: cargo's status" 0 "$status"
check "Homebrew's rustup alone, its keg's bin last on PATH: the keg's rustc is cargo's" "PATH_RUSTC=$keg/bin/rustc" \
  "$(grep '^PATH_RUSTC=' "$tmp/cargo-env")"
contains "Homebrew's rustup alone, its keg's bin last on PATH: +nightly is rustup's nightly" "RUSTUP_TOOLCHAIN=nightly" "$tmp/cargo-env"
rm -rf "$tmp/hb" "$tmp/mixed"
# rustup without its proxies beside it: said, rather than running another cargo.
proxies "$tmp/lone/bin" rustup
fake_cargo_home="$tmp/lone" fake_path="$tmp/brew:/usr/bin:/bin:/usr/sbin:/sbin"
fcargo build
check "rustup without its proxies: 126" 126 "$status"
check "rustup without its proxies: says so, and what to do" \
  "qnx-mac: rustup was found ($tmp/lone/bin/rustup), but its cargo and rustc aren't beside it in $tmp/lone/bin, where qnx-mac cargo runs them from so that they are the toolchain's; put the folder that holds rustup's cargo and rustc first on PATH, with rustup beside them" \
  "$(cat "$tmp/err")"
check "rustup without its proxies: Homebrew's cargo never runs" never "$(brew_never_ran)"
fake_cargo_home=""
# No rustup: Homebrew's, named.
fcargo build
check "no rustup: cargo's status" 0 "$status"
contains "no rustup: Homebrew's cargo runs" "cargo " "$tmp/brew-log"
contains "no rustup: no toolchain set" "RUSTUP_TOOLCHAIN=unset" "$tmp/cargo-env"
contains "no rustup, a release: what runs, said" \
  "qnx-mac: rustup wasn't found (not on PATH or in $tmp/home/.cargo/bin), so qnx-mac cargo runs the first cargo and rustc on PATH, $tmp/brew/cargo and $tmp/brew/rustc: rustc 1.100.1. It builds std from source with RUSTC_BOOTSTRAP=1; to choose a toolchain, such as a nightly, install rustup (https://rustup.rs)" "$tmp/err"
check "no rustup, a release: one line on stderr" 1 "$(grep -c . "$tmp/err")"
FAKE_BREW_RELEASE=1.101.0-nightly fcargo build
check "no rustup, a nightly: what runs, said, alone" \
  "qnx-mac: rustup wasn't found (not on PATH or in $tmp/home/.cargo/bin), so qnx-mac cargo runs the first cargo and rustc on PATH, $tmp/brew/cargo and $tmp/brew/rustc: rustc 1.101.0-nightly" "$(cat "$tmp/err")"
fcargo +nightly build
check "no rustup, +nightly: 126" 126 "$status"
contains "no rustup, +nightly: says why" "+nightly chooses a Rust toolchain through rustup, which wasn't found (not on PATH or in $tmp/home/.cargo/bin), so" "$tmp/err"
contains "no rustup, +nightly: names the cargo it would run" "the first cargo on PATH, $tmp/brew/cargo. Install rustup (https://rustup.rs)" "$tmp/err"
check "no rustup, +nightly: cargo isn't run" no "$([[ -f "$tmp/cargo-args" ]] && echo yes || echo no)"
QNX_MAC_RUST_TOOLCHAIN=nightly fcargo build
check "no rustup, QNX_MAC_RUST_TOOLCHAIN: 126" 126 "$status"
contains "no rustup, QNX_MAC_RUST_TOOLCHAIN: says why" "QNX_MAC_RUST_TOOLCHAIN=nightly chooses a Rust toolchain through rustup" "$tmp/err"
FAKE_NO_SRC=1 fcargo build
check "no rustup, no rust-src: 126" 126 "$status"
contains "no rustup, no rust-src: names the Rust that has none" "the first cargo and rustc on PATH, $tmp/brew/cargo and $tmp/brew/rustc: rustc 1.100.1, which has none" "$tmp/err"
contains "no rustup, no rust-src: what to install" "install rustup (https://rustup.rs), then: rustup component add rust-src" "$tmp/err"
# Where rustup was looked for: with CARGO_HOME elsewhere, ~/.cargo/bin too (rustup stays there); with
# HOME unset, PATH alone.
fake_cargo_home="$tmp/elsewhere"
fcargo +nightly build
check "no rustup, CARGO_HOME elsewhere: where it was looked for" \
  "qnx-mac: +nightly chooses a Rust toolchain through rustup, which wasn't found (not on PATH, in $tmp/elsewhere/bin or in $tmp/home/.cargo/bin), so qnx-mac cargo can only run the first cargo on PATH, $tmp/brew/cargo. Install rustup (https://rustup.rs) to choose toolchains, or leave out +nightly" \
  "$(cat "$tmp/err")"
proxies "$tmp/home/.cargo/bin" rustup cargo rustc
fcargo +nightly build
check "rustup in ~/.cargo/bin, CARGO_HOME elsewhere: cargo's status" 0 "$status"
check "rustup in ~/.cargo/bin, CARGO_HOME elsewhere: rustup's rustc is cargo's" "PATH_RUSTC=$tmp/home/.cargo/bin/rustc" \
  "$(grep '^PATH_RUSTC=' "$tmp/cargo-env")"
contains "rustup in ~/.cargo/bin, CARGO_HOME elsewhere: +nightly is rustup's nightly" "RUSTUP_TOOLCHAIN=nightly" "$tmp/cargo-env"
check "rustup in ~/.cargo/bin, CARGO_HOME elsewhere: Homebrew's cargo and rustc never run" never "$(brew_never_ran)"
rm -rf "$tmp/home/.cargo"
fake_cargo_home=""
(cd "$tmp" && env -u HOME -u CARGO_HOME PATH="$fake_path" QNX_MAC_HOME="$tmp/home/.qnx-mac" QNX_MAC_SYSROOT="$sysroot" \
  FAKE_DIR="$tmp" "$qnx_mac" cargo +nightly build) >"$tmp/out" 2>"$tmp/err"
check "no rustup, HOME unset: 126" 126 "$?"
contains "no rustup, HOME unset: looked for on PATH alone" "through rustup, which wasn't found (not on PATH), so" "$tmp/err"
fake_path="/usr/bin:/bin:/usr/sbin:/sbin"
fcargo build
check "no Rust at all: 126, and what to install" \
  "126 qnx-mac: qnx-mac cargo needs Rust, but neither rustup (on PATH or in $tmp/home/.cargo/bin) nor a cargo and rustc on PATH was found: install rustup (https://rustup.rs), then: rustup component add rust-src" \
  "$status $(cat "$tmp/err")"
fake_path="$plain_path"

# What cargo is given: the target, std built from source, qnx-mac's linker, runner and C compilers.
fcargo build --release
check "--config: the target" yes "$(args_have 'build.target="aarch64-unknown-qnx"')"
check "--config: build-std, both panic runtimes" yes "$(args_have 'unstable.build-std=["std", "panic_unwind", "panic_abort"]')"
check "--config: the linker" yes "$(args_have "target.aarch64-unknown-qnx.linker=\"$root/bin/qnx-clang\"")"
check "--config: the runner" yes "$(args_have "target.aarch64-unknown-qnx.runner=[\"$root/libexec/qnx-mac/cargo-runner\", \"--\"]")"
check "--config: CC for the cc crate" yes "$(args_have "env.CC_aarch64_unknown_qnx=\"$root/bin/qnx-clang\"")"
check "--config: CXX for the cc crate" yes "$(args_have "env.CXX_aarch64_unknown_qnx=\"$root/bin/qnx-clang++\"")"
check "--config: AR for the cc crate" yes "$(args_have "env.AR_aarch64_unknown_qnx=\"$root/bin/qnx-ar\"")"
check "no CRATE_CC_NO_DEFAULTS" "" "$(grep CRATE_CC_NO_DEFAULTS "$tmp/cargo-args")"
# std's sources recorded at /rustc/<the toolchain's commit>, as profile rustflags, which cargo adds to
# the user's rustflags from wherever they come.
std_remap="[\"--remap-path-prefix=$tmp/sysroot/lib/rustlib/src/rust=/rustc/0123456789abcdef0123456789abcdef01234567\"]"
check "--config: profile rustflags allowed" yes "$(args_have 'unstable.profile-rustflags=true')"
check "--config: std's sources at /rustc/<commit>, dev" yes "$(args_have "profile.dev.rustflags=$std_remap")"
check "--config: std's sources at /rustc/<commit>, release" yes "$(args_have "profile.release.rustflags=$std_remap")"
check "--config: no rustflags of qnx-mac's that would replace the user's" "" \
  "$(grep -E '^(build|target\.[^.]*)\.rustflags=' "$tmp/cargo-args")"
FAKE_COMMIT="" fcargo build
check "a toolchain without a commit hash: no remapping, a build all the same" "0 no no" \
  "$status $(args_have 'unstable.profile-rustflags=true') $(grep -q remap-path-prefix "$tmp/cargo-args" && echo yes || echo no)"

# A workspace's Cargo.toml that sets rustflags in [profile.dev] or [profile.release]: the remapping
# would replace them (a configuration's profile rustflags replace a manifest's), so it is left out of
# that profile, the other keeps it, and one warning says how to keep it, for the profiles built.
std_flag="--remap-path-prefix=$tmp/sysroot/lib/rustlib/src/rust=/rustc/0123456789abcdef0123456789abcdef01234567"
mkdir -p "$tmp/manifest"
manifest() { printf '%b' "$1" > "$tmp/manifest/Cargo.toml"; }  # Usage: manifest <TOML, with \n>
no_remap() { grep -q remap-path-prefix "$tmp/cargo-args" && echo no || echo yes; }
warnings() { grep -c '^qnx-mac: warning: ' "$tmp/err"; }
mcargo() { FAKE_MANIFEST="$tmp/manifest/Cargo.toml" fcargo "$@"; }  # fcargo with the manifest found
manifest '[package]\nname = "m"\n'
mcargo build
check "a manifest without profile rustflags: the remapping in both, no warning" "yes yes 0" \
  "$(args_have "profile.dev.rustflags=$std_remap") $(args_have "profile.release.rustflags=$std_remap") $(grep -c 'warning' "$tmp/err")"
manifest 'cargo-features = ["profile-rustflags"]\n[package]\nname = "m"\n[profile.dev]\nrustflags = ["--cfg", "mine"]\n'
mcargo build
check "manifest [profile.dev] rustflags: cargo's status" 0 "$status"
check "manifest [profile.dev] rustflags: no remapping for dev, release keeps it" "no yes yes" \
  "$(grep -q '^profile\.dev\.' "$tmp/cargo-args" && echo yes || echo no) $(args_have "profile.release.rustflags=$std_remap") $(args_have 'unstable.profile-rustflags=true')"
check "manifest [profile.dev] rustflags: one warning" 1 "$(warnings)"
contains "manifest [profile.dev] rustflags: the warning names the manifest and the table" \
  "warning: $tmp/manifest/Cargo.toml sets rustflags in [profile.dev], which qnx-mac's remapping" "$tmp/err"
contains "manifest [profile.dev] rustflags: says what GDB loses" "QNX's GDB may not name this program's threads." "$tmp/err"
lacks "manifest [profile.dev] rustflags: not that GDB loses std's sources, which it finds" "find std's sources" "$tmp/err"
contains "manifest [profile.dev] rustflags: to move them to .cargo/config.toml" \
  "To have both, move those rustflags to the same table in the project's .cargo/config.toml, where cargo adds qnx-mac's to them." "$tmp/err"
contains "manifest [profile.dev] rustflags: the flag, as a second choice, and why" \
  "(Adding \"$std_flag\" to them works too, but that path is this toolchain's on this Mac: it changes with rustup update, and differs for anyone else.)" "$tmp/err"
check "locate-project: the workspace's root" "locate-project --workspace --message-format plain" "$(paste -sd ' ' - < "$tmp/locate-args")"
# The warning is for the profiles the command builds: dev's rustflags don't reach a release build, or a
# custom profile that inherits release; they reach test and a custom profile that inherits dev.
manifest '[profile.dev]\nrustflags = ["--cfg", "mine"]\n[profile.rel2]\ninherits = "release"\n[profile.dev2]\ninherits = "dev"\n'
for args in "build --release" "build -r" "check -vr" "run --profile release" "build --profile=rel2" "bench" "test --release" "rustc --profile bench" \
  "run -r prog --profile dev"; do
  # shellcheck disable=SC2086 # the words of $args are cargo's arguments
  mcargo $args
  check "manifest [profile.dev] rustflags, cargo $args: no remapping for dev, no warning" "no 0" \
    "$(grep -q '^profile\.dev\.' "$tmp/cargo-args" && echo yes || echo no) $(warnings)"
done
for args in "test" "check --profile dev2" "rustc --profile check" "check --profile test" "build -p r" "clippy" "doc" \
  "run prog --release" "run --bin x prog -r" "rustc --lib x --release"; do
  # shellcheck disable=SC2086
  mcargo $args
  check "manifest [profile.dev] rustflags, cargo $args: warned" 1 "$(grep -c '^qnx-mac: warning: .* sets rustflags in \[profile.dev\], which' "$tmp/err")"
done
# An alias or a cargo-<name> program (cargo xc, cargo nextest) may build: the manifest is read as for a
# build, and the warning names every profile it might use. cargo metadata or fmt don't look.
manifest '[profile.release]\nrustflags = ["--cfg", "mine"]\n'
for args in "xc" "nextest run" "udeps --all-targets"; do
  # shellcheck disable=SC2086
  mcargo $args
  check "manifest [profile.release] rustflags, cargo $args: no remapping for release, a warning" "no yes 1" \
    "$(grep -q '^profile\.release\.' "$tmp/cargo-args" && echo yes || echo no) $(args_have "profile.dev.rustflags=$std_remap") $(grep -c '^qnx-mac: warning: .* sets rustflags in \[profile.release\], which' "$tmp/err")"
done
mcargo xc --profile dev
check "manifest [profile.release] rustflags, an alias with --profile dev: no warning" 0 "$(warnings)"
# An alias qnx-mac follows builds the profiles of the command it stands for.
FAKE_ALIASES='xr="build --release"' mcargo xr
check "manifest [profile.release] rustflags, an alias of build --release: warned" 1 "$(warnings)"
FAKE_ALIASES='xd="build"' mcargo xd
check "manifest [profile.release] rustflags, an alias of build: no warning" 0 "$(warnings)"
for args in metadata fmt "locate-project" "generate-lockfile" "help build"; do
  # shellcheck disable=SC2086
  mcargo $args
  check "cargo $args: no look at the manifest, the remapping as usual" "no yes" \
    "$([[ -f "$tmp/locate-args" ]] && echo yes || echo no) $(args_have "profile.release.rustflags=$std_remap")"
done
manifest '[profile]\nrelease = { rustflags = ["--cfg", "mine"] }\n"dev".rustflags = ["-Copt-level=1"]\n'
mcargo xc
check "manifest rustflags in both profiles (inline table, quoted dotted key): no remapping at all" "yes no" \
  "$(no_remap) $(args_have 'unstable.profile-rustflags=true')"
contains "manifest rustflags in both profiles, an alias: one warning names both" "sets rustflags in [profile.dev] and [profile.release], which" "$tmp/err"
check "manifest rustflags in both profiles: one warning" 1 "$(warnings)"
# Rustflags that hold the remapping already, as one flag or two: left as they are, with no warning.
manifest "[profile.release]\nrustflags = [\"--cfg\", \"mine\", \"$std_flag\"]\n[profile.dev]\nrustflags = [\"--remap-path-prefix\", \"${std_flag#--remap-path-prefix=}\"]\n"
mcargo xc
check "manifest rustflags that hold the remapping: no warning, no remapping of qnx-mac's" "0 yes" \
  "$(grep -c 'warning' "$tmp/err") $(no_remap)"
manifest "[profile.dev]\nrustflags = [\"--remap-path-prefix=/elsewhere=/rustc/0000\"]\n"
mcargo build
check "manifest rustflags with another toolchain's remapping: warned" 1 "$(grep -c '^qnx-mac: warning: .* sets rustflags in \[profile.dev\]' "$tmp/err")"
# Tables that cargo applies after a configuration's profile: they stay, and don't make qnx-mac leave
# its remapping out, but some replace it for std in the profiles that use them: test's, bench's and a
# custom profile's own rustflags, and a package."*" table's. Another warning says so, with the flag.
other_warning() {  # Usage: other_warning <table>: whether the warning for it is there.
  grep -qF "qnx-mac: warning: $tmp/manifest/Cargo.toml sets rustflags in $1, which std gets in place of qnx-mac's remapping of its sources to /rustc/<commit> (cargo applies them after it), so QNX's GDB may not name this program's threads. To keep it, add \"$std_flag\" to them; that path is this toolchain's on this Mac: it changes with rustup update, and differs for anyone else." "$tmp/err" &&
    echo yes || echo no
}
manifest '[profile.test]\nrustflags = ["x"]\n'
mcargo test
check "manifest [profile.test] rustflags, cargo test: the remapping in both, the warning" "yes yes 1 yes" \
  "$(args_have "profile.dev.rustflags=$std_remap") $(args_have "profile.release.rustflags=$std_remap") $(warnings) $(other_warning '[profile.test]')"
mcargo build
check "manifest [profile.test] rustflags, cargo build: no warning" 0 "$(warnings)"
manifest '[profile.foo]\ninherits = "bench"\n[profile.bench]\nrustflags = []\n'
mcargo build --profile foo
check "manifest [profile.bench] rustflags = [], a profile that inherits it: warned, it replaces the remapping" "yes 1 yes" \
  "$(args_have "profile.release.rustflags=$std_remap") $(warnings) $(other_warning '[profile.bench]')"
manifest '[profile.dev.package."*"]\nrustflags = ["x"]\n[profile.foo]\ninherits = "dev"\n[profile.foo.package."*"]\nopt-level = 1\n'
mcargo build --profile foo
check "manifest [profile.dev.package.\"*\"] rustflags, a profile that inherits dev: the remapping, the warning" "yes 1 yes" \
  "$(args_have "profile.dev.rustflags=$std_remap") $(warnings) $(other_warning '[profile.dev.package."*"]')"
manifest "[profile.release.package.\"*\"]\nrustflags = [\"$std_flag\"]\n[profile.release]\nrustflags = [\"x\"]\n"
mcargo build -r
check "manifest package.\"*\" rustflags that hold the remapping: std has it, no warning" "no 0" \
  "$(grep -q '^profile\.release\.' "$tmp/cargo-args" && echo yes || echo no) $(warnings)"
manifest '[profile.dev]\nrustflags = ["x"]\n[profile.test]\nrustflags = ["y"]\n'
mcargo test
check "manifest [profile.dev] and [profile.test] rustflags, cargo test: only test's warning" "1 yes" \
  "$(warnings) $(other_warning '[profile.test]')"
# What doesn't count, one table to a manifest, so that one counted for another can't hide: tables
# that cargo applies after a configuration's profile and that std doesn't get for a dev build, and
# look-alikes in comments, strings and other tables.
for table in '# [profile.dev]\n# rustflags = ["x"]\n' '[package]\nname = "m"\ndescription = """\n[profile.release]\nrustflags = ["x"]\n"""\n' \
  '[package]\nmetadata = { profile = { dev = { rustflags = ["x"] } } }\n' '[profile.dev.package."*"]\nopt-level = 1\n' \
  '[profile.dev.package.m]\nrustflags = ["x"]\n' '[profile.release.package."*"]\nrustflags = ["x"]\n' \
  '[profile.dev.build-override]\nrustflags = ["x"]\n' '[profile.foo]\ninherits = "dev"\nrustflags = ["x"]\n' \
  '[profile.test]\nrustflags = ["x"]\n' '[profile.dev]\nopt-level = 1 # rustflags = ["x"]\n' '[profile.dev]\nrustflags = []\n'; do
  manifest "$table"
  mcargo build
  check "$(printf '%b' "$table" | paste -sd '|' - | cut -c1-60), cargo build: the remapping in both, no warning" "yes yes 0" \
    "$(args_have "profile.dev.rustflags=$std_remap") $(args_have "profile.release.rustflags=$std_remap") $(grep -c 'warning' "$tmp/err")"
done
# --manifest-path, as given (not one after --); any other cargo command than a build doesn't look.
mcargo build --manifest-path "$tmp/manifest/Cargo.toml" -- --manifest-path x
check "--manifest-path: given to locate-project" "locate-project --workspace --message-format plain --manifest-path $tmp/manifest/Cargo.toml" \
  "$(paste -sd ' ' - < "$tmp/locate-args")"
mcargo test --manifest-path="$tmp/manifest/Cargo.toml"
check "--manifest-path=: given to locate-project" "locate-project --workspace --message-format plain --manifest-path $tmp/manifest/Cargo.toml" \
  "$(paste -sd ' ' - < "$tmp/locate-args")"
mcargo tree
check "cargo tree: no look at the manifest" no "$([[ -f "$tmp/locate-args" ]] && echo yes || echo no)"
# A manifest that can't be read as TOML: the remapping as usual, and a warning that says so.
manifest '[profile.dev\nrustflags = ["x"]\n'
mcargo build
check "a manifest that isn't TOML: the remapping, a build all the same" "0 yes yes" \
  "$status $(args_have "profile.dev.rustflags=$std_remap") $(args_have "profile.release.rustflags=$std_remap")"
contains "a manifest that isn't TOML: says so" \
  "warning: couldn't read the profiles of $tmp/manifest/Cargo.toml (line 1: expected ] after a table's name)" "$tmp/err"
# TOML 1.1, which cargo 1.96 and later read: an inline table over several lines, with a trailing comma.
manifest '[dependencies]\ncc = {\n    version = "=1.2.60",\n}\n[profile.dev]\nrustflags = ["--cfg", "mine"]\n'
mcargo build
check "a TOML 1.1 inline table: read, dev's rustflags kept, one warning" "no 1" \
  "$(grep -q '^profile\.dev\.' "$tmp/cargo-args" && echo yes || echo no) $(warnings)"
lacks "a TOML 1.1 inline table: no warning that it can't be read" "couldn't read" "$tmp/err"

# profile-rustflags.pl on its own: what cargo would read, and nothing that a comment, a string or an
# inline table holds. Usage: profiles <expected> <TOML, with \n> [remap [profile...]]
profiles() {
  local got expected="$1" toml="$2"
  shift 2
  printf '%b' "$toml" > "$tmp/manifest/Cargo.toml"
  got="$(perl "$root/libexec/qnx-mac/profile-rustflags.pl" "$tmp/manifest/Cargo.toml" "$@" 2>&1 | paste -sd ' ' -)"
  check "profile-rustflags.pl: $(printf '%b' "$toml" | paste -sd '|' - | cut -c1-70)${1+ ($*)}" "$expected" "${got#"$tmp/manifest/Cargo.toml: "}"
}
profiles "" '[package]\nname = "a"\n'
profiles "dev" '[profile.dev]\nrustflags = ["--cfg", "x"]\n'
profiles "dev" 'profile.dev.rustflags = ["a"]\n[package]\nname="a"\n'
profiles "release" "[ profile . 'release' ]\nrustflags=['a']"
profiles "dev" '[profile.dev]\n"rust\\u0066lags" = ["a"]\r\n'
profiles "dev" '[profile.dev]\nrustflags = [\n  "--cfg", # a comment ]\n  "x",\n]\n'
profiles "" "[package]\ndescription = '''\n[profile.release]\nrustflags = [\"x\"]\n'''\n"
profiles "" '[profile.dev]\nx = """a\\"""" \nrustflags2 = ["a"]\n'
profiles "" '[package.metadata]\nf = 1.5\nd = 1979-05-27 07:32:00Z\n[[bin]]\nname = "x"\n[[bin]]\nname = "y"\n[profile.dev]\ndebug = true\n'
profiles "dev remapped" '[profile.dev]\nrustflags = ["--remap-path-prefix=/a=/b"]\n' /a=/b
profiles "dev" '[profile.dev]\nrustflags = ["--remap-path-prefix=/a=/b"]\n' /a=/c
# TOML 1.1's inline tables: over lines, with comments, a trailing comma, newlines around =; not an
# empty entry, nor a newline in a key.
profiles "dev" '[dependencies]\ncc = {\n    version = "=1.2.60",\n}\n[profile.dev]\nrustflags = ["x"]\n'
profiles "release" 'p = { # a comment\n  v = "1" # another\n  , w = { a = 1, },\n}\n[profile]\nrelease = {\n  rustflags # here\n  =\n  ["x"],\n}\n'
profiles "" 'p = {\n}\nq = {}\n[profile.dev]\nx = { rustflags = ["x"] }\n'
profiles "line 1: expected a key" 'p = { , }\n'
profiles "line 1: expected a key" 'p = { a = 1,, }\n'
profiles "line 2: expected = in an inline table" 'p = { a\n.b = 1 }\n'
# TOML 1.1's escapes (\e, \xHH as U+00HH, in UTF-8) and times without seconds; an escape TOML
# doesn't have is an error, as it is to cargo.
profiles "dev remapped" '[profile.dev]\nrustflags = ["--remap-path-prefix=/\\xe9\\u00e9\\e=/b"]\nt = 07:32\nd = 1979-05-27 07:32\n' $'/\xc3\xa9\xc3\xa9\x1b=/b'
profiles "line 1: an escape that TOML doesn't have" 'a = "\\q"\n'
# Multi-line strings: a newline right after the quotes isn't part of it, a line-ending backslash
# removes the space after it, up to five quotes end it.
profiles "dev remapped" '[profile.dev]\nrustflags = ["""\n--remap-path-\\\n     prefix=/a=/b""", '"'''"'x'"''''"']\n' /a=/b
profiles "" 'a = """""x"""""\nb = """\n[profile.dev]\nrustflags = ["x"]"""\n'
profiles "line 1: expected the end of the line" 'a = """x""""""\n'
# The table std gets rustflags from in place of the remapping, for the profiles given.
chain='[profile.dev]\nrustflags = ["d"]\n[profile.a]\ninherits = "test"\n[profile.b]\ninherits = "b"\n'
profiles "dev lost [profile.dev]" "$chain" /r dev test a
profiles "dev" "$chain" /r release bench
profiles "dev lost [profile.dev]" "$chain" /r unknown
profiles "dev lost [profile.dev]" "$chain" /r b
profiles "lost [profile.test] lost [profile.release.package.\"*\"]" '[profile.test]\nrustflags = ["t"]\n[profile.release.package."*"]\nrustflags = ["r"]\n[profile.c]\ninherits = "dev"\n' /r test release dev c
profiles "lost [profile.release.package.\"*\"]" '[profile.release.package."*"]\nrustflags = ["r"]\n[profile.bench]\nrustflags = ["b"]\n' /r bench
profiles "release remapped" '[profile.release]\nrustflags = ["--remap-path-prefix=/r"]\n[profile.c]\ninherits = "release"\nrustflags = ["--remap-path-prefix", "/r"]\n' /r c release
# In time linear in the file's size: a few megabytes of strings and inline tables, and long strings
# (each string once searched the rest of the file for """, minutes for this one).
perl -e 'print "[dependencies]\n"; for (1 .. 40000) { print "d$_ = { version = \"=1.$_\", features = [\x27a\x27, \"b\"] }\n" }
  print "[package.metadata]\nb = \"", "y" x 200000, "\"\nc = \"\"\"", "z\\n" x 100000, "\"\"\"\nd = \x27\x27\x27", "w" x 300000, "\x27\x27\x27\n";
  print "[profile.dev]\nrustflags = [\"x\"]\n"' > "$tmp/manifest/Cargo.toml"
started="$(perl -MTime::HiRes=time -e 'printf "%.3f", time')"
got="$(perl "$root/libexec/qnx-mac/profile-rustflags.pl" "$tmp/manifest/Cargo.toml" 2>&1)"
took="$(perl -MTime::HiRes=time -e 'printf "%.1f", time - $ARGV[0]' "$started")"
check "profile-rustflags.pl: a $(($(wc -c < "$tmp/manifest/Cargo.toml") / 1048576)) MB manifest, in less than 10 s (took $took s)" "dev yes" \
  "$got $(perl -e 'print $ARGV[0] < 10 ? "yes" : "no"' "$took")"

# cargo's arguments on one line, with each run of qnx-mac's own --config pairs as <qnx-mac>.
cargo_line() {
  perl -e 'chomp(my @a = <STDIN>); my @o;
    for (my $i = 0; $i < @a; $i++) {
      if ($a[$i] eq "--config" && $i + 1 < @a && $a[$i + 1] =~ /^(build\.(target|rustc-workspace-wrapper)=|unstable\.|target\.aarch64-unknown-qnx\.|env\.((CC|CXX|AR)_aarch64_unknown_qnx|LLVM_PROFILER_RT_LIB)=|profile\.(dev|release)\.rustflags=\["--remap-path-prefix=)/) {
        push @o, "<qnx-mac>" unless @o && $o[-1] eq "<qnx-mac>";
        $i++;
        next;
      }
      push @o, $a[$i];
    }
    print join(" ", @o), "\n"' < "$tmp/cargo-args"
}
fcargo build --release
check "the command, qnx-mac's --config, then the arguments as given" "build <qnx-mac> --release" "$(cargo_line)"
fcargo b
check "an alias: b is build" "build <qnx-mac>" "$(cargo_line)"
# A --config after the command replaces every --config before it (clap's global arguments), so
# qnx-mac's go right after cargo's own commands, and the user's add to them, left to right, in each
# form cargo takes. Arguments of the program's (after --, or after cargo run's program name) stay.
fcargo build --config 'env.MINE="1"' --release
check "a user's --config: after qnx-mac's" "0|build <qnx-mac> --config env.MINE=\"1\" --release" "$status|$(cargo_line)"
check "a user's --config: qnx-mac's all there" "yes yes yes" \
  "$(args_have 'build.target="aarch64-unknown-qnx"') $(args_have 'unstable.build-std=["std", "panic_unwind", "panic_abort"]') $(args_have "target.aarch64-unknown-qnx.linker=\"$root/bin/qnx-clang\"")"
fcargo check --config='profile.dev.rustflags=["--cfg", "mine"]' --config "$tmp/prog.c"
check "a user's --config=KEY=VALUE and --config PATH: after qnx-mac's" \
  "check <qnx-mac> --config=profile.dev.rustflags=[\"--cfg\", \"mine\"] --config $tmp/prog.c" "$(cargo_line)"
fcargo --json test --config 'env.MINE="1"' -- --nocapture --config x
check "--json: the command, qnx-mac's --config, --message-format, then the arguments" \
  "test <qnx-mac> --message-format=json-render-diagnostics --config env.MINE=\"1\" -- --nocapture --config x" "$(cargo_line)"
fcargo run prog --config 'env.MINE="1"'
check "cargo run's program arguments stay as given" "run <qnx-mac> prog --config env.MINE=\"1\"" "$(cargo_line)"
# clippy, a cargo-<name> program that hands its arguments to cargo check: cargo gives it none of the
# --config before the command.
fcargo clippy --config 'env.MINE="1"' -- -D warnings
check "clippy: qnx-mac's --config after the command" "clippy <qnx-mac> --config env.MINE=\"1\" -- -D warnings" "$(cargo_line)"
# cargo's built-in aliases are the commands they stand for, unless an alias of the user's replaces one.
fcargo rm serde
check "cargo rm: cargo remove, qnx-mac's --config after the command" "remove <qnx-mac> serde" "$(cargo_line)"
# An alias of the user's is followed, as cargo follows it (cargo config get, string or array, aliases of
# aliases, the alias's words before the arguments given), to the command it stands for, which gets
# qnx-mac's --config after it. An alias that ends at clippy would otherwise get none of them.
aliases='lint="clippy -- -D warnings"
lint2=["lint", "--all-targets"]
xb=" build   --release "
rm=["run", "--", "x"]
b="check --config env.B=1"
i="install --path ."
l1="l2"
l2="l1"
nt="nextest run"
v="-v build"
none=[]'
for case in "lint|clippy <qnx-mac> -- -D warnings" "lint2 -p a|clippy <qnx-mac> -- -D warnings --all-targets -p a" \
  "xb --config env.MINE=1|build <qnx-mac> --release --config env.MINE=1" \
  "rm --config env.MINE=1|run <qnx-mac> -- x --config env.MINE=1" "b|check <qnx-mac> --config env.B=1"; do
  # shellcheck disable=SC2086  # split on purpose
  FAKE_ALIASES="$aliases" fcargo ${case%%|*}
  check "a user's alias, cargo ${case%%|*}: its command, qnx-mac's --config after it" "0|${case#*|}" "$status|$(cargo_line)"
done
# An alias of the user's named clippy replaces cargo-clippy, as it does in cargo (with a warning).
FAKE_ALIASES="$aliases
clippy=\"check --all-targets\"" fcargo lint
check "a user's alias named clippy: followed too" "check <qnx-mac> --all-targets -- -D warnings" "$(cargo_line)"
FAKE_ALIASES="$aliases" fcargo lint2
check "a user's alias: one cargo config get for each name followed, clippy too (an alias may replace it)" \
  "-Zunstable-options config get --format json-value alias.lint2|-Zunstable-options config get --format json-value alias.lint|-Zunstable-options config get --format json-value alias.clippy" \
  "$(paste -sd '|' - < "$tmp/config-get-log")"
FAKE_ALIASES="$aliases" fcargo build
check "cargo's own command: no cargo config get" no "$([[ -e "$tmp/config-get-log" ]] && echo yes || echo no)"
FAKE_ALIASES="$aliases" fcargo --json lint
check "--json with a user's alias of clippy" "0 clippy <qnx-mac> --message-format=json-render-diagnostics -- -D warnings" "$status $(cargo_line)"
FAKE_ALIASES="$aliases" fcargo i
check "a user's alias of cargo install: refused" "126 none" "$status $([[ -e "$tmp/cargo-args" ]] && echo ran || echo none)"
contains "a user's alias of cargo install: says so" "qnx-mac cargo doesn't install (your alias i runs cargo install)" "$tmp/err"
# An alias qnx-mac doesn't follow (cargo reports a loop, parses an option, runs a cargo-<name> program
# that may not take --config after its name), or a cargo-<name> program (cargo fmt doesn't take --config;
# cargo nextest only after run): qnx-mac's --config before the command.
for args in "xc --config env.MINE=1" "nextest run" "fmt --check" "l1" "nt" "v" "none"; do
  # shellcheck disable=SC2086  # split on purpose
  FAKE_ALIASES="$aliases" fcargo $args
  check "cargo $args: qnx-mac's --config before the command" "<qnx-mac> $args" "$(cargo_line)"
done
fcargo --timeout 600 --env RUST_BACKTRACE=1 --env 'A=two words' --file "$tmp/prog.c" test
check "--timeout, --env and --file go to the runner" yes \
  "$(args_have "target.aarch64-unknown-qnx.runner=[\"$root/libexec/qnx-mac/cargo-runner\", \"--timeout\", \"600\", \"--env\", \"RUST_BACKTRACE=1\", \"--env\", \"A=two words\", \"--file\", \"$tmp/prog.c\", \"--\"]")"
contains "test with no persistent VM: says to start one" "qnx-mac vm start" "$tmp/err"
# A path with a quote, a backslash and a space is quoted for TOML.
mkdir -p "$tmp/odd \"dir\\"
cp "$tmp/prog.c" "$tmp/odd \"dir\\/x.c"
fcargo --file "$tmp/odd \"dir\\/x.c" run
check "a --file path with quotes and a backslash: TOML-quoted" yes \
  "$(args_have "target.aarch64-unknown-qnx.runner=[\"$root/libexec/qnx-mac/cargo-runner\", \"--file\", \"$tmp/odd \\\"dir\\\\/x.c\", \"--\"]")"

# Refused before cargo runs, with 126 and a reason.
for case in "build --target x86_64-apple-darwin|builds for aarch64-unknown-qnx only, not x86_64-apple-darwin" \
  "build --target=x86_64-pc-qnx|not x86_64-pc-qnx" "build --target|--target needs a target" \
  "install ripgrep|cargo install puts programs in ~/.cargo/bin" "--bogus build|unknown cargo option: --bogus" \
  "--json fmt|--json works with cargo build" "--json build --message-format short|--json sets cargo's --message-format" \
  "--timeout 0 build|--timeout needs a whole number" "--env 1X=1 build|can only use letters" \
  "--file $tmp/nope run|file not found" "--max-output 100 --json build|at least 256" "--max-output 1000 build|--max-output needs --json" \
  "|usage: qnx-mac cargo" "--print-config build|--print-config takes no cargo command"; do
  # shellcheck disable=SC2086  # split on purpose
  fcargo ${case%%|*}
  check "'qnx-mac cargo ${case%%|*}': 126" 126 "$status"
  # With --json the message is the JSON result's error, on standard output.
  cat "$tmp/out" "$tmp/err" > "$tmp/both"
  contains "'qnx-mac cargo ${case%%|*}': says so" "${case#*|}" "$tmp/both"
done
# --help and -h: the cargo part of the usage, and cargo isn't run. After the command it is cargo's.
for flag in --help -h "--json --help"; do
  # shellcheck disable=SC2086  # split on purpose
  fcargo $flag
  check "'qnx-mac cargo $flag': 0" 0 "$status"
  check "'qnx-mac cargo $flag': the cargo usage" "Usage:|  qnx-mac cargo [options] <cargo command> [cargo arguments...]" \
    "$(head -2 "$tmp/out" | paste -sd '|' -)"
  contains "'qnx-mac cargo $flag': its options" "--print-config" "$tmp/out"
  check "'qnx-mac cargo $flag': only the cargo part" "" "$(grep -E '^  qnx-mac (run|editor) ' "$tmp/out")"
  check "'qnx-mac cargo $flag': nothing on stderr" "" "$(cat "$tmp/err")"
  check "'qnx-mac cargo $flag': cargo isn't run" no "$([[ -f "$tmp/cargo-args" ]] && echo yes || echo no)"
done
fcargo build --help
check "'qnx-mac cargo build --help' is cargo's" yes "$(args_have --help)"
fcargo run -- -h
check "'qnx-mac cargo run -- -h': -h is the program's, after cargo's --" "0 yes yes" "$status $(args_have --) $(args_have -h)"
fcargo build --target aarch64-unknown-qnx
check "--target aarch64-unknown-qnx is accepted" 0 "$status"
fcargo run -- --target x86_64-apple-darwin
check "--target after -- is the program's" 0 "$status"
# cargo run's, rustc's and rustdoc's first word that is neither an option nor an option's value starts
# the arguments of the program, rustc or rustdoc, which are theirs.
for args in "run prog --target x86_64-apple-darwin" "run --bin rust-check hello --config build.target=x86_64-apple-darwin" \
  "run -p a -j 2 -Fx --color never --bin=b --release prog --target=x86_64-apple-darwin" "run -pa -j4 prog --target x" \
  "rustc --lib --target-dir t -- --target x" "rustc --lib x --target x" "rustdoc --open x --target x"; do
  # shellcheck disable=SC2086  # split on purpose
  fcargo $args
  check "cargo $args: the program's, accepted and passed as given" "0|${args#* }" "$status|$(tail -n $(($(wc -w <<< "$args") - 1)) "$tmp/cargo-args" | paste -sd " " -)"
done
# An option's value, or a cargo test or bench name, doesn't start them.
for args in "run --bin x --target x86_64-apple-darwin prog" "run --bin --target x86_64-apple-darwin" "run -vp a --target x86_64-apple-darwin" \
  "run -j 2 --target x86_64-apple-darwin" "run --color never --features f --target x86_64-apple-darwin" "test name --target x86_64-apple-darwin" "bench name --target=x86_64-apple-darwin"; do
  # shellcheck disable=SC2086  # split on purpose
  fcargo $args
  check "cargo $args: refused" "126 none" "$status $([[ -e "$tmp/cargo-args" ]] && echo ran || echo none)"
done
# A user's --config of build.target would win over qnx-mac's: refused unless it is QNX's. qnx-mac asks
# cargo config get what the user's --config make of it after its own, in either form, a file too, and
# those in an alias; the real toolchain's answers are checked below.
FAKE_BUILD_TARGET='"x86_64-apple-darwin"' fcargo check --config '"build".target="x86_64-apple-darwin"' --config=env.A=1
check "a --config of another build.target: 126, cargo not run" "126 none" "$status $([[ -e "$tmp/cargo-args" ]] && echo ran || echo none)"
contains "a --config of another build.target: says so" \
  "qnx-mac cargo builds for aarch64-unknown-qnx only, not x86_64-apple-darwin (build.target, by your --config \"build\".target=\"x86_64-apple-darwin\" --config env.A=1); for another target, run cargo itself" "$tmp/err"
check "a --config of another build.target: cargo config get, with qnx-mac's target first, then the user's in order" \
  "-Zunstable-options config get --format json-value --config build.target=\"aarch64-unknown-qnx\" --config \"build\".target=\"x86_64-apple-darwin\" --config env.A=1 build.target" \
  "$(cat "$tmp/config-get-log")"
FAKE_ALIASES='xt=["check", "--config", "build.target=\"x\""]' FAKE_BUILD_TARGET='"x"' fcargo xt --config "$tmp/prog.c"
check "a --config of another build.target in an alias, and a file: refused" 126 "$status"
contains "a --config of another build.target in an alias, and a file: both asked about" \
  "--config build.target=\"aarch64-unknown-qnx\" --config build.target=\"x\" --config $tmp/prog.c build.target" "$tmp/config-get-log"
fcargo check --config 'build.target="aarch64-unknown-qnx"'
check "a --config of QNX's build.target: accepted" "0 yes" "$status $(args_have 'build.target="aarch64-unknown-qnx"')"
# One cargo can't read or merge is cargo's to report, as it does when it runs.
FAKE_CONFIG_ERROR="failed to merge --config argument" fcargo check --config "build.target=['aarch64-unknown-qnx']"
check "a --config that cargo config get can't read: left to cargo" "0 yes" "$status $(args_have "build.target=['aarch64-unknown-qnx']")"
fcargo check
check "no --config of the user's: no cargo config get" no "$([[ -e "$tmp/config-get-log" ]] && echo yes || echo no)"
FAKE_BUILD_TARGET='"x86_64-apple-darwin"' fcargo run -- --config build.target=x86_64-apple-darwin
check "a --config of build.target after -- is the program's: not asked about" "0 no" "$status $([[ -e "$tmp/config-get-log" ]] && echo yes || echo no)"
FAKE_BUILD_TARGET='"x86_64-apple-darwin"' fcargo run prog --config build.target=x86_64-apple-darwin
check "a --config of build.target after cargo run's program is the program's: not asked about" "0 no" "$status $([[ -e "$tmp/config-get-log" ]] && echo yes || echo no)"

# The exit status is cargo's.
FAKE_CARGO_STATUS=101 fcargo test
check "cargo's status: 101" 101 "$status"
FAKE_CARGO_STATUS=7 fcargo run
check "cargo run's status (the program's): 7" 7 "$status"

# --json: one summary, from cargo's messages and the runner's results.
fcargo --json build --release
check "--json: cargo's status" 0 "$status"
check "--json: valid JSON" valid "$(valid_json "$tmp/out")"
check "--json: one line" 1 "$(grep -c . "$tmp/out")"
check "--json: --message-format right after the command and qnx-mac's --config" "build <qnx-mac> --message-format=json-render-diagnostics --release" \
  "$(cargo_line)"
check "--json: ok, exit_code, command" "true 0 build" "$(json "$tmp/out" ok) $(json "$tmp/out" exit_code) $(json "$tmp/out" command)"
check "--json: toolchain, rustc, bootstrap" "stable 1.99.1 true" \
  "$(json "$tmp/out" toolchain) $(json "$tmp/out" rustc) $(json "$tmp/out" bootstrap)"
check "--json: the build script isn't an artifact" 2 "$(json "$tmp/out" artifacts)"
check "--json: the program" "$tmp/prog bin prog" \
  "$(json "$tmp/out" artifacts/0/path) $(json "$tmp/out" artifacts/0/kind) $(json "$tmp/out" artifacts/0/name)"
check "--json: what the program is" "AArch64 /usr/lib/ldqnx-64.so.2 $(stat -f %z "$tmp/prog")" \
  "$(json "$tmp/out" artifacts/0/machine) $(json "$tmp/out" artifacts/0/interpreter) $(json "$tmp/out" artifacts/0/bytes)"
check "--json: the libraries it needs" "libc.so.6" "$(json "$tmp/out" artifacts/0/needed/0)"
check "--json: a unit-test binary's kind" test "$(json "$tmp/out" artifacts/1/kind)"
contains "--json: cargo's text in diagnostics" "Compiling prog" "$tmp/out"
check "--json: no runs for a build" "null null" "$(json "$tmp/out" runs) $(json "$tmp/out" tests)"
FAKE_RUNS=1 FAKE_CARGO_STATUS=101 fcargo --json --max-output 1024 test
check "--json test: cargo's status" 101 "$status"
check "--json test: valid JSON, for escape codes and invalid UTF-8 too" valid "$(valid_json "$tmp/out")"
check "--json test: ok and exit_code" "false 101" "$(json "$tmp/out" ok) $(json "$tmp/out" exit_code)"
check "--json test: --max-output goes to the runner" yes "$(grep -c -- '"--max-output", "1024"' "$tmp/cargo-args" | sed 's/^1$/yes/')"
check "--json test: every run" 2 "$(json "$tmp/out" runs)"
check "--json test: a run's program and arguments" "$tmp/prog-test --nocapture 101" \
  "$(json "$tmp/out" runs/0/program) $(json "$tmp/out" runs/0/args/0) $(json "$tmp/out" runs/0/exit_code)"
# Coloured, as on QNX's console in a one-shot run.
check "--json test: a test binary's counts" "$tmp/prog-test 101 2 1 1" \
  "$(json "$tmp/out" tests/0/path) $(json "$tmp/out" tests/0/exit_code) $(json "$tmp/out" tests/0/passed) $(json "$tmp/out" tests/0/failed) $(json "$tmp/out" tests/0/ignored)"
check "--json test: a binary that timed out has no counts" "$tmp/crashed 124 null timed out" \
  "$(json "$tmp/out" tests/1/path) $(json "$tmp/out" tests/1/exit_code) $(json "$tmp/out" tests/1/passed) $(json "$tmp/out" tests/1/error)"
check "--json test: doctests, from rustdoc's report" "prog 0 1 0" \
  "$(json "$tmp/out" tests/2/doctests) $(json "$tmp/out" tests/2/exit_code) $(json "$tmp/out" tests/2/passed) $(json "$tmp/out" tests/2/failed)"
contains "--json test: rustdoc's report in output" "test src/lib.rs - add (line 3) ... ok" "$tmp/out"
check "--json test without --memcheck: memcheck null" null "$(json "$tmp/out" memcheck)"
# --memcheck goes to every run; the summary adds up their findings.
FAKE_RUNS=1 FAKE_MEMCHECK=1 FAKE_CARGO_STATUS=101 fcargo --json --memcheck --memcheck-stacks --memcheck-status 3 test
check "--memcheck, --memcheck-stacks and --memcheck-status go to the runner" yes \
  "$(args_have "target.aarch64-unknown-qnx.runner=[\"$root/libexec/qnx-mac/cargo-runner\", \"--results\", \"$(sed -n 's/.*"--results", "\([^"]*\)".*/\1/p' "$tmp/cargo-args")\", \"--memcheck\", \"--memcheck-stacks\", \"--memcheck-status\", \"3\", \"--\"]")"
check "--json --memcheck: the findings of all runs" "2 1 2 201 1 $tmp/prog-test" \
  "$(json "$tmp/out" memcheck/runs) $(json "$tmp/out" memcheck/error_count) $(json "$tmp/out" memcheck/leak_count) $(json "$tmp/out" memcheck/leaked_bytes) $(json "$tmp/out" memcheck/programs_with_findings) $(json "$tmp/out" memcheck/programs_with_findings/0)"
check "--json --memcheck: each run's own" "1 0" "$(json "$tmp/out" runs/0/memcheck/error_count) $(json "$tmp/out" runs/1/memcheck/error_count)"
fcargo --json build
check "--json build: no memcheck field" no "$(grep -q '"memcheck"' "$tmp/out" && echo yes || echo no)"
fcargo --memcheck=abort run
check "--memcheck=abort goes to the runner" yes "$(args_have "target.aarch64-unknown-qnx.runner=[\"$root/libexec/qnx-mac/cargo-runner\", \"--memcheck=abort\", \"--\"]")"
fcargo --memcheck=leaks test
check "--memcheck=leaks goes to the runner" yes "$(args_have "target.aarch64-unknown-qnx.runner=[\"$root/libexec/qnx-mac/cargo-runner\", \"--memcheck=leaks\", \"--\"]")"
for case in "--memcheck=bogus test|--memcheck takes report" "--memcheck-stacks test|--memcheck-stacks needs --memcheck" \
  "--memcheck-status 3 test|--memcheck-status needs --memcheck" "--memcheck --memcheck-status 200 test|from 1 to 123"; do
  # shellcheck disable=SC2086  # the options are words
  fcargo ${case%%|*}
  check "refused before cargo runs: ${case%%|*}" "126 none" "$status $([[ -e "$tmp/cargo-args" ]] && echo ran || echo none)"
  contains "refused: ${case%%|*}: says why" "${case#*|}" "$tmp/err"
done

# The runner, in a copy of the tree with a fake bin/qnx-mac that records when each run starts and ends:
# without a persistent VM, runs wait for each other (rustdoc runs doctests several at once, and only
# one QEMU boots at a time); into a running VM they go side by side. With --results, each run's JSON
# goes to a file in order, and nothing is printed.
mkdir -p "$tmp/tree/bin" "$tmp/tree/libexec/qnx-mac" "$tmp/runner-home/vm/persistent"
cp "$root/libexec/qnx-mac/cargo-runner" "$root/libexec/qnx-mac/config.sh" "$root/libexec/qnx-mac/layout.sh" "$tmp/tree/libexec/qnx-mac/"
cat > "$tmp/tree/bin/qnx-mac" <<'EOF'
#!/bin/bash
printf 'docker=%s QNX_MAC_USER_PATH=%s\n' "$(command -v docker)" "${QNX_MAC_USER_PATH-unset}" > "$FAKE_DIR/runner-env"
perl -MTime::HiRes=time -e 'printf "start %.3f\n", time' >> "$FAKE_DIR/runner-log"
sleep 0.5
perl -MTime::HiRes=time -e 'printf "end %.3f\n", time' >> "$FAKE_DIR/runner-log"
printf '{"ok":true,"exit_code":3,"args":"%s","summary_warning":"%s"}\n' "$*" "${QNX_MAC_COVERAGE_SUMMARY_WARNING-unset}"
exit 3
EOF
chmod +x "$tmp/tree/bin/qnx-mac"
runner_pair() {  # Two runs at once; prints "overlap" or "one at a time".
  rm -f "$tmp/runner-log"
  for _ in 1 2; do
    QNX_MAC_HOME="$tmp/runner-home" FAKE_DIR="$tmp" "$tmp/tree/libexec/qnx-mac/cargo-runner" --timeout 9 -- /x/prog a >>"$tmp/runner-out" &
  done
  wait
  perl -e 'my @e = map { [split] } <STDIN>; my ($depth, $max) = (0, 0);
    for (sort { $a->[1] <=> $b->[1] } @e) { $depth += $_->[0] eq "start" ? 1 : -1; $max = $depth if $depth > $max }
    print $max > 1 ? "overlap" : "one at a time"' < "$tmp/runner-log"
}
check "the runner without a persistent VM: one boot at a time" "one at a time" "$(runner_pair)"
echo "state=running" > "$tmp/runner-home/vm/persistent/state"
check "the runner into a running VM: side by side" overlap "$(runner_pair)"
rm -f "$tmp/runner-home/vm/persistent/state" "$tmp/runner-out"
mkdir -p "$tmp/results"
QNX_MAC_HOME="$tmp/runner-home" FAKE_DIR="$tmp" "$tmp/tree/libexec/qnx-mac/cargo-runner" --results "$tmp/results" \
  --env A=1 -- /x/prog 'two words' >"$tmp/runner-out"
check "the runner with --results: the program's status" 3 "$?"
check "the runner with --results: nothing printed" "" "$(cat "$tmp/runner-out")"
check "the runner with --results: the run's arguments" '["/x/prog","two words"]' "$(cat "$(head -1 "$tmp/results/index").argv")"
check "the runner with --results: qnx-mac run --json's result" "run --json --env A=1 -- /x/prog two words" \
  "$(json "$(head -1 "$tmp/results/index")" args)"
check "the runner with --results: the runs' coverage warnings leave the directory's summary to cargo's" 0 \
  "$(json "$(head -1 "$tmp/results/index")" summary_warning)"
QNX_MAC_HOME="$tmp/runner-home" FAKE_DIR="$tmp" "$tmp/tree/libexec/qnx-mac/cargo-runner" -- /x/prog >"$tmp/runner-out"
check "the runner without --results: the runs' coverage warnings whole" unset \
  "$(perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{summary_warning}' < "$tmp/runner-out")"
# qnx-mac cargo puts rustup's directory first on cargo's PATH; qnx-mac run gets the person's own back
# (QNX_MAC_USER_PATH), so that a program cargo install put there can't stand in for docker.
mkdir -p "$tmp/shadow" "$tmp/user-bin"
printf '#!/bin/bash\nexit 0\n' > "$tmp/shadow/docker"
cp "$tmp/shadow/docker" "$tmp/user-bin/docker"
chmod +x "$tmp/shadow/docker" "$tmp/user-bin/docker"
user_path="$tmp/user-bin:$PATH"
PATH="$tmp/shadow:$PATH" QNX_MAC_USER_PATH="$user_path" QNX_MAC_HOME="$tmp/runner-home" FAKE_DIR="$tmp" \
  "$tmp/tree/libexec/qnx-mac/cargo-runner" -- /x/prog >"$tmp/runner-out"
check "the runner: qnx-mac run gets the PATH qnx-mac cargo was given, not cargo's" \
  "docker=$tmp/user-bin/docker QNX_MAC_USER_PATH=unset" "$(cat "$tmp/runner-env")"
PATH="$tmp/shadow:$PATH" QNX_MAC_HOME="$tmp/runner-home" FAKE_DIR="$tmp" \
  "$tmp/tree/libexec/qnx-mac/cargo-runner" -- /x/prog >"$tmp/runner-out"
check "the runner, from a cargo of the person's (--print-config): PATH as it is" \
  "docker=$tmp/shadow/docker QNX_MAC_USER_PATH=unset" "$(cat "$tmp/runner-env")"

# --coverage: profiler_builtins in build-std with the profiler feature, the runtime for QNX, the
# wrapper that instruments the workspace's own crates, and --coverage=<absolute dir> for each run.
QNX_MAC_COVERAGE_RUNTIME="$tmp/libclang_rt.profile.a" fcargo --coverage test
check "--coverage: cargo runs" 0 "$status"
check "--coverage: profiler_builtins in build-std" yes "$(args_have 'unstable.build-std=["std", "panic_unwind", "panic_abort", "profiler_builtins"]')"
check "--coverage: build-std's features, and profiler" yes "$(args_have 'unstable.build-std-features=["panic-unwind", "backtrace", "default", "profiler"]')"
check "--coverage: the wrapper for the workspace's crates" yes "$(args_have "build.rustc-workspace-wrapper=\"$root/libexec/qnx-mac/coverage-rustc\"")"
check "--coverage: the runtime for profiler_builtins" yes "$(args_have "env.LLVM_PROFILER_RT_LIB=\"$tmp/libclang_rt.profile.a\"")"
check "--coverage: each run gets --coverage=<dir>, absolute" yes \
  "$(args_have "target.aarch64-unknown-qnx.runner=[\"$root/libexec/qnx-mac/cargo-runner\", \"--coverage=$tmp/qnx-coverage\", \"--\"]")"
QNX_MAC_COVERAGE_RUNTIME="$tmp/libclang_rt.profile.a" fcargo --coverage=out/cov test
check "--coverage=<dir>, relative: absolute for the runs" yes \
  "$(args_have "target.aarch64-unknown-qnx.runner=[\"$root/libexec/qnx-mac/cargo-runner\", \"--coverage=$tmp/out/cov\", \"--\"]")"
fcargo test
check "without --coverage: no profiler_builtins, no wrapper" "no no" \
  "$(grep -q profiler "$tmp/cargo-args" && echo yes || echo no) $(grep -q rustc-workspace-wrapper "$tmp/cargo-args" && echo yes || echo no)"
# Another LLVM: its profiles are in a format Homebrew's llvm-cov can't read; refused, naming the
# installed toolchains whose LLVM would do.
QNX_MAC_COVERAGE_RUNTIME="$tmp/libclang_rt.profile.a" FAKE_LLVM=21.1.3 fcargo --coverage test
check "--coverage with another LLVM: 126, cargo not run" "126 none" "$status $([[ -e "$tmp/cargo-args" ]] && echo ran || echo none)"
contains "--coverage with another LLVM: says why, and which toolchain would do" \
  "has LLVM 21.1.3. Of the toolchains installed, these have it: 1.99.1-aarch64-apple-darwin (qnx-mac cargo +1.99.1-aarch64-apple-darwin --coverage ...)" "$tmp/err"
QNX_MAC_COVERAGE_RUNTIME="$tmp/nowhere.a" fcargo --coverage test
check "--coverage, no runtime: 126, cargo not run" "126 none" "$status $([[ -e "$tmp/cargo-args" ]] && echo ran || echo none)"
contains "--coverage, no runtime: says so" "needs compiler-rt's profile runtime for QNX, which couldn't be built" "$tmp/err"
fcargo --coverage-continuous test
check "--coverage-continuous is refused, saying why" "126 yes" "$status $(grep -q "isn't offered for Rust" "$tmp/err" && echo yes)"
# --json: what the runs brought back, added up.
QNX_MAC_COVERAGE_RUNTIME="$tmp/libclang_rt.profile.a" FAKE_RUNS=1 FAKE_COVERAGE=1 FAKE_CARGO_STATUS=101 fcargo --json --coverage test
check "--json --coverage: the runs' profiles, one without, not complete" "2 1 /c/a.profraw 1 $tmp/crashed false" \
  "$(json "$tmp/out" coverage/runs) $(json "$tmp/out" coverage/profiles) $(json "$tmp/out" coverage/profiles/0) $(json "$tmp/out" coverage/programs_without_profile) $(json "$tmp/out" coverage/programs_without_profile/0) $(json "$tmp/out" coverage/complete)"
check "--json --coverage: the runs' warnings, with their programs' names" "prog-test: 2 profiles from an earlier build of prog were left out" \
  "$(json "$tmp/out" coverage/warning)"
check "--json --coverage, no profile in the directory: said, from the first run that has an error" "$tmp/qnx-coverage yes" \
  "$(json "$tmp/out" coverage/dir) $(grep -q '^no run brought a profile back: the program was killed at the timeout$' <<<"$(json "$tmp/out" coverage/error)" && echo yes)"
FAKE_RUNS=1 fcargo --json test
check "--json test without --coverage: coverage null" null "$(json "$tmp/out" coverage)"
# --print-config --coverage: the same, with one [build] table.
fcargo --coverage --print-config
check "--print-config --coverage: 0, one [build] table" "0 1" "$status $(grep -c '^\[build\]$' "$tmp/out")"
contains "--print-config --coverage: the wrapper under [build]" "rustc-workspace-wrapper = \"$root/libexec/qnx-mac/coverage-rustc\"" "$tmp/out"
contains "--print-config --coverage: the runtime's path, to build" "LLVM_PROFILER_RT_LIB = \"$tmp/home/.qnx-mac/coverage/runtime/$FAKE_BREW_LLVM/libclang_rt.profile.a\"" "$tmp/out"
contains "--print-config --coverage: says to build it" "qnx-mac coverage runtime" "$tmp/out"
# The wrapper: -C instrument-coverage only for QNX.
printf '#!/bin/sh\nprintf "%%s\\n" "$@"\n' > "$tmp/echo-rustc"
chmod +x "$tmp/echo-rustc"
check "coverage-rustc: -C instrument-coverage for a crate built for QNX" "yes yes no" \
  "$(grep -qx -- '-C instrument-coverage' <<<"$("$root/libexec/qnx-mac/coverage-rustc" "$tmp/echo-rustc" --crate-name a --target aarch64-unknown-qnx | tail -2 | paste -sd ' ' -)" && echo yes || echo no) $(grep -qx instrument-coverage <<<"$("$root/libexec/qnx-mac/coverage-rustc" "$tmp/echo-rustc" --target=aarch64-unknown-qnx)" && echo yes || echo no) $(grep -q instrument-coverage <<<"$("$root/libexec/qnx-mac/coverage-rustc" "$tmp/echo-rustc" --crate-name build_script_build)" && echo yes || echo no)"

# --print-config: the same settings as a .cargo/config.toml.
fcargo --env RUST_BACKTRACE=1 --print-config
check "--print-config: 0" 0 "$status"
cp "$tmp/out" "$tmp/config.toml"
contains "--print-config: the target" 'target = "aarch64-unknown-qnx"' "$tmp/config.toml"
contains "--print-config: [unstable]" '[unstable]' "$tmp/config.toml"
contains "--print-config: build-std" 'build-std = ["std", "panic_unwind", "panic_abort"]' "$tmp/config.toml"
contains "--print-config: the runner, with --env" "runner = [\"$root/libexec/qnx-mac/cargo-runner\", \"--env\", \"RUST_BACKTRACE=1\", \"--\"]" "$tmp/config.toml"
contains "--print-config: [env]" "CC_aarch64_unknown_qnx = \"$root/bin/qnx-clang\"" "$tmp/config.toml"
check "--print-config: no toolchain needed" "" "$(cat "$tmp/rustup-log" 2>/dev/null)"
contains "--print-config: says how to remap std's sources for the toolchain" \
  '[profile.dev] and [profile.release] rustflags = ["--remap-path-prefix=<sysroot>/lib/rustlib/src/rust=/rustc/<commit-hash>"]' \
  "$tmp/config.toml"
contains "--print-config: says to put a Cargo.toml's own profile rustflags beside it" \
  "configuration's profile instead (qnx-mac cargo leaves its remapping out of such a profile, with a warning)." "$tmp/config.toml"
# It sets no profile rustflags itself, which would replace a Cargo.toml's in the plain cargo it is for.
check "--print-config: no profile rustflags set" "" "$(grep -E '^(rustflags|\[profile)' "$tmp/config.toml")"

# ----------------------------------------------------------------------------- with the real toolchain
rustup="$(command -v rustup || echo "$HOME/.cargo/bin/rustup")"
project="$root/tests/rust"
toolchain="$(cd "$project" && "$rustup" show active-toolchain 2>/dev/null | sed 's/ .*//')"
has_src() { [[ -d "$("$rustup" run "$1" rustc --print sysroot 2>/dev/null)/lib/rustlib/src/rust/library" ]]; }
if [[ ! -x "$rustup" || -z "$toolchain" ]] || ! has_src "$toolchain"; then
  echo "cargo: SKIP the real builds (needs rustup and a toolchain with rust-src: rustup component add rust-src)"
else
  out="$root/build/tests/cargo"
  # Each run builds anew: cargo doesn't rebuild for another rustc wrapper, so a target directory a
  # compiler cache built before would keep its paths for the checks of the debug information below.
  rm -rf "$out/target" "$out/flags-target" "$out/remap-target"
  mkdir -p "$out"
  readelf="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/llvm-readelf"
  # Without a rustc wrapper (an empty RUSTC_WRAPPER overrides a configuration's build.rustc-wrapper):
  # a compiler cache such as kache rewrites the paths the checks below read.
  rcargo() {  # Runs qnx-mac cargo in the project. Leaves $status, $out/out, $out/err.
    (cd "$project" && RUSTC_WRAPPER="" CARGO_TARGET_DIR="$out/target" "$qnx_mac" cargo "$@") >"$out/out" 2>"$out/err"
    status=$?
  }
  dwarfdump="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin/llvm-dwarfdump"
  # The compile units of a program: "<name> | <comp_dir>" per line.
  compile_units() {
    "$dwarfdump" --debug-info "$1" | perl -ne '
      if (/DW_TAG_compile_unit/) { print "$n | $d\n" if defined $n; ($n, $d) = ("", "") }
      $n = $1 if /DW_AT_name\s+\("(.*)"\)/ && defined $n && $n eq "";
      $d = $1 if /DW_AT_comp_dir\s+\("(.*)"\)/ && defined $d && $d eq "";
      END { print "$n | $d\n" if defined $n }'
  }
  rust_sysroot="$(cd "$project" && "$rustup" run "$toolchain" rustc --print sysroot)"
  rust_commit="$(cd "$project" && "$rustup" run "$toolchain" rustc -vV | sed -n 's/^commit-hash: //p')"

  rcargo --json build --locked
  check "build: cargo's status" 0 "$status"
  sed 's/^/    /' "$out/err" | head -5
  lacks "build: no warning from qnx-mac (no profile rustflags in Cargo.toml)" "qnx-mac: warning:" "$out/err"
  check "build: valid JSON" valid "$(valid_json "$out/out")"
  program="$out/target/aarch64-unknown-qnx/debug/rust-check"
  check "build: the program in artifacts" "$program bin rust-check" \
    "$(json "$out/out" artifacts/0/path) $(json "$out/out" artifacts/0/kind) $(json "$out/out" artifacts/0/name)"
  check "build: an AArch64 QNX program" "AArch64 /usr/lib/ldqnx-64.so.2" \
    "$(json "$out/out" artifacts/0/machine) $(json "$out/out" artifacts/0/interpreter)"
  headers="$("$readelf" -h -l -d "$program" 2>&1)"
  check "build: readelf agrees: AArch64" 1 "$(grep -c 'Machine:.*AArch64' <<< "$headers")"
  check "build: readelf agrees: QNX's dynamic linker" 1 "$(grep -c 'interpreter: /usr/lib/ldqnx-64.so.2' <<< "$headers")"
  check "build: needs only libgcc_s and libc" "libc.so.6 libgcc_s.so.1" \
    "$(sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' <<< "$headers" | LC_ALL=C sort | paste -sd ' ' -)"
  check "build: a position-independent program" 1 "$(grep -c 'Type:.*DYN' <<< "$headers")"
  symbols="$("$readelf" -s "$program" 2>&1)"
  check "build: the cc crate's C code is linked in" 1 "$(grep -c ' qnx_mac_channel_works$' <<< "$symbols")"
  check "build: the C code calls QNX's ChannelCreate" 1 "$(grep -c ' ChannelCreate' <<< "$symbols" | sed 's/^[1-9][0-9]*$/1/')"
  # std's sources at /rustc/<commit>/library, as in the std rustc ships for other targets (QNX's GDB
  # names no thread of a Rust 1.100 program without it), and the program's own where they are.
  units="$(compile_units "$program")"
  check "build: std's sources at /rustc/<the toolchain's commit>" yes \
    "$(grep -q "^/rustc/$rust_commit/library/std/src/lib.rs/@/" <<< "$units" && echo yes || echo no)"
  check "build: no compile unit at rust-src's own path" "" "$(grep -F "$rust_sysroot/lib/rustlib/src" <<< "$units" || true)"
  check "build: the program's sources where they are" yes \
    "$(grep -q "^src/main.rs/@/.* | $project\$" <<< "$units" && echo yes || echo no)"
  # The build script's output: what the cc crate found and ran, in the file cargo's messages lead to
  # (the build is fresh by now, and cargo repeats the message).
  rcargo build --locked --message-format=json
  check "build --message-format=json: cargo's status" 0 "$status"
  : > "$out/cc-output"
  if cc_output="$(build_script_output "$out/out" qnx-mac-rust-check 2> "$out/cc-output-error")"; then
    cp "$cc_output" "$out/cc-output"
    check "build: the build script's output was found" found found
  else
    check "build: the build script's output was found" found "$(cat "$out/cc-output-error")"
  fi
  contains "build: the cc crate compiled with qnx-clang" "CC_aarch64_unknown_qnx = Some($root/bin/qnx-clang)" "$out/cc-output"
  lacks "build: the cc crate didn't need CRATE_CC_NO_DEFAULTS" "CRATE_CC_NO_DEFAULTS = Some" "$out/cc-output"

  # The user's rustflags stay, wherever they come from (cargo takes one source: CARGO_ENCODED_RUSTFLAGS,
  # RUSTFLAGS, the configuration's [target.<triple>] or [build] rustflags), with qnx-mac's remapping
  # of std's sources beside them: a --cfg of the user's in their crate's and std's command lines.
  # Usage: user_rustflags <name> <project directory> <cfg> [variable=value...] [-- <cargo command and
  # arguments>, check by default]
  user_rustflags() {
    local name="$1" dir="$2" cfg="$3" own std vars=() command=(check)
    shift 3
    while [[ $# -gt 0 && "$1" != -- ]]; do vars+=("$1"); shift; done
    [[ $# -eq 0 ]] || { shift; command=("$@"); }
    (cd "$dir" && env RUSTC_WRAPPER="" CARGO_TARGET_DIR="$out/flags-target" ${vars[@]+"${vars[@]}"} "$qnx_mac" cargo "${command[@]}" -v --locked) \
      >"$out/flags.log" 2>&1
    check "$name: cargo check's status" 0 "$?"
    own="$(grep -F -- '--crate-name qnx_mac_rust_check ' "$out/flags.log" | grep -F -- '--target aarch64-unknown-qnx' | head -1)"
    std="$(grep -F -- '--crate-name std ' "$out/flags.log" | grep -F -- '--target aarch64-unknown-qnx' | head -1)"
    check "$name: the user's flag, in their crate and std" "yes yes" \
      "$([[ "$own" == *"--cfg $cfg"* ]] && echo yes || echo no) $([[ "$std" == *"--cfg $cfg"* ]] && echo yes || echo no)"
    check "$name: qnx-mac's remapping of std's sources" yes \
      "$([[ "$std" == *"--remap-path-prefix=$rust_sysroot/lib/rustlib/src/rust=/rustc/$rust_commit"* ]] && echo yes || echo no)"
  }
  user_rustflags "user rustflags, RUSTFLAGS" "$project" qnx_mac_user_env RUSTFLAGS="--cfg qnx_mac_user_env"
  user_rustflags "user rustflags, CARGO_ENCODED_RUSTFLAGS" "$project" qnx_mac_user_encoded \
    CARGO_ENCODED_RUSTFLAGS="--cfg"$'\x1f'"qnx_mac_user_encoded"
  # A user's --config after the command adds to qnx-mac's (cargo would otherwise drop every --config
  # before the command, and build for the Mac): still for QNX, with the user's profile rustflags
  # joined to qnx-mac's remapping, as cargo joins two --config arrays. Also through clippy, a
  # cargo-<name> program, which gets no --config before the command.
  user_rustflags "a user's --config of profile rustflags" "$project" qnx_mac_user_config \
    -- check --config 'profile.dev.rustflags=["--cfg", "qnx_mac_user_config"]'
  if [[ " $("$rustup" component list --installed --toolchain "$toolchain" 2>/dev/null | sed 's/-.*//' | paste -sd ' ' -) " == *" clippy "* ]]; then
    user_rustflags "clippy, a user's --config of profile rustflags" "$project" qnx_mac_user_clippy \
      -- clippy --config='profile.dev.rustflags=["--cfg", "qnx_mac_user_clippy"]'
  else
    echo "skipped: qnx-mac cargo clippy ($toolchain has no clippy: rustup component add clippy)"
  fi
  # A user's --config of another build.target, as cargo reads it (cargo config get): in a file, or
  # with a key in quotes and an escape. Refused before cargo builds anything.
  printf '[build]\ntarget = "x86_64-apple-darwin"\n' > "$out/target.toml"
  for config in "$out/target.toml" '"bui\u006cd".target="x86_64-apple-darwin"'; do
    rcargo check --locked --config "$config"
    check "--config $config: refused" 126 "$status"
    contains "--config $config: says so" "qnx-mac cargo builds for aarch64-unknown-qnx only, not x86_64-apple-darwin (build.target, by your --config $config)" "$out/err"
  done
  # One that cargo refuses (a comment, an array that won't merge with qnx-mac's string) is cargo's to
  # report: qnx-mac leaves it to cargo, which fails before it builds.
  for case in "build.target=\"aarch64-unknown-qnx\" # QNX|includes non-whitespace decoration" \
    "build.target=['aarch64-unknown-qnx']|failed to merge --config argument"; do
    rcargo check --locked --config "${case%%|*}"
    check "--config ${case%%|*}: cargo's error, 101" "101 yes no" \
      "$status $(grep -qF "${case#*|}" "$out/err" && echo yes || echo no) $(grep -q 'qnx-mac cargo builds for' "$out/err" && echo yes || echo no)"
  done
  rm -rf "$out/flags"
  mkdir -p "$out/flags/.cargo"
  cp -R "$project/Cargo.toml" "$project/Cargo.lock" "$project/build.rs" "$project/src" "$project/c" "$out/flags/"
  printf '[build]\nrustflags = ["--cfg", "qnx_mac_user_build"]\n' > "$out/flags/.cargo/config.toml"
  user_rustflags "user rustflags, [build] rustflags" "$out/flags" qnx_mac_user_build
  printf '[target.aarch64-unknown-qnx]\nrustflags = ["--cfg", "qnx_mac_user_target"]\n' > "$out/flags/.cargo/config.toml"
  user_rustflags "user rustflags, [target.aarch64-unknown-qnx] rustflags" "$out/flags" qnx_mac_user_target
  # A user's alias is followed to the command it stands for, which gets qnx-mac's --config after it:
  # one that replaces cargo's built-in b, and one of clippy, to which cargo gives none of a --config
  # before the alias (on main, a build for the Mac).
  cat > "$out/flags/.cargo/config.toml" <<'EOF'
[alias]
b = 'check --config profile.dev.rustflags=["--cfg","qnx_mac_user_b"]'
lint = ["clippy", "--config", 'profile.dev.rustflags=["--cfg", "qnx_mac_user_lint"]']
EOF
  user_rustflags "a user's alias b, with a --config of profile rustflags" "$out/flags" qnx_mac_user_b -- b
  if [[ " $("$rustup" component list --installed --toolchain "$toolchain" 2>/dev/null | sed 's/-.*//' | paste -sd ' ' -) " == *" clippy "* ]]; then
    user_rustflags "a user's alias of clippy, with a --config of profile rustflags" "$out/flags" qnx_mac_user_lint -- lint
  else
    echo "skipped: a user's alias of clippy ($toolchain has no clippy: rustup component add clippy)"
  fi
  # A Cargo.toml's own [profile.dev] or [profile.release] rustflags (cargo-features =
  # ["profile-rustflags"]), which the remapping would replace: they stay, in that profile and those
  # that inherit it, without the remapping, with one warning; the other profile keeps the remapping.
  # Usage: manifest_rustflags <name> <directory> <cfg> <"flag in their crate, in std, remapping, warnings"> [cargo arguments...]
  # (cargo check's, or with manifest_command=<command> that command's)
  manifest_rustflags() {
    local name="$1" dir="$2" cfg="$3" expected="$4" own std
    shift 4
    (cd "$dir" && RUSTC_WRAPPER="" CARGO_TARGET_DIR="$out/manifest-target" "$qnx_mac" cargo "${manifest_command:-check}" -v --locked "$@") \
      >"$out/manifest.log" 2>&1
    check "$name: cargo check's status" 0 "$?"
    own="$(grep -F -- '--crate-name qnx_mac_rust_check ' "$out/manifest.log" | grep -F -- '--target aarch64-unknown-qnx' | head -1)"
    std="$(grep -F -- '--crate-name std ' "$out/manifest.log" | grep -F -- '--target aarch64-unknown-qnx' | head -1)"
    check "$name: the manifest's flag in their crate and std, qnx-mac's remapping, warnings" "$expected" \
      "$([[ "$own" == *"--cfg $cfg"* ]] && echo yes || echo no) $([[ "$std" == *"--cfg $cfg"* ]] && echo yes || echo no) $([[ "$std" == *"--remap-path-prefix=$rust_sysroot/lib/rustlib/src/rust=/rustc/$rust_commit"* ]] && echo yes || echo no) $(grep -c '^qnx-mac: warning: .* sets rustflags in \[profile' "$out/manifest.log")"
  }
  rm -rf "$out/manifest" "$out/manifest-ws" "$out/manifest-target"
  mkdir -p "$out/manifest" "$out/manifest-ws/member"
  cp -R "$project/Cargo.lock" "$project/build.rs" "$project/src" "$project/c" "$out/manifest/"
  { echo 'cargo-features = ["profile-rustflags"]'; cat "$project/Cargo.toml"
    printf '[profile.dev]\nrustflags = ["--cfg", "qnx_mac_manifest_dev"]\n[profile.inheriting]\ninherits = "dev"\n'
  } > "$out/manifest/Cargo.toml"
  manifest_rustflags "manifest [profile.dev] rustflags" "$out/manifest" qnx_mac_manifest_dev "yes yes no 1"
  contains "manifest [profile.dev] rustflags: the warning gives the flag" \
    "(Adding \"--remap-path-prefix=$rust_sysroot/lib/rustlib/src/rust=/rustc/$rust_commit\" to them works too" "$out/manifest.log"
  manifest_rustflags "manifest [profile.dev] rustflags, a profile that inherits dev" "$out/manifest" qnx_mac_manifest_dev \
    "yes yes no 1" --profile inheriting
  manifest_rustflags "manifest [profile.dev] rustflags, --release: the remapping, no warning" "$out/manifest" qnx_mac_manifest_dev \
    "no no yes 0" --release
  # An alias builds as the command it stands for: the same as cargo check. (Each case that builds what
  # an earlier one built starts from an empty target directory: cargo would print no rustc command.)
  rm -rf "$out/manifest-target"
  mkdir -p "$out/manifest/.cargo"
  printf '[alias]\nqnx-mac-check = "check"\n' > "$out/manifest/.cargo/config.toml"
  manifest_command=qnx-mac-check manifest_rustflags "manifest [profile.dev] rustflags, an alias of cargo check" "$out/manifest" \
    qnx_mac_manifest_dev "yes yes no 1"
  rm -rf "$out/manifest/.cargo"
  # With the remapping the warning gives added to them: both, and no warning.
  perl -pi -e "s{\"qnx_mac_manifest_dev\"\\]}{\"qnx_mac_manifest_dev\", \"--remap-path-prefix=$rust_sysroot/lib/rustlib/src/rust=/rustc/$rust_commit\"]}" \
    "$out/manifest/Cargo.toml"
  manifest_rustflags "manifest [profile.dev] rustflags with the remapping" "$out/manifest" qnx_mac_manifest_dev "yes yes yes 0"
  # The warning's advice: the same rustflags moved to the project's .cargo/config.toml, where cargo
  # adds qnx-mac's remapping to them: both, in dev and in test, which inherits it, and no warning.
  { echo 'cargo-features = ["profile-rustflags"]'; cat "$project/Cargo.toml"; } > "$out/manifest/Cargo.toml"
  mkdir -p "$out/manifest/.cargo"
  printf '[profile.dev]\nrustflags = ["--cfg", "qnx_mac_config_dev"]\n' > "$out/manifest/.cargo/config.toml"
  manifest_rustflags "[profile.dev] rustflags in .cargo/config.toml" "$out/manifest" qnx_mac_config_dev "yes yes yes 0"
  rm -rf "$out/manifest-target"
  manifest_rustflags "[profile.dev] rustflags in .cargo/config.toml, --profile test" "$out/manifest" qnx_mac_config_dev \
    "yes yes yes 0" --profile test
  rm -rf "$out/manifest/.cargo"
  # A Cargo.toml's [profile.test] rustflags replace the remapping in test builds: they stay, with a
  # warning; cargo check (dev) keeps the remapping, with none.
  printf '[profile.test]\nrustflags = ["--cfg", "qnx_mac_manifest_test"]\n' >> "$out/manifest/Cargo.toml"
  manifest_rustflags "manifest [profile.test] rustflags, --profile test" "$out/manifest" qnx_mac_manifest_test \
    "yes yes no 1" --profile test
  contains "manifest [profile.test] rustflags: the warning names it" \
    "sets rustflags in [profile.test], which std gets in place of qnx-mac's remapping" "$out/manifest.log"
  manifest_rustflags "manifest [profile.test] rustflags, cargo check: the remapping, no warning" "$out/manifest" \
    qnx_mac_manifest_test "no no yes 0"
  # A workspace whose root sets them, built from its member's folder: the root's profiles are cargo's.
  cp -R "$project/build.rs" "$project/src" "$project/c" "$out/manifest-ws/member/"
  sed '/^\[profile/,$d' "$project/Cargo.toml" > "$out/manifest-ws/member/Cargo.toml"
  cp "$project/Cargo.lock" "$out/manifest-ws/"
  printf 'cargo-features = ["profile-rustflags"]\n[workspace]\nmembers = ["member"]\nresolver = "2"\n[profile.dev]\nrustflags = ["--cfg", "qnx_mac_manifest_ws"]\n' \
    > "$out/manifest-ws/Cargo.toml"
  manifest_rustflags "a workspace root's [profile.dev] rustflags, from the member's folder" "$out/manifest-ws/member" \
    qnx_mac_manifest_ws "yes yes no 1"
  contains "a workspace root's [profile.dev] rustflags: the warning names the root's manifest" \
    "warning: $out/manifest-ws/Cargo.toml sets rustflags in [profile.dev]," "$out/manifest.log"
  rm -rf "$out/manifest-target"

  # A user's own remapping of their crate's sources is theirs, and std's stay at /rustc/<commit>.
  (cd "$project" && RUSTC_WRAPPER="" CARGO_TARGET_DIR="$out/remap-target" RUSTFLAGS="--remap-path-prefix=$project=/proj" \
    "$qnx_mac" cargo build --locked) >"$out/remap.log" 2>&1
  check "a user's --remap-path-prefix: builds" 0 "$?"
  units="$(compile_units "$out/remap-target/aarch64-unknown-qnx/debug/rust-check")"
  check "a user's --remap-path-prefix: their crate's sources where they put them" yes \
    "$(grep -q '^src/main.rs/@/.* | /proj$' <<< "$units" && echo yes || echo no)"
  check "a user's --remap-path-prefix: std's at /rustc/<commit>" yes \
    "$(grep -q "^/rustc/$rust_commit/library/std/src/lib.rs/@/" <<< "$units" && echo yes || echo no)"

  rcargo build --locked --profile abort
  check "panic = \"abort\" builds: cargo's status" 0 "$status"
  check "panic = \"abort\" builds: a QNX program" 1 \
    "$("$readelf" -l "$out/target/aarch64-unknown-qnx/abort/rust-check" 2>&1 | grep -c 'interpreter: /usr/lib/ldqnx-64.so.2')"

  rcargo --json test --locked --no-run
  check "test --no-run: cargo's status" 0 "$status"
  check "test --no-run: valid JSON" valid "$(valid_json "$out/out")"
  check "test --no-run: the test binaries (unit, main's, integration)" "test test test" \
    "$(perl -MJSON::PP -e 'local $/; my $r = JSON::PP->new->decode(<STDIN>); print join " ", map { $_->{kind} } grep { $_->{kind} eq "test" } @{$r->{artifacts}}' < "$out/out")"
  check "test --no-run: nothing ran" 0 "$(json "$out/out" runs)"

  # --print-config, with plain cargo: the same build, with the settings in the project's own
  # .cargo/config.toml, in a copy of the project.
  rm -rf "$out/plain"
  mkdir -p "$out/plain/.cargo"
  cp -R "$project/Cargo.toml" "$project/Cargo.lock" "$project/build.rs" "$project/src" "$project/c" "$project/tests" "$out/plain/"
  "$qnx_mac" cargo --print-config > "$out/plain/.cargo/config.toml"
  bootstrap=()
  [[ "$("$rustup" run "$toolchain" rustc -vV | sed -n 's/^release: //p')" == *-nightly ]] || bootstrap=(RUSTC_BOOTSTRAP=1)
  (cd "$out/plain" && env ${bootstrap[@]+"${bootstrap[@]}"} CARGO_TARGET_DIR="$out/plain/target" "$rustup" run "$toolchain" cargo build --locked) \
    >"$out/plain.log" 2>&1
  check "--print-config with plain cargo: builds" 0 "$?"
  check "--print-config with plain cargo: a QNX program" 1 \
    "$("$readelf" -l "$out/plain/target/aarch64-unknown-qnx/debug/rust-check" 2>&1 | grep -c 'interpreter: /usr/lib/ldqnx-64.so.2')"

  if [[ "$run_on_qnx" == true ]]; then
    # On QNX: cargo run through the runner, with the program's exit status, and qnx-mac run of the
    # program cargo built.
    rcargo run --locked -q
    check "on QNX: hello and threads" "0 hello from Rust on qnx threads: 499500" "$status $(paste -sd ' ' - < "$out/out")"
    rcargo run --locked -q -- c
    check "on QNX: C from the cc crate makes a QNX channel" "0 c: add 5, channel 1" "$status $(cat "$out/out")"
    # A user's --config after the command: still built for QNX and run there through the runner.
    rcargo run --locked -q --config 'env.QNX_MAC_USER_CONFIG="1"' -- c
    check "on QNX: a user's --config, the program built for QNX and run there" "0 c: add 5, channel 1" "$status $(cat "$out/out")"
    # A user's alias of cargo run (CARGO_ALIAS_<NAME>, here one that replaces cargo's rm), which
    # qnx-mac follows to cargo run: built for QNX and run there, with the alias's arguments.
    CARGO_ALIAS_RM="run --locked -q -- c" rcargo rm
    check "on QNX: a user's alias of run, in place of cargo's rm" "0 c: add 5, channel 1" "$status $(cat "$out/out")"
    # Words after the program's first argument are the program's, a --config of build.target too.
    rcargo run --locked -q env --config 'build.target="x86_64-apple-darwin"'
    check "on QNX: a --config after the program's first argument reaches the program" \
      "0 env --config [(unset)] env build.target=\"x86_64-apple-darwin\" [(unset)]" "$status $(paste -sd ' ' - < "$out/out")"
    # In a one-shot run without --json, the program's standard error comes with its output, on QNX's
    # console.
    rcargo run --locked -q -- catch
    check "on QNX: catch_unwind" "0 caught: true" "$status $(grep -x 'caught: true' "$out/out")"
    rcargo run --locked -q -- panic
    check "on QNX: an uncaught panic exits 101" 101 "$status"
    cat "$out/out" "$out/err" > "$out/both"
    contains "on QNX: the panic's message" "panicked on purpose" "$out/both"
    rcargo run --locked -q --profile abort -- panic
    check "on QNX: panic = \"abort\" gives SIGABRT" 134 "$status"
    rcargo --env 'RUST_LOG=two words' --env RUST_BACKTRACE=1 run --locked -q -- env RUST_LOG RUST_BACKTRACE
    check "on QNX: --env reaches the program" "0 env RUST_LOG [two words] env RUST_BACKTRACE [1]" "$status $(paste -sd ' ' - < "$out/out")"
    "$qnx_mac" run --json "$program" c > "$out/run.json" 2>"$out/err"
    check "on QNX: qnx-mac run of the program cargo built" "0 c: add 5, channel 1" "$? $(json "$out/run.json" stdout)"
    # cargo test: unit tests, the binary's, the integration test and the doctest, each run on QNX
    # through the runner (the doctest checks std::env::consts::OS is "qnx").
    rcargo test --locked
    check "on QNX: cargo test passes" 0 "$status"
    check "on QNX: cargo test: three test binaries ran on QNX" 3 "$(grep -c '^qnx-mac: exit status 0' "$out/err")"
    # A one-shot run's console is a terminal, so the harness colours its output there.
    check "on QNX: cargo test: their results" "4 0 2 1" \
      "$(perl -pe 's/\e\[[0-9;?]*[A-Za-z]//g; tr/\x0e\x0f//d' "$out/out" | sed -n 's/^test result: ok\. \([0-9]*\) passed.*/\1/p' | paste -sd ' ' -)"
    contains "on QNX: cargo test: the doctest ran" "test src/lib.rs - add (line" "$out/out"
    rcargo --json --env QNX_MAC_CHECK_FAIL=1 test --locked --no-fail-fast
    check "on QNX: a failing test: cargo's status" 101 "$status"
    check "on QNX: a failing test: valid JSON" valid "$(valid_json "$out/out")"
    check "on QNX: a failing test: the unit tests' counts" "101 3 1 1" \
      "$(json "$out/out" tests/0/exit_code) $(json "$out/out" tests/0/passed) $(json "$out/out" tests/0/failed) $(json "$out/out" tests/0/ignored)"
    check "on QNX: a failing test: the failure's message" 1 "$(json "$out/out" runs/0/stdout | grep -c 'QNX_MAC_CHECK_FAIL is set')"
    check "on QNX: a failing test: the doctest's counts" "qnx_mac_rust_check 1 0" \
      "$(json "$out/out" tests/3/doctests) $(json "$out/out" tests/3/passed) $(json "$out/out" tests/3/failed)"
    check "on QNX: a failing test: four test reports" 4 "$(json "$out/out" tests)"
    # --memcheck: the integration test's leaks on request (tests/rust/tests/integration.rs), found with
    # librcheck in that test binary, and nothing in Rust's own test harness without them.
    rcargo --json --memcheck test --locked --test integration
    check "on QNX: cargo test --memcheck, no leaks asked for: none found" "0 0 0 1" \
      "$status $(json "$out/out" memcheck/error_count) $(json "$out/out" memcheck/leak_count) $(json "$out/out" memcheck/runs)"
    rcargo --json --memcheck --env QNX_MAC_CHECK_LEAK=1 test --locked --test integration
    check "on QNX: cargo test --memcheck, three leaks: found, with their sizes" "0 3 303 100" \
      "$status $(json "$out/out" memcheck/leak_count) $(json "$out/out" memcheck/leaked_bytes) $(json "$out/out" runs/0/memcheck/leaks/0/bytes)"
    rcargo --json --memcheck --memcheck-status 7 --env QNX_MAC_CHECK_LEAK=1 test --locked --test integration
    check "on QNX: cargo test --memcheck-status 7 with leaks: the test binary fails, and cargo with its status" "7 7" \
      "$status $(json "$out/out" runs/0/exit_code)"
    # --memcheck-stacks: each leak's stack reaches the test's own line, under Rust's allocator's frames
    # (librcheck's 20 frames, not its default 5).
    rcargo --json --memcheck --memcheck-stacks --env QNX_MAC_CHECK_LEAK=1 test --locked --test integration
    leak_line="$(grep -n 'std::mem::forget' "$root/tests/rust/tests/integration.rs" | cut -d: -f1)"
    check "on QNX: cargo test --memcheck --memcheck-stacks: the leak's stack reaches integration.rs" "0 integration.rs:$leak_line" \
      "$status $(perl -MJSON::PP -e 'local $/; my $r = decode_json(<STDIN>); my ($f) = grep { ($_->{file} // "") =~ m{(?:\A|/)integration\.rs\z} } @{ $r->{runs}[0]{memcheck}{leaks}[0]{stack} };
        print $f ? "integration.rs:$f->{line}" : "none"' < "$out/out")"
    # --memcheck=leaks: the same leaks, with librcheck's checks of calls off.
    rcargo --json --memcheck=leaks --env QNX_MAC_CHECK_LEAK=1 test --locked --test integration
    check "on QNX: cargo test --memcheck=leaks: the three leaks" "0 3 303 leaks" \
      "$status $(json "$out/out" memcheck/leak_count) $(json "$out/out" memcheck/leaked_bytes) $(json "$out/out" runs/0/memcheck/mode)"
  fi

  # --coverage, with the real toolchain: tests/coverage/rust's test binaries instrumented, std not,
  # linked with compiler-rt's profile runtime for QNX, built in a home of this test's own from
  # QNX_MAC_COVERAGE_SOURCES (skipped without it, so that nothing is fetched); on QNX, cargo test's
  # profiles merged give every marked line's count. Skipped for a toolchain whose LLVM isn't
  # Homebrew's major version, which --coverage refuses (above).
  cov_project="$root/tests/coverage/rust"
  cov_runtime=""
  brew_major="${FAKE_BREW_LLVM%%.*}"
  rust_llvm="$("$rustup" run "$toolchain" rustc -vV | sed -n 's/^LLVM version: //p')"
  if [[ -z "${QNX_MAC_COVERAGE_SOURCES:-}" ]]; then
    echo "skipped: cargo --coverage with the real toolchain (QNX_MAC_COVERAGE_SOURCES isn't set)"
  elif [[ "${rust_llvm%%.*}" != "$brew_major" ]]; then
    echo "skipped: cargo --coverage with the real toolchain ($toolchain has LLVM $rust_llvm, Homebrew $FAKE_BREW_LLVM)"
  else
    # The runtime, built in a home of this test's own (never the person's) from the person's target
    # files; without it, the checks below don't run, so that nothing builds one in the person's home.
    cov_sysroot="${QNX_MAC_SYSROOT:-${QNX_MAC_HOME:-$HOME/.qnx-mac}/qnx800}"
    cov_runtime="$(QNX_MAC_SYSROOT="$cov_sysroot" QNX_MAC_HOME="$out/coverage-home" "$root/libexec/qnx-mac/coverage-runtime" --quiet)"
    check "coverage: the runtime for the cargo checks" "0 yes" "$? $([[ -f "$cov_runtime" ]] && echo yes)"
  fi
  if [[ -n "${QNX_MAC_COVERAGE_SOURCES:-}" && "${rust_llvm%%.*}" == "$brew_major" && -f "${cov_runtime:-}" ]]; then
    ccargo() {  # Runs qnx-mac cargo --coverage in tests/coverage/rust (or $cov_here). Leaves $status, $out/out, $out/err.
      (cd "${cov_here:-$cov_project}" && QNX_MAC_COVERAGE_RUNTIME="$cov_runtime" CARGO_TARGET_DIR="${cov_target:-$out/coverage-target}" \
        "$qnx_mac" cargo "$@") >"$out/out" 2>"$out/err"
      status=$?
    }
    ccargo --json --coverage="$out/coverage-build" test --locked --no-run
    check "--coverage test --no-run: builds" "0 2" "$status $(perl -MJSON::PP -e 'local $/; print scalar grep { $_->{kind} eq "test" } @{ JSON::PP->new->decode(<STDIN>)->{artifacts} }' < "$out/out")"
    tests_built="$(perl -MJSON::PP -e 'local $/; print join "\n", map { $_->{path} } grep { $_->{kind} eq "test" } @{ JSON::PP->new->decode(<STDIN>)->{artifacts} }' < "$out/out")"
    llvm_bin="${QNX_MAC_LLVM:-/opt/homebrew/opt/llvm}/bin"
    printf 'unused\n0\n1\n0\n' > "$out/empty.proftext"
    "$llvm_bin/llvm-profdata" merge -o "$out/empty.profdata" "$out/empty.proftext"
    while IFS= read -r binary; do
      sources="$("$llvm_bin/llvm-cov" export -summary-only "$binary" -instr-profile="$out/empty.profdata" 2>/dev/null |
        perl -MJSON::PP -e 'local $/; print join " ", sort map { $_->{filename} =~ s{.*/tests/coverage/rust/}{}r } @{ decode_json(<STDIN>)->{data}[0]{files} }')"
      check "--coverage: $(basename "$binary"): the crate's own sources, not std's, with the runtime" "yes 1" \
        "$([[ "$sources" == "src/lib.rs" || "$sources" == "src/lib.rs tests/threads.rs" ]] && echo yes || echo "$sources") $("$llvm_bin/llvm-nm" "$binary" | grep -c ' [Tt] __llvm_profile_write_file$')"
    done <<< "$tests_built"
    # What run --coverage reads from a test binary before the run (Coverage.pm's module_info), in
    # seconds: a Rust test binary is large (tens of MB with its debug information).
    planned="$(LLVM="$llvm_bin/.." perl -I"$root/libexec/qnx-mac" -MCoverage -e '$SIG{ALRM} = sub { print "too slow"; exit 1 }; alarm 30;
      my $i = Coverage::module_info($ARGV[0], $ENV{LLVM}); print join(" ", map { $i->{$_} // "undef" } qw(instrumented mapping runtime continuous))' \
      "$(head -1 <<< "$tests_built")")"
    check "--coverage: a test binary's coverage read within 30 seconds, for run --coverage" "1 1 1 0" "$planned"
    if [[ "$run_on_qnx" == true ]]; then
      rm -rf "$out/coverage-run"
      ccargo --json --coverage="$out/coverage-run" test --locked
      check "on QNX: cargo test --coverage: both test binaries' profiles, complete, a summary" "0 2 2 true yes" \
        "$status $(json "$out/out" coverage/runs) $(json "$out/out" coverage/profiles) $(json "$out/out" coverage/complete) $([[ "$(json "$out/out" coverage/summary/lines/count)" =~ ^[1-9][0-9]*$ ]] && echo yes)"
      "$qnx_mac" coverage report "$out/coverage-run" --format lcov > "$out/coverage.lcov" 2>"$out/coverage.err"
      perl "$root/tests/coverage/check-counts.pl" "$out/coverage.lcov" "$cov_project/src/lib.rs" > "$out/coverage.counts"
      check "on QNX: cargo test --coverage: every marked line's count, both binaries merged" "0 even=520 odd-three=175 other=345 unused=0" \
        "$? $(awk '{ printf "%s=%s ", $2, $8 }' "$out/coverage.counts" | sed 's/ $//')"
      # An edit of the library, then cargo test --lib: the unit tests' binary is rebuilt and run, and
      # the integration test's isn't rebuilt, so it is older than src/lib.rs. Its counts, of the
      # library before the edit, are left out and said; the unit tests' are reported alone. The edit
      # is a comment at the end, which leaves the unit tests' build ID as it was: their two runs add
      # up (1000 even numbers), and the integration test's 20 would make it 1020.
      cov_here="$out/coverage-edited"
      cov_target="$out/coverage-edited-target"
      rm -rf "${cov_here:?}" "$out/coverage-edit"
      cp -R "$cov_project" "$cov_here"
      ccargo --json --coverage="$out/coverage-edit" test --locked
      check "on QNX: cargo test --coverage in a copy: both test binaries' profiles" "0 2" "$status $(json "$out/out" coverage/profiles)"
      threads_binary="$(perl -MJSON::PP -e 'local $/; print map { "$_->{path}\n" } grep { $_->{kind} eq "test" && $_->{name} eq "threads" } @{ JSON::PP->new->decode(<STDIN>)->{artifacts} }' < "$out/out")"
      printf '\n// An edit, after which the integration test is older than this file.\n' >> "$cov_here/src/lib.rs"
      ccargo --json --coverage="$out/coverage-edit" test --locked --lib
      check "on QNX: an edit, then cargo test --coverage --lib: the integration test is older than src/lib.rs, left out, said once" "0 1 yes" \
        "$status $(json "$out/out" coverage/runs) $(perl -MJSON::PP -e 'local $/; my $w = JSON::PP->new->decode(<STDIN>)->{coverage}{warning} // "null";
          my @said = $w =~ /\Q$ARGV[0]\E is older than its source \S*src\/lib\.rs: build it and run it again \(or qnx-mac coverage clean\); its 1 profile was left out/g;
          print @said == 1 ? "yes" : $w' "$threads_binary" < "$out/out")"
      "$qnx_mac" coverage report "$out/coverage-edit" --format lcov > "$out/coverage-edit.lcov" 2>/dev/null
      check "on QNX: an edit, then cargo test --coverage --lib: the unit tests' counts alone, of both runs" "0 even=1000 odd-three=334 other=666 unused=0" \
        "$(perl "$root/tests/coverage/check-counts.pl" "$out/coverage-edit.lcov" --expect even=1000 --expect odd-three=334 --expect other=666 "$cov_here/src/lib.rs" > "$out/coverage-edit.counts"; echo $?) $(awk '{ printf "%s=%s ", $2, $8 }' "$out/coverage-edit.counts" | sed 's/ $//')"
      unset cov_here cov_target
    fi
  fi

  # A nightly with rust-src, if there is one: no RUSTC_BOOTSTRAP.
  nightly="${QNX_MAC_TEST_NIGHTLY:-$("$rustup" toolchain list | sed -n 's/^\(nightly-[0-9-]*\)-.*/\1/p' | while read -r t; do has_src "$t" && echo "$t"; done | tail -1)}"
  if [[ -n "$nightly" ]]; then
    QNX_MAC_RUST_TOOLCHAIN="$nightly" rcargo --json build --locked
    check "a nightly ($nightly): builds" 0 "$status"
    check "a nightly: no RUSTC_BOOTSTRAP" "false $nightly" "$(json "$out/out" bootstrap) $(json "$out/out" toolchain)"
    check "a nightly: nothing said about it" "" "$(grep RUSTC_BOOTSTRAP "$out/err")"
  else
    echo "skipped: a nightly toolchain (none with rust-src)"
  fi
  # A toolchain without rust-src, if there is one: the rustup command that adds it.
  no_src="$("$rustup" toolchain list | sed 's/ .*//' | while read -r t; do has_src "$t" || echo "$t"; done | head -1)"
  if [[ -n "$no_src" ]]; then
    QNX_MAC_RUST_TOOLCHAIN="$no_src" rcargo build
    check "a toolchain without rust-src ($no_src): 126" 126 "$status"
    contains "a toolchain without rust-src: the command to add it" "rustup component add rust-src --toolchain $no_src" "$out/err"
  else
    echo "skipped: a toolchain without rust-src (none installed)"
  fi
fi

check "the person's core store is unchanged" "$user_cores_before" "$(ls -A "$user_cores" 2>/dev/null)"
if [[ $failures -gt 0 ]]; then
  echo "cargo: $failures FAILED"
  exit 1
fi
echo "cargo: PASS ($passed checks)"
