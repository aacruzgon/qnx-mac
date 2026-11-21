# Code coverage for qnx-mac run --coverage, in both back ends (watch-console.pl for a one-shot boot,
# vm-run.pl for the persistent VM), and for qnx-mac coverage (coverage.pl).
#
# A program built with Clang's source-based coverage (qnx-clang -fprofile-instr-generate
# -fcoverage-mapping, which links compiler-rt's profile runtime) writes a raw profile at exit, or, in
# continuous mode (-fprofile-continuous, and %c in LLVM_PROFILE_FILE), keeps its counters in that
# file all along, so that a crash or a kill keeps them. Each module (the program, each shared
# library) writes its own. run --coverage sets LLVM_PROFILE_FILE for the program to a directory of
# the run's own on QNX (%m: one file per module, the processes of each merged into it under the
# runtime's fcntl() lock), and after the program, however it ended, the run's script or the helper
# sends every file back (collect_script), gzipped and in base64, between markers that Receiver reads,
# and removes the directory. On the Mac, finish() writes them into the coverage directory
# (./qnx-coverage by default), copies the binaries that hold the coverage mapping into its binaries/
# directory, one directory per build ID (binaries/<build ID>/<name>), records which build each
# program (its file's real path) had (.qnx-coverage-builds), merges the profiles of each program's
# latest build into coverage.profdata (the runs of a build accumulate; an earlier build's profiles,
# and those of a program whose file changed since it ran, are kept, left out and said, so that old
# and new counts never add up) and summarises them with Homebrew's llvm-cov.
# Each raw profile names its module's build ID. Profiles hold counts, build IDs and function names:
# they are the user's data, kept in their directory, never in qnx-mac's.
package Coverage;
use strict;
use warnings;
use File::Basename ();
use File::Copy ();
use File::Path ();
use File::Spec ();
use Cwd ();
use Digest::SHA ();
use Fcntl ();
use JSON::PP ();
use POSIX ();
use Time::HiRes ();
use MIME::Base64 ();
use IO::Uncompress::Gunzip ();
use RunResult qw(json_string);

# The run's settings, from qnx-mac run (bin/qnx-mac's coverage_setup, through plan()):
#   QNX_MAC_COVERAGE_DIR         the coverage directory on the Mac (absolute); empty: no --coverage
#   QNX_MAC_COVERAGE_QNX_DIR     the run's directory on QNX, where the profiles are written
#   QNX_MAC_COVERAGE_CONTINUOUS  1 for --coverage-continuous
#   QNX_MAC_COVERAGE_PROGRAM     the program's name, for the profiles' names
#   QNX_MAC_COVERAGE_BINARIES    the binaries on the Mac with a coverage mapping, one per line (absolute)
#   QNX_MAC_COVERAGE_UNMAPPED    the binaries with counters but no coverage mapping, one per line
#   QNX_MAC_COVERAGE_COLLECT     0 when nothing is collected (a program not built with coverage)
#   QNX_MAC_COVERAGE_ERROR       why there will be no profile, known before the run
#   QNX_MAC_COVERAGE_WARNING     what to say about the run, known before it
#   QNX_MAC_COVERAGE_MAX         the most gzipped bytes the profiles may take to come back
#   QNX_MAC_COVERAGE_SUMMARY_WARNING  0: the run's warning leaves out what the directory's summary
#                                says (cargo-runner's for cargo --json, whose summary says it once)
#   QNX_MAC_LLVM                 Homebrew's LLVM (llvm-profdata, llvm-cov, llvm-readelf, llvm-nm)
#   QNX_MAC_SYSROOT              the target files, whose sources the summary leaves out
sub settings {
    my $max = $ENV{QNX_MAC_COVERAGE_MAX} // '';
    return {
        dir => $ENV{QNX_MAC_COVERAGE_DIR} // '',
        qnx_dir => $ENV{QNX_MAC_COVERAGE_QNX_DIR} // '',
        continuous => ($ENV{QNX_MAC_COVERAGE_CONTINUOUS} // '') eq '1',
        program => $ENV{QNX_MAC_COVERAGE_PROGRAM} // 'program',
        binaries => [grep { $_ ne '' } split /\n/, $ENV{QNX_MAC_COVERAGE_BINARIES} // ''],
        unmapped => [grep { $_ ne '' } split /\n/, $ENV{QNX_MAC_COVERAGE_UNMAPPED} // ''],
        collect => ($ENV{QNX_MAC_COVERAGE_COLLECT} // '1') ne '0',
        error => ($ENV{QNX_MAC_COVERAGE_ERROR} // '') eq '' ? undef : $ENV{QNX_MAC_COVERAGE_ERROR},
        warning => ($ENV{QNX_MAC_COVERAGE_WARNING} // '') eq '' ? undef : $ENV{QNX_MAC_COVERAGE_WARNING},
        max => $max =~ /\A[1-9][0-9]{0,11}\z/ ? $max : 16777216,
        llvm => $ENV{QNX_MAC_LLVM} || '/opt/homebrew/opt/llvm',
        sysroot => $ENV{QNX_MAC_SYSROOT} // '',
        summary_warning => ($ENV{QNX_MAC_COVERAGE_SUMMARY_WARNING} // '') ne '0',
    };
}
sub enabled { return settings()->{dir} ne '' }
sub collecting { my $s = settings(); return $s->{dir} ne '' && $s->{collect} && $s->{qnx_dir} ne '' }

# ------------------------------------------------------------------------------------------ before

# A raw profile starts with this magic number (INSTR_PROF_RAW_MAGIC_64, little-endian).
my $raw_magic = "\x81\x72\x66\x6f\x72\x70\x6c\xff";

# Runs a tool and returns its standard output, or undef if it couldn't run or failed.
sub tool_output {
    my (@argv) = @_;
    my $pid = open(my $out, '-|') // return undef;
    if (!$pid) {
        open(STDERR, '>', '/dev/null');
        exec { $argv[0] } @argv or exit 127;
    }
    my $text = do { local $/; <$out> } // '';
    close $out;
    return $? == 0 ? $text : undef;
}

# Runs a tool and returns (status, its standard output and error together).
sub tool_said {
    my (@argv) = @_;
    my $pid = open(my $out, '-|') // return (-1, "can't run $argv[0]: $!");
    if (!$pid) {
        open(STDERR, '>&', \*STDOUT);
        exec { $argv[0] } @argv or exit 127;
    }
    my $text = do { local $/; <$out> } // '';
    close $out;
    return ($?, $text);
}

# The raw profile format that Homebrew's LLVM reads (INSTR_PROF_RAW_VERSION in its InstrProfData.inc),
# or undef when it doesn't say.
my %raw_version_of;
sub raw_version_expected {
    my ($llvm) = @_;
    return $raw_version_of{$llvm} if exists $raw_version_of{$llvm};
    my $version;
    if (open(my $f, '<', "$llvm/include/llvm/ProfileData/InstrProfData.inc")) {
        while (<$f>) {
            if (/\A#define INSTR_PROF_RAW_VERSION (\d+)\s*\z/) { $version = $1; last }
        }
        close $f;
    }
    return $raw_version_of{$llvm} = $version;
}

# What is wrong with a raw profile's header (its first 16 bytes or more) for Homebrew's LLVM: undef
# when nothing is, else [why, detail], why being 'not-a-profile', 'other-llvm' (another version of
# the raw format: a runtime of another LLVM wrote it) or 'damaged'. The version is the low 32 bits of
# the header's second word; the high ones are flags.
sub header_problem {
    my ($head, $llvm) = @_;
    return ['not-a-profile', 'it has no raw profile magic number'] if substr($head, 0, 8) ne $raw_magic;
    return ['damaged', 'its header is cut short'] if length $head < 16;
    my $version = unpack('V', substr($head, 8, 4));
    my $expected = raw_version_expected($llvm) // return undef;
    return undef if $version == $expected;
    return ['other-llvm', "raw profile format version $version; Homebrew's LLVM reads version $expected"] if $version >= 1 && $version <= 1000;
    return ['damaged', "its header says raw profile format version $version"];
}

# What a coverage directory's profile is: { ids => [build IDs] } when llvm-profdata reads it, else
# { why => 'other-llvm' | 'damaged' | 'not-a-profile', detail => what is wrong }.
sub profile_info {
    my ($path, $llvm) = @_;
    open(my $f, '<:raw', $path) or return { why => 'damaged', detail => "it can't be read: $!" };
    my $head = '';
    read($f, $head, 16);
    close $f;
    if (my $problem = header_problem($head, $llvm)) {
        return { why => $problem->[0], detail => $problem->[1] };
    }
    my ($status, $said) = tool_said("$llvm/bin/llvm-profdata", 'show', '--binary-ids', $path);
    if ($status != 0) {
        $said =~ s/\s+\z//;
        my ($last) = $said =~ /([^\n]+)\z/;
        $last //= 'llvm-profdata can\'t read it';
        $last =~ s/\A(?:error|warning): //;
        $last =~ s/\A\Q$path\E: //;
        return { why => 'damaged', detail => $last };
    }
    my @ids;
    @ids = $1 =~ /^([0-9a-f]+)$/mg if $said =~ /^Binary IDs:[ \t]*\n((?:[0-9a-f]+\n?)*)/m;
    return { ids => \@ids };
}

# profile_info for each of a directory's profiles, kept in <dir>/.qnx-coverage-profiles for the next
# time (by name, inode, size and time), since a directory may hold many: { <path> => info }.
our $profiles_cache = '.qnx-coverage-profiles';
sub profile_infos {
    my ($dir, $llvm, @profiles) = @_;
    my (%cached, %info, @lines);
    if (open(my $c, '<', "$dir/$profiles_cache")) {
        while (my $line = <$c>) {
            chomp $line;
            my ($name, $stamp, $kind, $rest) = split /\t/, $line, 4;
            $cached{$name} = [$stamp, $kind, $rest // ''] if defined $kind;
        }
        close $c;
    }
    my $changed = 0;
    for my $path (@profiles) {
        my $name = File::Basename::basename($path);
        my @st = stat $path;
        my $stamp = @st ? join(':', @st[1, 7, 9]) : '';
        my $c = $cached{$name};
        my $i;
        if ($c && $c->[0] eq $stamp) {
            $i = $c->[1] eq 'ok' ? { ids => [grep { $_ ne '' } split /,/, $c->[2]] } : { why => $c->[1], detail => $c->[2] };
        } else {
            $i = profile_info($path, $llvm);
            $changed = 1;
        }
        $info{$path} = $i;
        my $detail = $i->{why} ? ($i->{detail} // '') : join(',', @{ $i->{ids} });
        $detail =~ s/[\t\n\r]+/ /g;
        push @lines, join("\t", $name, $stamp, $i->{why} // 'ok', $detail) . "\n";
    }
    if ($changed || keys %cached != @lines) {
        my $tmp = "$dir/$profiles_cache.$$";
        if (open(my $c, '>', $tmp)) {
            print $c @lines;
            close $c ? rename($tmp, "$dir/$profiles_cache") : unlink $tmp;
        }
    }
    return \%info;
}

# What a binary on the Mac holds of coverage: counters (instrumented, -fprofile-instr-generate), the
# coverage mapping llvm-cov reads (-fcoverage-mapping), the profile runtime (qnx-clang links it with
# -fprofile-instr-generate; unknown in a binary without a symbol table) and whether it was built for
# continuous mode (-fprofile-continuous: its default profile name starts with %c, and without it
# the runtime refuses %c in LLVM_PROFILE_FILE and writes nothing at all). Returns undef for a file
# that isn't ELF.
sub module_info {
    my ($path, $llvm) = @_;
    my $sections = tool_output("$llvm/bin/llvm-readelf", '-S', '-W', $path) // return undef;
    # Each section's name, address, file offset and size, from lines such as
    # "  [17] __llvm_prf_cnts PROGBITS 0000000000013000 012000 000128 00  WA  0   0  8".
    my %section;
    for my $line (split /\n/, $sections) {
        my ($name, $address, $offset, $size) = $line =~ /\]\s+(\S+)\s+\S+\s+([0-9a-f]+)\s+([0-9a-f]+)\s+([0-9a-f]+)\s/ or next;
        $section{$name} = [hex $address, hex $offset, hex $size];
    }
    my %info = (
        path => $path,
        instrumented => exists $section{__llvm_prf_cnts} ? 1 : 0,
        mapping => exists $section{__llvm_covfun} ? 1 : 0,
        runtime => undef,
        continuous => 0,
    );
    return \%info unless $info{instrumented};
    # The symbols, a line at a time: a Rust test binary has hundreds of thousands.
    my $symbols = tool_output("$llvm/bin/llvm-nm", '-S', $path) // '';
    my ($any, $filename);
    for my $line (split /\n/, $symbols) {
        $any = 1;
        my $at = index($line, ' __llvm_profile_');
        next if $at < 0;
        my ($address, $size, $type, $name) = split ' ', $line;
        next unless defined $name;
        $info{runtime} = 1 if $name eq '__llvm_profile_write_file' && $type =~ /\A[Tt]\z/;
        $filename = [hex $address, hex $size] if $name eq '__llvm_profile_filename' && $type =~ /\A[RrDd]\z/;
    }
    $info{runtime} //= 0 if $any;
    # The default profile name's first two bytes, read from the file at the symbol's offset.
    if ($filename) {
        my ($address) = @$filename;
        for my $s (values %section) {
            my ($start, $offset, $size) = @$s;
            # Sections that aren't loaded (debug information) have the address 0.
            next unless $start > 0 && $address >= $start && $address + 2 <= $start + $size;
            if (open(my $f, '<:raw', $path)) {
                my $bytes = '';
                $info{continuous} = 1 if seek($f, $offset + $address - $start, 0) && read($f, $bytes, 2) == 2 && $bytes eq '%c';
                close $f;
            }
            last;
        }
    }
    return \%info;
}

# Why the person's LLVM_PROFILE_FILE (<name>, a file name alone: one with a directory is plan's to
# say) can't come back, or undef. collect_script sends only names of letters, digits and ._%+-, not
# starting with a dot (its glob doesn't see those), and a name is at most 255 bytes once the runtime
# has filled in its patterns: %m (a signature of up to 20 digits and _<n>), %p (a process id), %h
# (the host name), %b (the binary's build ID); %t would put the file in $TMPDIR.
sub profile_name_problem {
    my ($name) = @_;
    return undef if $name eq '' || $name =~ m{/};
    my $rule = 'the profiles come back only with names of letters, digits and . _ % + -, not starting with a dot, '
        . 'of at most 255 bytes once the runtime has filled in %m and %p (such as %m-%p.profraw)';
    return "--env LLVM_PROFILE_FILE=$name: $rule" if $name =~ /[^A-Za-z0-9._%+-]/ || $name =~ /\A\./;
    return "--env LLVM_PROFILE_FILE=$name: %t puts the profiles in \$TMPDIR, from where they don't come back; $rule" if $name =~ /%t/;
    (my $grown = $name) =~ s/%(?:\d*m|p|h|b)/my $p = $&; $p =~ m{m\z} ? 'x' x 24 : $p eq '%p' ? 'x' x 10 : $p eq '%h' ? 'x' x 64 : 'x' x 40/ge;
    $grown =~ s/%c//g;
    return "--env LLVM_PROFILE_FILE=$name: it can be " . length($grown) . " bytes once filled in; $rule" if length $grown > 255;
    return undef;
}

# The real path of a program's file (links resolved, the file's own too), which says which program a
# build is of: one binary run through a link and by its own path is one program.
sub program_path {
    my ($path) = @_;
    return Cwd::realpath($path) // File::Spec->rel2abs($path);
}

# Plans a run's coverage, for bin/qnx-mac's coverage_setup: which binaries hold a coverage mapping,
# what LLVM_PROFILE_FILE the program gets, and what the run's helper reads. Prints NUL-separated
# NAME=value lines: PROFILE_FILE (empty: none is set), WARNING (said before the run), and the
# QNX_MAC_COVERAGE_ settings above. A user's LLVM_PROFILE_FILE (<user's>, empty if none) wins: a
# file name alone goes in the run's directory, which still comes back; one with a directory is
# where the profiles go, and none comes back from there.
# Usage: plan(<dir>, <qnx dir>, <continuous 0|1>, <max>, <user's LLVM_PROFILE_FILE>, <program>, <file>...)
sub plan {
    my ($dir, $qnx_dir, $continuous, $max, $user, @paths) = @_;
    my $llvm = $ENV{QNX_MAC_LLVM} || '/opt/homebrew/opt/llvm';
    my $program = File::Basename::basename($paths[0]);
    my (@binaries, @unmapped, @instrumented, @no_runtime, @no_mapping, @not_continuous);
    for my $path (@paths) {
        my $info = module_info($path, $llvm) or next;
        next unless $info->{instrumented};
        my $name = File::Basename::basename($path);
        push @instrumented, $name;
        my $absolute = program_path($path);
        if ($info->{mapping}) { push @binaries, $absolute } else { push @no_mapping, $name; push @unmapped, $absolute }
        push @no_runtime, $name if defined $info->{runtime} && !$info->{runtime};
        push @not_continuous, $name unless $info->{continuous};
    }
    my ($error, @warnings);
    my $collect = 1;
    my $build = 'build with -fprofile-instr-generate -fcoverage-mapping (compile and link)';
    if (!@instrumented) {
        $error = "$program " . (@paths > 1 ? 'and its --file files aren\'t' : 'isn\'t') . " built with coverage: $build";
        $collect = 0;
    } elsif (@no_runtime == @instrumented) {
        $error = join(', ', @no_runtime) . (@no_runtime > 1 ? ' were' : ' was')
            . " linked without the profile runtime, so no profile is written: link with -fprofile-instr-generate too (qnx-clang then adds the runtime)";
        $collect = 0;
    } else {
        push @warnings, join(', ', @no_runtime) . " linked without the profile runtime, so " . (@no_runtime > 1 ? 'they write' : 'it writes')
            . " no profile: link with -fprofile-instr-generate too" if @no_runtime;
        push @warnings, join(', ', @no_mapping) . " built without -fcoverage-mapping: llvm-cov can't report on "
            . (@no_mapping > 1 ? 'them' : 'it') if @no_mapping;
    }
    if (!@binaries && !defined $error) {
        $error = "$program has counters but no coverage mapping, which the report needs: $build";
    }
    my $file = $continuous ? '%c%m.profraw' : '%m.profraw';
    if ($collect && $continuous && @not_continuous) {
        if (grep { $_ eq $program } @not_continuous) {
            push @warnings, "$program wasn't built with -fprofile-continuous, without which QNX's profile runtime refuses continuous mode and writes nothing: "
                . 'it runs in plain mode instead, and a crash or a timeout loses its counts; build with -fprofile-continuous for --coverage-continuous';
            $continuous = 0;
            $file = '%m.profraw';
        } else {
            push @warnings, join(', ', @not_continuous) . (@not_continuous > 1 ? " weren't" : " wasn't")
                . ' built with -fprofile-continuous, so ' . (@not_continuous > 1 ? 'they write' : 'it writes') . ' no profile in continuous mode';
        }
    }
    my $profile = '';
    if ($collect) {
        if ($user ne '' && $user =~ m{/}) {
            $error = "--env LLVM_PROFILE_FILE=$user puts the profiles there instead, and qnx-mac brings back only those in its own directory: "
                . 'give a file name alone (such as %m-%p.profraw) to choose their names';
            $collect = 0;
        } elsif ($user ne '') {
            $profile = "$qnx_dir/$user";
            $continuous = 1 if $user =~ /%c/;
        } else {
            $profile = "$qnx_dir/$file";
        }
    }
    my %out = (
        PROFILE_FILE => $profile,
        WARNING => join('; ', @warnings),
        QNX_MAC_COVERAGE_DIR => $dir,
        QNX_MAC_COVERAGE_QNX_DIR => $qnx_dir,
        QNX_MAC_COVERAGE_CONTINUOUS => $continuous ? 1 : 0,
        QNX_MAC_COVERAGE_PROGRAM => $program,
        QNX_MAC_COVERAGE_BINARIES => join("\n", @binaries),
        QNX_MAC_COVERAGE_UNMAPPED => join("\n", @unmapped),
        QNX_MAC_COVERAGE_COLLECT => $collect ? 1 : 0,
        QNX_MAC_COVERAGE_ERROR => $error // '',
        QNX_MAC_COVERAGE_WARNING => join('; ', @warnings),
        QNX_MAC_COVERAGE_MAX => $max,
    );
    return join('', map { "$_=$out{$_}\0" } sort keys %out);
}

# ------------------------------------------------------------------------------------------- on QNX

# The QNX shell text that sends the profiles in <qnx dir> once the program has ended, and removes
# the directory. It first makes a nonce, which no process the program left behind (one that called
# setsid() survives the kill of the program's group, and can read the run's script) can know, since
# it is only in this shell, and says "<token> coverage-begin <nonce>"; each marker after it starts
# with "<token>.<nonce>" (<t> below): for each regular file, "<t> coverage-file <bytes> <gzipped
# bytes> <name>", its gzipped bytes in base64, each line starting with ":", and "<t>
# coverage-file-end"; a file that would take the gzipped total over <max> is announced as "<t>
# coverage-skipped <bytes> too-large <name>" instead. The end is "<t> coverage-end", or "<t>
# coverage-none" when there is no directory: the program never started its runtime. Files of at most
# 1 MB go first, so that a large one that can't come back in time doesn't take the others with it. Names with characters other than letters,
# digits and ._%+- are skipped (only the runtime's and the user's file names are expected). Each
# file is gzipped twice, once to count its size and once to send it, so that nothing is written on
# QNX: a temporary file would be one that the program, or a process it left, could have put a link
# at. Usage: collect_script(<token>, <qnx dir>, <max>)
sub collect_script {
    my ($token, $dir, $max) = @_;
    return <<EOS;
n=\$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \\n')
[ -n "\$n" ] || n=\$(date +%s)\$\$\$RANDOM
echo "$token coverage-begin \$n"
if [ -d '$dir' ]; then
  t=0
  for pass in small large; do
  for f in '$dir'/*; do
    [ -f "\$f" ] && [ ! -h "\$f" ] || continue
    m=\${f##*/}
    b=\$((\$(wc -c <"\$f")))
    if [ \$pass = small ]; then [ \$b -le 1048576 ] || continue; else [ \$b -gt 1048576 ] || continue; fi
    case "\$m" in
      *[!A-Za-z0-9._%+-]*) echo "$token.\$n coverage-skipped \$b bad-name -"; continue ;;
    esac
    if z=\$(gzip -1 -c "\$f" | wc -c) && z=\$((z)) && [ \$z -gt 0 ]; then
      if [ \$((t + z)) -gt $max ]; then
        echo "$token.\$n coverage-skipped \$b too-large \$m"
      else
        t=\$((t + z))
        echo "$token.\$n coverage-file \$b \$z \$m"
        gzip -1 -c "\$f" | base64 | sed 's/^/:/'
        echo "$token.\$n coverage-file-end"
      fi
    else
      echo "$token.\$n coverage-skipped \$b gzip-failed \$m"
    fi
  done
  done
  rm -rf '$dir'
  echo "$token.\$n coverage-end"
else
  echo "$token.\$n coverage-none"
fi
EOS
}

# ------------------------------------------------------------------------------------------ receiving

# Reads collect_script's lines: give it each line after the program's end (line() says whether it
# was one of them). A program can print the markers too (it can read the run's script): only those
# with the nonce of the first coverage-begin count, and a second coverage-begin with another nonce
# (one a process the program left behind printed, before or after the real one) makes the whole
# collection untrusted (forged), since which is real can't be told; the markers of another nonce, and
# the base64 lines of the files they announce, are still the collection's, never the program's
# output. What arrives is checked: gzip data of the size announced, a raw profile of the size announced, in the
# raw format Homebrew's LLVM reads, at most the cap in all.
package Coverage::Receiver;

sub new {
    my ($class, $token, $max) = @_;
    return bless { token => $token, max => $max // Coverage::settings()->{max}, llvm => Coverage::settings()->{llvm}, files => [], skipped => [],
        current => undef, done => 0, none => 0, gzipped => 0, damaged => 0, nonce => undef, forged => 0, foreign => 0 }, $class;
}

sub receiving { return defined $_[0]{current} }
sub done { return $_[0]{done} }

sub line {
    my ($self, $line) = @_;
    $line =~ s/\r+\z//;
    if ((my $at = index($line, "$self->{token} coverage-begin ")) >= 0) {
        my ($nonce) = substr($line, $at + length("$self->{token} coverage-begin ")) =~ /\A([A-Za-z0-9]{8,64})\z/;
        if (!defined $self->{nonce}) {
            $self->{nonce} = $nonce // '';
        } elsif (($nonce // '') ne $self->{nonce}) {
            $self->{forged} = 1;
        }
        return 1;
    }
    # A marker with another nonce than the first coverage-begin's: the real collection's, when a
    # forger's begin came first, or a forger's. Either way it is the collection's, never the
    # program's output (the real one would put the profiles in the result's stdout), and so are the
    # base64 lines of a file it announces, up to the next marker.
    if ((my $at = index($line, "$self->{token}.")) >= 0) {
        my ($nonce, $what) = substr($line, $at + length("$self->{token}.")) =~ /\A([A-Za-z0-9]{8,64}) coverage-(\S+)/;
        if (defined $nonce && $nonce ne ($self->{nonce} // '')) {
            $self->{foreign} = $what eq 'file';
            return 1;
        }
        $self->{foreign} = 0 if defined $nonce;
    }
    return 1 if $self->{foreign} && $line =~ m{\A:[A-Za-z0-9+/=]*\z};
    return 0 unless defined $self->{nonce} && $self->{nonce} ne '';
    my $token = "$self->{token}.$self->{nonce}";
    if (my $c = $self->{current}) {
        if ($line =~ m{\A:([A-Za-z0-9+/=]*)\z}) {
            $c->{base64} .= $1 unless $c->{discard};
            if (length($c->{base64}) > 2 * $c->{gzipped} + 1024) {
                $c->{discard} = 1;
                $c->{base64} = '';
            }
            return 1;
        }
        if (index($line, "$token coverage-file-end") >= 0) {
            $self->file_received;
            return 1;
        }
    }
    return 0 if $self->{done};
    if ((my $at = index($line, "$token coverage-file ")) >= 0) {
        my ($bytes, $gzipped, $name) = substr($line, $at + length("$token coverage-file ")) =~ /\A(\d{1,12}) (\d{1,12}) (\S{1,255})\z/;
        $self->{damaged}++ unless defined $name;
        $self->{gzipped} += $gzipped // 0;
        my $over = defined $gzipped && $self->{gzipped} > $self->{max};
        push @{ $self->{skipped} }, { name => $name, bytes => $bytes, why => 'too-large' } if $over;
        $self->{current} = { name => $name, bytes => $bytes, gzipped => $gzipped // 0, base64 => '',
            discard => !defined $name || $over };
        return 1;
    }
    if ((my $at = index($line, "$token coverage-skipped ")) >= 0) {
        my ($bytes, $why, $name) = substr($line, $at + length("$token coverage-skipped ")) =~ /\A(\d+) (\S+) (\S+)\z/;
        push @{ $self->{skipped} }, { name => $name, bytes => $bytes, why => $why // 'unknown' };
        return 1;
    }
    if (index($line, "$token coverage-end") >= 0) {
        $self->{done} = 1;
        return 1;
    }
    if (index($line, "$token coverage-none") >= 0) {
        $self->{done} = $self->{none} = 1;
        return 1;
    }
    return 0;
}

sub file_received {
    my ($self) = @_;
    my $c = $self->{current};
    $self->{current} = undef;
    return if $c->{discard} && !defined $c->{name};
    if ($c->{discard}) {
        $self->{damaged}++ unless grep { ($_->{name} // '') eq $c->{name} } @{ $self->{skipped} };
        return;
    }
    my $gzipped = MIME::Base64::decode_base64($c->{base64});
    my $data = '';
    my $z = length $gzipped == $c->{gzipped} ? IO::Uncompress::Gunzip->new(\$gzipped) : undef;
    if ($z) {
        my $chunk;
        while ((my $n = $z->read($chunk, 65536)) > 0) {
            $data .= $chunk;
            last if length $data > $c->{bytes};
        }
    }
    if (!$z || $z->error || length $data != $c->{bytes}) {
        $self->{damaged}++;
        return;
    }
    if (my $problem = Coverage::header_problem(substr($data, 0, 16), $self->{llvm})) {
        my ($why, $detail) = @$problem;
        if ($why eq 'damaged') {
            $self->{damaged}++;
        } else {
            push @{ $self->{skipped} }, { name => $c->{name}, bytes => $c->{bytes}, why => $why, detail => $detail };
        }
        return;
    }
    push @{ $self->{files} }, { name => $c->{name}, data => $data };
}

package Coverage;

# Whether a line of the program's standard error is the profile runtime's: its errors and warnings,
# which say why a profile is missing (the run keeps them in its stderr too).
sub runtime_line { return $_[0] =~ /\ALLVM Profile (?:Error|Warning): / }

# ------------------------------------------------------------------------------------- on the Mac

# The directory's marker, which says that qnx-mac run wrote it and with which LLVM, for
# qnx-mac coverage clean (which removes profiles only from a directory that has it) and report.
our $marker = '.qnx-coverage';

sub llvm_version {
    my ($llvm) = @_;
    my $text = tool_output("$llvm/bin/llvm-profdata", '--version') // '';
    return $text =~ /LLVM version (\S+)/ ? $1 : 'unknown';
}

# A binary's build ID, or '' (none, or not a binary). Kept for the file as it is (by inode, size and
# time), since a merge reads every recorded program's.
my %build_id_of;
sub build_id {
    my ($path, $llvm) = @_;
    my @st = Time::HiRes::stat($path);
    my $key = @st ? join(':', $path, @st[0, 1, 7, 9]) : undef;
    return $build_id_of{$key} if defined $key && exists $build_id_of{$key};
    my $notes = tool_output("$llvm/bin/llvm-readelf", '-n', $path) // '';
    my $id = $notes =~ /Build ID: ([0-9a-f]+)/ ? $1 : '';
    $build_id_of{$key} = $id if defined $key;
    return $id;
}

# The profiles in a coverage directory, oldest first.
sub profiles_in {
    my ($dir) = @_;
    opendir(my $d, $dir) or return ();
    my @names = sort grep { /\.profraw\z/ && -f "$dir/$_" && !-l "$dir/$_" } readdir $d;
    closedir $d;
    return map { "$dir/$_" } @names;
}

# The builds a directory's runs recorded, oldest first, from <dir>/.qnx-coverage-builds: one line per
# time a program's path had a new build, "<build ID> <mapped|unmapped> <name> <path> <epoch>" with
# tabs between, the path with \\, \t and \n escaped. A binary with no build ID is recorded under
# "sha-" and its checksum, for its copy's place. Returns [{ id, kind, name, path, time }].
our $builds_file = '.qnx-coverage-builds';
sub read_builds {
    my ($dir) = @_;
    my @builds;
    open(my $f, '<', "$dir/$builds_file") or return \@builds;
    while (my $line = <$f>) {
        chomp $line;
        my ($id, $kind, $name, $path, $time) = split /\t/, $line, -1;
        next unless defined $time && $id =~ /\A(?:sha-)?[0-9a-f]{2,128}\z/ && $kind =~ /\A(?:un)?mapped\z/
            && $name ne '' && $name !~ m{/} && $name !~ /\A\./;
        $path =~ s/\\(.)/$1 eq 't' ? "\t" : $1 eq 'n' ? "\n" : $1/ge;
        push @builds, { id => $id, kind => $kind, name => $name, path => $path, time => $time };
    }
    close $f;
    return \@builds;
}

# The directory's builds: the latest of each path (current) and the others (earlier), each
# { <build ID> => build }, and with <llvm>, the paths whose file has changed since their latest build
# ran (out of date): { <path> => { build, why, source } } (out_of_date). An out-of-date path's build
# is no longer current: its profiles are left out, and said, until the program runs again. A build
# that is the latest of a path that is up to date is current, whatever other paths had; a path whose
# file is gone keeps its latest build. Usage: builds_of(<dir>[, <llvm>])
sub builds_of {
    my ($dir, $llvm) = @_;
    my $builds = read_builds($dir);
    my (%latest, %current, %earlier, %stale);
    $latest{ $_->{path} } = $_ for @$builds;
    for my $path (sort keys %latest) {
        my $b = $latest{$path};
        my $why = defined $llvm ? out_of_date($dir, $b, $llvm) : undef;
        if ($why) { $stale{$path} = { %$why, build => $b } } else { $current{ $b->{id} } = $b }
    }
    my %stale_id = map { $_->{build}{id} => 1 } values %stale;
    for my $b (@$builds) { $earlier{ $b->{id} } //= $b unless $current{ $b->{id} } || $stale_id{ $b->{id} } }
    return (\%current, \%earlier, \%stale);
}

# Whether the file at a build's path has changed since that build ran: undef when it hasn't (or is
# gone), else { why => 'rebuilt' } when it is another build (its build ID differs), or { why =>
# 'sources', source => <path> } when it is older than one of the sources it was built from (edited
# since, and not built and run again; make's rule): either way, its profiles' counts are of code that
# is no longer the program's, and adding them to the new build's would mix the two. A binary without
# a build ID is checked only by its sources (keep_binary says that its builds' counts add up).
sub out_of_date {
    my ($dir, $b, $llvm) = @_;
    my $path = $b->{path};
    return undef unless -f $path;
    my $built = (Time::HiRes::stat($path))[9] // return undef;
    return { why => 'rebuilt' } if $b->{id} !~ /\Asha-/ && build_id($path, $llvm) ne $b->{id};
    return undef unless $b->{kind} eq 'mapped';
    for my $source (@{ build_sources($dir, $b, $llvm) }) {
        my $changed = (Time::HiRes::stat($source))[9];
        return { why => 'sources', source => $source } if defined $changed && $changed > $built;
    }
    return undef;
}

# The source files of a mapped build, from its copy's coverage mapping (llvm-cov export with an empty
# profile), kept in <dir>/binaries/<build ID>/.sources (one per line, \\ and \n escaped), since a
# build's sources don't change: [paths], or [] when its copy is gone or can't be read.
my %sources_of;
sub build_sources {
    my ($dir, $b, $llvm) = @_;
    my $cache = "$dir/binaries/$b->{id}/.sources";
    return $sources_of{$cache} if $sources_of{$cache};
    my @sources;
    if (open(my $f, '<', $cache)) {
        while (my $line = <$f>) {
            chomp $line;
            $line =~ s/\\(.)/$1 eq 'n' ? "\n" : $1/ge;
            push @sources, $line;
        }
        close $f;
        return $sources_of{$cache} = \@sources;
    }
    my $copy = "$dir/binaries/$b->{id}/$b->{name}";
    return [] unless -f $copy;
    my $text = tool_output("$llvm/bin/llvm-cov", 'export', '-summary-only', '-empty-profile', $copy) // return [];
    my $data = eval { JSON::PP->new->decode($text) } or return [];
    @sources = sort map { $_->{filename} } @{ $data->{data}[0]{files} // [] };
    my $tmp = "$cache.$$";
    if (open(my $f, '>', $tmp)) {
        print $f map { (my $l = $_) =~ s/([\\\n])/$1 eq "\n" ? '\\n' : '\\\\'/ge; "$l\n" } @sources;
        close $f ? rename($tmp, $cache) : unlink $tmp;
    }
    return $sources_of{$cache} = \@sources;
}

# Removes the copy of a build from <dir>/binaries, with what is kept beside it.
sub remove_copy {
    my ($dir, $b) = @_;
    unlink "$dir/binaries/$b->{id}/$b->{name}", "$dir/binaries/$b->{id}/.sources";
    rmdir "$dir/binaries/$b->{id}";
}

# The binaries a directory's runs recorded, for llvm-cov: the copy of each program's latest build
# (<dir>/binaries/<build ID>/<name>), unless the program's file has changed since it ran.
# Usage: binaries_in(<dir>, <llvm>)
sub binaries_in {
    my ($dir, $llvm) = @_;
    my @binaries;
    my ($current) = builds_of($dir, $llvm);
    for my $b (sort { $a->{name} cmp $b->{name} || $a->{id} cmp $b->{id} } values %$current) {
        my $copy = "$dir/binaries/$b->{id}/$b->{name}";
        push @binaries, $copy if $b->{kind} eq 'mapped' && -f $copy && !-l $copy;
    }
    return @binaries;
}

# Merges the profiles in <dir> that Homebrew's llvm-profdata can read into <dir>/coverage.profdata,
# of each program's latest build only. Returns (path, undef, notes) or (undef, why, notes); notes is
# { unreadable => [{ path, why, detail }], earlier => { <program's path> => count }, stale => [{ path,
# why, source, profiles }], left_out => [profiles], missing => [{ id, name, profiles }], warnings =>
# [what to say] }. A profile that can't be read (another LLVM's raw format, a damaged file:
# profile_info, or one llvm-profdata warns about as it merges) is left out, and so is one of an
# earlier build of a program (a path whose build changed since), or of a program whose file has
# changed since it ran (builds_of's out of date): each is said. A profile
# whose binary the directory doesn't have (missing) is merged; the caller says so (missing_text):
# a run warns, a report fails.
# <objects> are binaries the person names too (--object), whose profiles aren't missing.
# Usage: merge(<dir>, <llvm>, <objects>...)
sub merge {
    my ($dir, $llvm, @objects) = @_;
    my %notes = (unreadable => [], earlier => {}, stale => [], left_out => [], missing => [], warnings => []);
    # The profiles before the builds: a run records its binaries before it writes its profiles, so
    # each profile listed here has its build in the builds file read after it.
    my @profiles = profiles_in($dir);
    my ($current, $earlier, $stale) = builds_of($dir, $llvm);
    my %stale_path = map { $stale->{$_}{build}{id} => $_ } grep { !$current->{ $stale->{$_}{build}{id} } } sort keys %$stale;
    my %stale_profiles;
    my $stale_notes = sub {
        $notes{stale} = [map { { path => $_, why => $stale->{$_}{why}, source => $stale->{$_}{source}, profiles => $stale_profiles{$_} // 0 } }
            grep { $stale->{$_}{build}{kind} eq 'mapped' || $stale_profiles{$_} } sort keys %$stale];
        push @{ $notes{warnings} }, map { stale_text($_) } @{ $notes{stale} };
    };
    if (!@profiles) {
        $stale_notes->();
        return (undef, "there are no profiles in $dir", \%notes);
    }
    my $info = profile_infos($dir, $llvm, @profiles);
    # Binaries that are there whatever the builds file says: --object's.
    my %present;
    for my $binary (@objects) {
        my $id = build_id($binary, $llvm);
        $present{$id} = 1 if $id ne '';
    }
    my (@use, %missing);
    for my $path (@profiles) {
        my $i = $info->{$path};
        if (my $why = $i->{why}) {
            push @{ $notes{unreadable} }, { path => $path, why => $why, detail => $i->{detail} };
            next;
        }
        my @ids = @{ $i->{ids} };
        my @known = grep { $current->{$_} || $present{$_} } @ids;
        if (!@ids || @known) {
            for my $id (@known) {
                my $b = $current->{$id};
                next if $present{$id} || !$b || $b->{kind} ne 'mapped' || -f "$dir/binaries/$id/$b->{name}";
                $missing{$id}{name} = $b->{name};
                $missing{$id}{profiles}++;
            }
            push @use, $path;
        } elsif (my ($changed) = grep { $stale_path{$_} } @ids) {
            $stale_profiles{ $stale_path{$changed} }++;
            push @{ $notes{left_out} }, $path;
        } elsif (my ($old) = grep { $earlier->{$_} } @ids) {
            $notes{earlier}{ $earlier->{$old}{path} }++;
            push @{ $notes{left_out} }, $path;
        } else {
            $missing{ $ids[0] }{profiles}++;
            push @use, $path;
        }
    }
    $notes{missing} = [map { { id => $_, name => $missing{$_}{name}, profiles => $missing{$_}{profiles} } } sort keys %missing];
    for my $program (sort keys %{ $notes{earlier} }) {
        my $n = $notes{earlier}{$program};
        push @{ $notes{warnings} }, "$n profile" . ($n == 1 ? '' : 's') . " from an earlier build of $program " . ($n == 1 ? 'was' : 'were')
            . ' left out; qnx-mac coverage clean removes them';
    }
    $stale_notes->();

    my $out = "$dir/coverage.profdata";
    if (@use) {
        my $tmp = "$out.$$";
        my ($status, $said) = tool_said("$llvm/bin/llvm-profdata", 'merge', '-sparse', '--failure-mode=all', '-o', $tmp, @use);
        if ($status != 0 || !-f $tmp) {
            unlink $tmp;
            $said =~ s/\s+\z//;
            my ($last) = $said =~ /([^\n]+)\z/;
            push @{ $notes{warnings} }, unreadable_warning($dir, $notes{unreadable}) if @{ $notes{unreadable} };
            return (undef, "llvm-profdata couldn't merge the profiles in $dir" . (defined $last ? ": $last" : ''), \%notes);
        }
        # The files it left out as it merged: "warning: <file>: <why>".
        my %in = map { $_ => 1 } @use;
        for my $line (split /\n/, $said) {
            my ($path, $why) = $line =~ /\Awarning: (.+?): (.+)\z/ or next;
            next unless $in{$path};
            push @{ $notes{unreadable} }, { path => $path, why => 'damaged', detail => $why };
            delete $in{$path};
        }
        @use = grep { $in{$_} } @use;
        rename($tmp, $out) or return (undef, "can't write $out: $!", \%notes);
    }
    push @{ $notes{warnings} }, unreadable_warning($dir, $notes{unreadable}) if @{ $notes{unreadable} };
    if (!@use) {
        unlink $out;
        return (undef, @{ $notes{unreadable} } ? "none of the profiles in $dir can be read: qnx-mac coverage clean removes them"
            : "none of the profiles in $dir is of a program as it is now: the warning says why", \%notes);
    }
    return ($out, undef, \%notes);
}

# What to say about a program whose file has changed since it ran (merge's stale).
sub stale_text {
    my ($s) = @_;
    my $text = $s->{why} eq 'rebuilt'
        ? "$s->{path} was rebuilt since it last ran: run it again (or qnx-mac coverage clean)"
        : "$s->{path} is older than its source $s->{source}: build it and run it again (or qnx-mac coverage clean)";
    my $n = $s->{profiles};
    return $text . ($n ? "; its $n profile" . ($n == 1 ? ' was' : 's were') . ' left out' : '');
}

# What to say about profiles whose binary <dir>/binaries doesn't have.
sub missing_text {
    my ($dir, $missing) = @_;
    return "$dir/binaries is missing the binar" . (@$missing == 1 ? 'y' : 'ies') . ' that some of its profiles need, so their counts are left out: '
        . join(', ', map { (defined $_->{name} ? "$_->{name} (build ID $_->{id})" : "a binary with build ID $_->{id}, which no run recorded,")
            . " for $_->{profiles} profile" . ($_->{profiles} == 1 ? '' : 's') } @$missing)
        . '; run the program with qnx-mac run --coverage into it again, name the binary with --object, or start over with qnx-mac coverage clean';
}

# Why a directory has no binary to report on, from merge's notes: its profiles need binaries it no
# longer has (missing_text), or its programs have changed since they ran (stale_text), else the
# generic <otherwise>.
sub no_binaries_why {
    my ($dir, $notes, $otherwise) = @_;
    return missing_text($dir, $notes->{missing}) if @{ $notes->{missing} };
    return @{ $notes->{stale} } ? join('; ', map { stale_text($_) } @{ $notes->{stale} }) : $otherwise;
}

# What to say about the profiles of a directory that were left out because they can't be read.
sub unreadable_warning {
    my ($dir, $unreadable) = @_;
    my @parts;
    for my $why ('other-llvm', 'damaged', 'not-a-profile') {
        my @these = grep { $_->{why} eq $why } @$unreadable;
        next unless @these;
        my $n = @these;
        my $what = $why eq 'other-llvm' ? 'from another LLVM version' : $why eq 'damaged' ? 'damaged' : 'not profiles';
        my @named = map { File::Basename::basename($_->{path}) . ($_->{detail} ne '' ? " ($_->{detail})" : '') } @these[0 .. ($n > 3 ? 2 : $n - 1)];
        push @parts, "$n profile" . ($n == 1 ? ' is' : 's are') . " $what and " . ($n == 1 ? 'was' : 'were') . ' left out: '
            . join(', ', @named) . ($n > 3 ? ', and ' . ($n - 3) . ' more' : '');
    }
    return "in $dir, " . join('; ', @parts) . '; qnx-mac coverage clean removes them';
}

# A path as a POSIX extended regular expression, which llvm-cov's -ignore-filename-regex takes (LLVM's
# Regex: no Perl escapes, no (?:...)).
sub ere_quote { my ($s) = @_; $s =~ s/([.\[\]()*+?{}|^\$\\])/\\$1/g; return $s }

# A regular expression for llvm-cov's -ignore-filename-regex that leaves out sources that aren't the
# project's: the SDP's headers in the target files, qnx-mac's own headers, Rust's standard library.
sub system_regex {
    my ($sysroot) = @_;
    my @paths = ('/rustlib/', '/rustc/[0-9a-f]{40}/', '/share/qnx-mac/include/');
    my %seen;
    for my $root ($sysroot, ($sysroot ne '' ? Cwd::realpath($sysroot) : ())) {
        next unless defined $root && $root ne '' && !$seen{$root}++;
        push @paths, '^' . ere_quote($root) . '/';
    }
    return join('|', @paths);
}

# The llvm-cov command line's binaries: the first, then -object for each other.
sub object_args {
    my (@binaries) = @_;
    return ($binaries[0], map { ('-object', $_) } @binaries[1 .. $#binaries]);
}

sub round2 { my ($n) = @_; return 0 + sprintf('%.2f', $n // 0) }

# A summary's four kinds (lines, functions, regions, branches) from llvm-cov export's totals.
sub summary_of {
    my ($totals) = @_;
    my %s;
    for my $kind (qw(lines functions regions branches)) {
        my $t = $totals->{$kind} // {};
        $s{$kind} = { count => 0 + ($t->{count} // 0), covered => 0 + ($t->{covered} // 0),
            percent => $t->{count} ? round2($t->{percent}) : 0 };
    }
    return \%s;
}

# llvm-cov export's JSON for <binaries> and <profdata>: (data, undef) or (undef, why).
sub export_json {
    my ($llvm, $profdata, $ignore, $binaries, @extra) = @_;
    my $pid = open(my $from, '-|') // return (undef, "can't run llvm-cov: $!");
    if (!$pid) {
        open(STDERR, '>', "$profdata.err");
        exec { "$llvm/bin/llvm-cov" } "$llvm/bin/llvm-cov", 'export', '-format=text', @extra,
            object_args(@$binaries), "-instr-profile=$profdata", ($ignore ne '' ? "-ignore-filename-regex=$ignore" : ())
            or exit 127;
    }
    my $text = do { local $/; <$from> } // '';
    close $from;
    my $status = $?;
    my $err = '';
    if (open(my $e, '<', "$profdata.err")) { local $/; $err = <$e> // ''; close $e }
    unlink "$profdata.err";
    my $data = $status == 0 ? eval { JSON::PP->new->decode($text) } : undef;
    if (!$data) {
        $err =~ s/\s+\z//;
        my ($last) = $err =~ /([^\n]+)\z/;
        return (undef, "llvm-cov couldn't read the coverage" . (defined $last ? ": $last" : ''));
    }
    return ($data, undef, $err);
}

# The summary of everything in a coverage directory: (summary, undef, profdata, warning, notes) or
# (undef, why, undef, warning, notes); warning is undef or what to say (profiles left out, llvm-cov's
# mismatches), notes merge's.
sub dir_summary {
    my ($dir, $llvm, $ignore, @extra_objects) = @_;
    my @binaries = (binaries_in($dir, $llvm), @extra_objects);
    my ($profdata, $why, $notes) = merge($dir, $llvm, @extra_objects);
    return (undef, no_binaries_why($dir, $notes, "$dir has no binaries with a coverage mapping"), undef, undef, $notes) unless @binaries;
    my @warnings = @{ $notes->{warnings} };
    push @warnings, missing_text($dir, $notes->{missing}) if @{ $notes->{missing} };
    my $warning = sub { return @warnings ? join('; ', @warnings) : undef };
    return (undef, $why, undef, $warning->(), $notes) unless defined $profdata;
    my ($data, $error, $said) = export_json($llvm, $profdata, $ignore, \@binaries, '-summary-only');
    return (undef, $error, undef, $warning->(), $notes) unless $data;
    push @warnings, llvm_cov_warning($said) // ();
    return (summary_of($data->{data}[0]{totals}), undef, $profdata, $warning->(), $notes);
}

# What llvm-cov warned about, in a word for the result: functions whose profile doesn't fit the
# binary (from another build of it) are left out of the counts.
sub llvm_cov_warning {
    my ($said) = @_;
    return undef unless defined $said && $said =~ /(\d+) functions? ha(?:ve|s) mismatched data/;
    return "llvm-cov left out $1 function" . ($1 == 1 ? '' : 's') . " whose profile doesn't fit the binary: profiles from another build of it, or another platform's (qnx-mac coverage clean starts over)";
}

# Writes a file that no other has the name of, under <dir>, from <data>; returns its path.
sub write_new {
    my ($dir, $base, $data) = @_;
    for my $n (0 .. 999) {
        my $path = sprintf('%s/%s%s.profraw', $dir, $base, $n ? "-$n" : '');
        sysopen(my $fh, $path, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), 0644) or next;
        binmode $fh;
        print $fh $data or die "qnx-mac: can't write $path: $!\n";
        close $fh or die "qnx-mac: can't write $path: $!\n";
        return $path;
    }
    die "qnx-mac: can't find a free name for a profile in $dir\n";
}

# Keeps a binary of the run in <dir>: a copy of one with a coverage mapping in
# <dir>/binaries/<build ID>/<name>, and, when its path had another build before, a line in
# .qnx-coverage-builds. The copy of the path's earlier build goes, unless another path's latest
# build is that one: its profiles are left out from now on. Under a lock on the builds file, for runs
# at once into one directory. Returns what to say, or undef: a profile names its module's build ID,
# so the profiles of a build without one (linked with --build-id=none, which overrides qnx-clang's
# --build-id=md5) can't be told from another build's, and are always merged; when such a build is
# replaced, their counts are added to the new build's, and its copy goes.
# Usage: keep_binary(<dir>, <path>, <llvm>, <mapped 0|1>)
sub keep_binary {
    my ($dir, $path, $llvm, $mapped) = @_;
    my $name = File::Basename::basename($path);
    my $id = build_id($path, $llvm);
    if ($id eq '') {
        my $sha = eval { Digest::SHA->new(256)->addfile($path, 'b')->hexdigest } // die "qnx-mac: can't read $path: $!\n";
        $id = 'sha-' . substr($sha, 0, 32);
    }
    open(my $lock, '>>', "$dir/$builds_file") or die "qnx-mac: can't write $dir/$builds_file: $!\n";
    flock($lock, Fcntl::LOCK_EX()) or die "qnx-mac: can't lock $dir/$builds_file: $!\n";
    my ($previous) = grep { $_->{path} eq $path } reverse @{ read_builds($dir) };
    if ($mapped) {
        my $to = "$dir/binaries/$id/$name";
        if (!-f $to || -s $to != -s $path) {
            File::Path::make_path("$dir/binaries/$id");
            my $tmp = "$dir/binaries/$id/.$name.$$";
            File::Copy::copy($path, $tmp) or die "qnx-mac: can't copy $path to $dir/binaries: $!\n";
            rename($tmp, $to) or die "qnx-mac: can't write $to: $!\n";
        }
    }
    my $said;
    if ($previous && $previous->{id} ne $id && $previous->{id} =~ /\Asha-/) {
        $said = "$path was built without a build ID (linked with --build-id=none) before this build, so the profiles of that earlier build "
            . "can't be told from this one's: their counts are added together, and its copy in $dir/binaries was replaced by this build's; "
            . 'qnx-mac coverage clean starts over';
    }
    if (!$previous || $previous->{id} ne $id || $previous->{kind} ne ($mapped ? 'mapped' : 'unmapped')) {
        (my $escaped = $path) =~ s/([\\\t\n])/$1 eq "\t" ? '\\t' : $1 eq "\n" ? '\\n' : '\\\\'/ge;
        seek($lock, 0, 2);
        print $lock join("\t", $id, $mapped ? 'mapped' : 'unmapped', $name, $escaped, time) . "\n"
            or die "qnx-mac: can't write $dir/$builds_file: $!\n";
        $lock->flush;
        if ($previous && $previous->{id} ne $id && $previous->{kind} eq 'mapped') {
            my ($current) = builds_of($dir);
            remove_copy($dir, $previous) if !$current->{ $previous->{id} };
        }
    }
    close $lock;
    return $said;
}

# The result of a run's coverage, once the program has ended and the profiles are in (or not):
#   receiver      the Receiver that read them (undef: they never came)
#   status        the program's exit status, signal its signal's name (undef if none)
#   stopped       1 if that signal stopped the program, which qnx-mac then ended
#   failure       'timeout', 'interrupted', 'lost' (the VM or connection went), or undef
#   why           what to say when the profiles couldn't come back (instead of the receiver)
#   messages      the profile runtime's lines from the program's standard error
# Writes the profiles into the directory, keeps the binaries, merges and summarises. Never dies: a
# problem goes in the result's error.
sub finish {
    my (%a) = @_;
    my $s = settings();
    my %r = (dir => $s->{dir}, profiles => [], profdata => undef, continuous => $s->{continuous} ? 1 : 0, complete => 0,
        error => $s->{error}, warning => $s->{warning}, summary => undef);
    my @warnings = defined $s->{warning} ? ($s->{warning}) : ();
    my $result = eval { finish_in(\%r, $s, \@warnings, %a); 1 };
    if (!$result) {
        my $e = $@;
        $e =~ s/\s+\z//;
        $e =~ s/\Aqnx-mac: //;
        $r{error} //= $e;
    }
    $r{warning} = @warnings ? join('; ', @warnings) : undef;
    return \%r;
}

sub finish_in {
    my ($r, $s, $warnings, %a) = @_;
    my $dir = $s->{dir};
    my $llvm = $s->{llvm};
    my $receiver = $a{receiver};
    my $signal = $a{signal};
    # How the program's end is told: killed by its signal, or stopped by it and then ended.
    my $killed = defined $signal && $a{stopped} ? "stopped by $signal and ended by qnx-mac" : defined $signal ? "killed by $signal" : undef;
    my $lost = !$s->{continuous} && (defined $signal || ($a{failure} // '') eq 'timeout');
    my @messages = @{ $a{messages} // [] };
    my $not_continuous = grep { /Neither __llvm_profile_counter_bias nor __llvm_profile_bitmap_bias is defined/ } @messages;

    if ($s->{collect}) {
        File::Path::make_path("$dir/binaries", { error => \my $made });
        -d "$dir/binaries" && -w "$dir/binaries" or die "qnx-mac: can't write in $dir/binaries\n";
        # The marker, with the LLVM that made its profiles; profiles from another LLVM may not merge.
        my $version = llvm_version($llvm);
        if (open(my $m, '<', "$dir/$marker")) {
            my $had = do { local $/; <$m> } // '';
            close $m;
            my ($old) = $had =~ /^llvm=(\S+)/m;
            push @$warnings, "$dir has profiles from LLVM $old, and this run's are from $version: if they don't merge, qnx-mac coverage clean starts over"
                if defined $old && $old ne $version && profiles_in($dir) > 0;
        }
        if (open(my $m, '>', "$dir/$marker")) { print $m "llvm=$version\n"; close $m }

        # Markers from a process the program left behind: none of what came can be trusted.
        if ($receiver && $receiver->{forged}) {
            $receiver->{files} = [];
            push @$warnings, 'a process that the program left running (one that called setsid()) printed coverage markers too, so what came back '
                . 'can\'t be told from what it made up, and was left out';
        }
        # The binaries are recorded before the profiles are written: another run's merge into this
        # directory meanwhile would take a profile of a build no run recorded for one whose binary is
        # missing (and coverage report would fail).
        push @$warnings, keep_binary($dir, $_, $llvm, 1) // () for @{ $s->{binaries} };
        push @$warnings, keep_binary($dir, $_, $llvm, 0) // () for @{ $s->{unmapped} };
        my $base = sprintf('%s-%d-%d', $s->{program}, time, $$);
        my $n = 0;
        for my $file (@{ $receiver ? $receiver->{files} : [] }) {
            push @{ $r->{profiles} }, write_new($dir, $base . (@{ $receiver->{files} } > 1 ? '-' . $n++ : ''), $file->{data});
        }
        my @skipped = $receiver ? @{ $receiver->{skipped} } : ();
        my $too_large = grep { $_->{why} eq 'too-large' } @skipped;
        my $damaged = $receiver ? $receiver->{damaged} : 0;
        push @$warnings, "$too_large of the profiles " . ($too_large == 1 ? 'was' : 'were') . " larger than the run may bring back ("
            . human_size($s->{max}) . ' gzipped) and ' . ($too_large == 1 ? 'was' : 'were') . ' left on QNX, then removed' if $too_large;
        push @$warnings, "$damaged of the profiles arrived damaged and " . ($damaged == 1 ? 'was' : 'were') . ' left out' if $damaged;
        my @other_llvm = grep { $_->{why} eq 'other-llvm' } @skipped;
        if (@other_llvm) {
            my $n = @other_llvm;
            push @$warnings, "$n of the profiles " . ($n == 1 ? 'was' : 'were') . " written by the profile runtime of another LLVM version ($other_llvm[0]{detail}) and "
                . ($n == 1 ? 'was' : 'were') . ' left out: build the program again with qnx-clang, which links the runtime of Homebrew\'s LLVM';
        }
        my $other = grep { $_->{why} ne 'too-large' && $_->{why} ne 'other-llvm' } @skipped;
        push @$warnings, "$other file" . ($other == 1 ? '' : 's') . " in the run's profile directory on QNX "
            . ($other == 1 ? "wasn't a profile" : "weren't profiles") . ' and ' . ($other == 1 ? 'was' : 'were') . ' left out' if $other;
        my $why;
        # The profiles stopped coming (the copy's time ran out, the connection went): the files that
        # came whole are kept, and the rest are said to be lost.
        my $partial = $receiver && !$receiver->{forged} && !$receiver->done && @{ $r->{profiles} };
        if ($partial) {
            my $n = @{ $r->{profiles} };
            push @$warnings, "only $n of the run's profiles came back before the copy stopped ("
                . ($a{why} // "the profiles didn't come back from QNX") . '); the rest were lost';
        }
        if ($receiver && $receiver->{forged}) {
            $why = 'the profiles were left out: a process the program left running printed coverage markers of its own';
        } elsif ($partial) {
            # The files that came are kept, and the warning above says the rest were lost.
        } elsif (!$receiver || !$receiver->done) {
            $why = $a{why} // "the profiles didn't come back from QNX";
        } elsif (!@{ $r->{profiles} }) {
            $why = $not_continuous
                ? "the program wasn't built with -fprofile-continuous, which --coverage-continuous needs: QNX's profile runtime wrote nothing"
                : $lost ? (defined $signal ? "the program was $killed" : 'the program was killed at the timeout')
                    . ' before it could write its profile: build with -fprofile-continuous and run with --coverage-continuous to keep the counts'
                : ($a{failure} // '') eq 'timeout' ? 'the program was killed at the timeout, and wrote no profile'
                : defined $signal ? "the program was $killed, and wrote no profile"
                : $receiver->{none} ? "the program wrote no profile: its profile runtime didn't start (a program that never reached main, or ended with _exit())"
                : "the program wrote no profile: it ended with _exit() or abort(), or exec'd another program, which skip the profile runtime's write at exit; continuous mode keeps the counts";
        }
        $r->{error} //= $why;
        # A timeout in continuous mode keeps the counts up to the kill, as a crash does.
        my $cut_short = defined $a{failure} && $a{failure} ne 'timeout';
        $r->{complete} = (@{ $r->{profiles} } && !$lost && !$too_large && !$damaged && !@other_llvm && !$cut_short && !$partial
            && !($receiver && $receiver->{forged})) ? 1 : 0;
        if ($lost && @{ $r->{profiles} }) {
            # A profile came back in plain mode after a crash: a child's, or one the program wrote itself.
            push @$warnings, (defined $signal ? "the program was $killed" : 'the program was killed at the timeout')
                . ' before it could write its own profile: these counts are its children\'s, or what it wrote itself';
        }
    }
    if (profiles_in($dir)) {
        my ($summary, $why, $profdata, $said, $notes) = dir_summary($dir, $llvm, system_regex($s->{sysroot}));
        $r->{summary} = $summary;
        $r->{profdata} = $profdata;
        push @$warnings, $said if defined $said && $s->{summary_warning};
        $r->{error} //= $why if !$summary;
        # A profile of this run's own that can't be read, or was left out (its program changed during
        # the run): its counts are missing.
        my %own = map { $_ => 1 } @{ $r->{profiles} };
        $r->{complete} = 0 if $notes && grep { $own{$_} } (map { $_->{path} } @{ $notes->{unreadable} }), @{ $notes->{left_out} };
    }
}

# ------------------------------------------------------------------------------------------- reports

# llvm-cov's output for a report: (text, undef) or (undef, why). Usage: llvm_cov(<llvm>, <args...>)
sub llvm_cov {
    my ($llvm, @args) = @_;
    my $pid = open(my $from, '-|') // return (undef, "can't run llvm-cov: $!");
    if (!$pid) {
        open(STDERR, '>&', \*STDOUT) if ($ENV{QNX_MAC_COVERAGE_ERRORS_TO_OUTPUT} // '') eq '1';
        exec { "$llvm/bin/llvm-cov" } "$llvm/bin/llvm-cov", @args or exit 127;
    }
    my $text = do { local $/; <$from> } // '';
    close $from;
    return $? == 0 ? ($text, undef) : (undef, "llvm-cov failed (status " . ($? >> 8) . ')');
}

# Reads llvm-cov export's lcov: { <file> => { lines => { <line> => <count> }, functions => [{ name,
# line, count }] } }, a line's counts added up over the function's instances (templates, inlined
# copies). Function names are demangled with llvm-cxxfilt (C++ and Rust's), and a static function's
# "<file>:" prefix, which llvm-cov adds, goes.
sub parse_lcov {
    my ($text, $llvm) = @_;
    my (%files, $file, %fn_line, %fn_count, @names);
    for my $line (split /\n/, $text) {
        if ($line =~ /\ASF:(.*)\z/) { $file = $1; $files{$file} //= { lines => {}, functions => [] }; %fn_line = %fn_count = () }
        elsif (!defined $file) { next }
        elsif ($line =~ /\ADA:(\d+),(\d+)/) { $files{$file}{lines}{$1} += $2 }
        elsif ($line =~ /\AFN:(\d+),(.*)\z/) { $fn_line{$2} = $1 }
        elsif ($line =~ /\AFNDA:(\d+),(.*)\z/) { $fn_count{$2} += $1 }
        elsif ($line eq 'end_of_record') {
            for my $name (sort { $fn_line{$a} <=> $fn_line{$b} || $a cmp $b } keys %fn_line) {
                push @{ $files{$file}{functions} }, { name => $name, line => 0 + $fn_line{$name}, count => 0 + ($fn_count{$name} // 0) };
                push @names, $name;
            }
            $file = undef;
        }
    }
    my %demangled;
    if (@names) {
        my $list = join("\n", @names) . "\n";
        my $out = filter_through("$llvm/bin/llvm-cxxfilt", $list);
        my @out = defined $out ? split(/\n/, $out) : ();
        @demangled{@names} = @out == @names ? @out : @names;
    }
    for my $path (keys %files) {
        my $base = File::Basename::basename($path);
        for my $f (@{ $files{$path}{functions} }) {
            my $name = $demangled{ $f->{name} } // $f->{name};
            $name =~ s/\A\Q$base\E://;
            $f->{name} = $name;
        }
    }
    return \%files;
}

# A command's output for <input> on its standard input, or undef.
sub filter_through {
    my ($command, $input) = @_;
    require File::Temp;
    my ($fh, $path) = File::Temp::tempfile(UNLINK => 1);
    print $fh $input;
    close $fh;
    my $pid = open(my $out, '-|') // return undef;
    if (!$pid) {
        open(STDIN, '<', $path) or POSIX::_exit(126);
        open(STDERR, '>', '/dev/null');
        exec { $command } $command or POSIX::_exit(127);
    }
    my $text = do { local $/; <$out> } // '';
    close $out;
    unlink $path;
    return $? == 0 ? $text : undef;
}

# The lines never run, as [first, last] ranges: neighbouring lines that llvm-cov counts and that all
# have 0, with no line that ran between them (lines without code don't break a range).
sub uncovered_ranges {
    my ($lines) = @_;
    my (@ranges, $open);
    for my $n (sort { $a <=> $b } keys %$lines) {
        if ($lines->{$n} == 0) {
            if ($open) { $open->[1] = 0 + $n } else { $open = [0 + $n, 0 + $n]; push @ranges, $open }
        } else {
            $open = undef;
        }
    }
    return \@ranges;
}

# A coverage directory's report, for qnx-mac coverage report --format json and the MCP server:
# { summary, files => [{ path, summary, uncovered, functions }] }, or (undef, why).
sub dir_report {
    my ($dir, $llvm, $ignore, @extra_objects) = @_;
    my @binaries = (binaries_in($dir, $llvm), @extra_objects);
    my ($profdata, $why, $notes) = merge($dir, $llvm, @extra_objects);
    return (undef, no_binaries_why($dir, $notes, "$dir has no binaries with a coverage mapping (qnx-mac run --coverage copies them into $dir/binaries)"))
        unless @binaries;
    my @warnings = @{ $notes->{warnings} };
    return (undef, $why, \@warnings) unless defined $profdata;
    return (undef, missing_text($dir, $notes->{missing}), \@warnings) if @{ $notes->{missing} };
    my ($data, $error, $said) = export_json($llvm, $profdata, $ignore, \@binaries);
    return (undef, $error, \@warnings) unless $data;
    my ($lcov, $lcov_error) = llvm_cov($llvm, 'export', '-format=lcov', object_args(@binaries), "-instr-profile=$profdata",
        ($ignore ne '' ? "-ignore-filename-regex=$ignore" : ()));
    return (undef, $lcov_error) unless defined $lcov;
    my $parsed = parse_lcov($lcov, $llvm);
    my @files;
    for my $f (sort { $a->{filename} cmp $b->{filename} } @{ $data->{data}[0]{files} // [] }) {
        my $p = $parsed->{ $f->{filename} } // { lines => {}, functions => [] };
        push @files, { path => $f->{filename}, summary => summary_of($f->{summary}),
            uncovered => uncovered_ranges($p->{lines}), functions => $p->{functions} };
    }
    push @warnings, llvm_cov_warning($said) // ();
    return ({ summary => summary_of($data->{data}[0]{totals}), files => \@files, profdata => $profdata, binaries => \@binaries,
        warning => @warnings ? join('; ', @warnings) : undef }, undef, \@warnings);
}

sub human_size {
    my ($n) = @_;
    return $n >= 1048576 ? sprintf('%.0f MB', $n / 1048576) : $n >= 1024 ? sprintf('%.0f KB', $n / 1024) : "$n bytes";
}

sub to_json {
    my ($r) = @_;
    return 'null' unless $r;
    my $summary = 'null';
    if ($r->{summary}) {
        $summary = '{' . join(',', map {
            my $k = $r->{summary}{$_};
            "\"$_\":{\"count\":$k->{count},\"covered\":$k->{covered},\"percent\":$k->{percent}}"
        } qw(lines functions regions branches)) . '}';
    }
    return '{' . join(',',
        '"dir":' . json_string($r->{dir}),
        '"profiles":[' . join(',', map { json_string($_) } @{ $r->{profiles} }) . ']',
        '"profdata":' . (defined $r->{profdata} ? json_string($r->{profdata}) : 'null'),
        '"continuous":' . ($r->{continuous} ? 'true' : 'false'),
        '"complete":' . ($r->{complete} ? 'true' : 'false'),
        '"error":' . (defined $r->{error} ? json_string($r->{error}) : 'null'),
        '"warning":' . (defined $r->{warning} ? json_string($r->{warning}) : 'null'),
        '"summary":' . $summary,
    ) . '}';
}

# What a run says about its coverage on standard error, after its exit status.
sub report_text {
    my ($r) = @_;
    return '' unless $r;
    my $text = '';
    $text .= "qnx-mac: coverage: warning: $r->{warning}\n" if defined $r->{warning};
    $text .= "qnx-mac: coverage: $r->{error}\n" if defined $r->{error};
    if (my $s = $r->{summary}) {
        my ($l, $f) = @$s{qw(lines functions)};
        $text .= sprintf("qnx-mac: coverage: %s%% of %d lines, %d of %d functions%s; qnx-mac coverage report %s for the details\n",
            $l->{percent}, $l->{count}, $f->{covered}, $f->{count},
            @{ $r->{profiles} } ? '' : ' (the directory\'s earlier runs)', shell_word($r->{dir}));
    }
    return $text;
}

sub shell_word {
    my ($s) = @_;
    return $s if $s =~ m{\A[A-Za-z0-9_./+:-]+\z};
    $s =~ s/'/'\\''/g;
    return "'$s'";
}

1;
