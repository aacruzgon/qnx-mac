# The core store: core files that crashes left, kept on the Mac with the binaries that crashed, for
# `qnx-mac run` (vm-run.pl and watch-console.pl add to it) and `qnx-mac core` (core-store.pl).
#
# $QNX_MAC_HOME/cores/<id>/, mode 700, where <id> is <program>-<YYYYMMDD-HHMMSS>-<pid>:
#   core        the core file
#   program/    the program and its --file files as they ran (copies); missing for a core pulled from QNX
#   info.json   what was run and found
# The store is outside every project, so that a core (a process's memory) never ends up in a
# repository by accident. Retention keeps the QNX_MAC_CORE_KEEP newest entries (20) and at most
# QNX_MAC_CORE_MAX_MB megabytes in all (1024), checked each time one is added; the newest is always
# kept. A lock file in the store serializes changes, since runs in the persistent VM go at once.
package CoreStore;
use strict;
use warnings;
use Exporter 'import';
use Fcntl qw(:flock);
use File::Copy ();
use File::Path ();
use JSON::PP ();
use POSIX ();
use Time::HiRes ();
use RunResult qw(json_string);
our @EXPORT_OK = qw(dumper_status to_json);

# The signals for which QNX's dumper writes a core file, as the shell's status (128 + QNX's number):
# SIGQUIT 3, SIGILL 4, SIGTRAP 5, SIGABRT 6, SIGEMT 7, SIGFPE 8, SIGBUS 10, SIGSEGV 11, SIGSYS 12,
# SIGXCPU 30.
my %dumper_signals = map { ($_ + 128) => 1 } (3, 4, 5, 6, 7, 8, 10, 11, 12, 30);
sub dumper_status { return defined $_[0] && $dumper_signals{$_[0]} }

# The statuses as a pattern for QNX's shell (case), for the one-shot run script.
sub dumper_case_pattern { return join('|', sort { $a <=> $b } keys %dumper_signals) }

# Where dumper writes the core of a program run as root (bin/qnx-mac's VM_CORE_DIR).
our $qnx_dir = '/data/var/dumper';

# JSON for a value: a string (bytes, as RunResult escapes them), a number (a reference to a
# number's text, or a plain number), undef (null), an array reference, or an object as a reference to
# a list of key-value pairs, so that the keys keep their order. JSON::PP's booleans become true or
# false.
sub to_json {
    my ($value) = @_;
    return 'null' unless defined $value;
    return $value ? 'true' : 'false' if JSON::PP::is_bool($value);
    my $type = ref $value;
    return ${$value} if $type eq 'SCALAR';
    return '[' . join(',', map { to_json($_) } @$value) . ']' if $type eq 'ARRAY';
    if ($type eq 'CoreStore::Pairs') {
        my @pairs = @$value;
        my @out;
        while (@pairs) {
            my ($k, $v) = splice(@pairs, 0, 2);
            push @out, json_string($k) . ':' . to_json($v);
        }
        return '{' . join(',', @out) . '}';
    }
    return $value =~ /\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?\z/ ? $value : json_string($value);
}

# An object for to_json, with its keys in the order given: obj(key => value, ...).
sub obj { return bless [@_], 'CoreStore::Pairs' }

# A string that to_json writes as a string, even if it looks like a number (an id, a build ID).
sub str { my ($s) = @_; return defined $s ? \json_string($s) : undef }

# Reads a JSON file as UTF-8, with strings turned back into bytes, so that to_json writes them as
# they were. Returns undef if it can't be read.
sub read_json {
    my ($path) = @_;
    open(my $f, '<:raw', $path) or return undef;
    local $/;
    my $text = <$f>;
    close $f;
    my $value = eval { JSON::PP->new->utf8->decode($text) } or return undef;
    return _bytes($value);
}
sub _bytes {
    my ($v) = @_;
    if (ref $v eq 'HASH') { $v->{$_} = _bytes($v->{$_}) for keys %$v; return $v }
    if (ref $v eq 'ARRAY') { $_ = _bytes($_) for @$v; return $v }
    return $v if !defined $v || ref $v;
    my $copy = $v;
    utf8::encode($copy) if utf8::is_utf8($copy);
    return $copy;
}

# The GNU build ID of an ELF file, as llvm-readelf prints it, or undef. Usage: build_id(<file>)
sub build_id {
    my ($file) = @_;
    my $llvm = $ENV{QNX_MAC_LLVM} // '/opt/homebrew/opt/llvm';
    # The path is absolute, so it can't be taken for an option.
    open(my $p, '-|', "$llvm/bin/llvm-readelf", '-n', $file) or return undef;
    my $id;
    while (<$p>) { $id = $1 if /Build ID:\s*([0-9a-f]+)/ }
    close $p;
    return $id;
}

# The retention limits, from the environment.
sub keep_count {
    my $n = $ENV{QNX_MAC_CORE_KEEP} // '';
    return $n =~ /\A[0-9]+\z/ && $n > 0 ? $n + 0 : 20;
}
sub max_bytes {
    my $mb = $ENV{QNX_MAC_CORE_MAX_MB} // '';
    return $mb =~ /\A[0-9]+(?:\.[0-9]+)?\z/ && $mb > 0 ? int($mb * 1048576) : 1024 * 1048576;
}

# An open store: new(<directory>) makes it if needed, mode 700.
sub new {
    my ($class, $dir) = @_;
    if (!-d $dir) {
        File::Path::make_path($dir, { mode => 0700, error => \my $errors });
        die "qnx-mac: couldn't create the core store $dir: " . _path_error($errors) . "\n" unless -d $dir;
    }
    chmod 0700, $dir;
    return bless { dir => $dir }, $class;
}
sub _path_error {
    my ($errors) = @_;
    for my $e (@{ $errors || [] }) { my ($file, $message) = %$e; return $message }
    return $!;
}

sub dir { return $_[0]{dir} }

# Runs <code> holding the store's lock.
sub locked {
    my ($self, $code) = @_;
    open(my $lock, '>>', "$self->{dir}/.lock") or die "qnx-mac: can't write $self->{dir}/.lock: $!\n";
    flock($lock, LOCK_EX) or die "qnx-mac: can't lock $self->{dir}/.lock: $!\n";
    my @result = $code->();
    close $lock;
    return wantarray ? @result : $result[0];
}

# The entries, newest first, each the info.json read back (with its directory as {dir}). An entry
# without a readable info.json (being written, or damaged) is skipped.
sub entries {
    my ($self) = @_;
    opendir(my $d, $self->{dir}) or return ();
    my @entries;
    for my $id (readdir $d) {
        next if $id =~ /\A\./ || !-d "$self->{dir}/$id";
        my $info = read_json("$self->{dir}/$id/info.json") or next;
        next unless ref $info eq 'HASH';
        $info->{id} = $id;
        $info->{dir} = "$self->{dir}/$id";
        push @entries, $info;
    }
    closedir $d;
    return sort { ($b->{created_epoch} // 0) <=> ($a->{created_epoch} // 0) || $b->{id} cmp $a->{id} } @entries;
}

# The bytes an entry takes: its core and its kept binaries.
sub entry_bytes {
    my ($entry) = @_;
    my $total = -s "$entry->{dir}/core" // 0;
    if (opendir(my $d, "$entry->{dir}/program")) {
        $total += -s "$entry->{dir}/program/$_" // 0 for grep { -f "$entry->{dir}/program/$_" } readdir $d;
        closedir $d;
    }
    return $total;
}

# The entry an id names: the newest for "latest", the entry with that id, or the only one whose id
# starts with it, as git takes an abbreviated commit. Dies with a message for a bad id; the message
# starts with "no " or "ambiguous", which core-store.pl turns into exit status 1.
sub resolve {
    my ($self, $id) = @_;
    my @entries = $self->entries;
    die "no core files are kept (qnx-mac run keeps one when a program crashes)\n" unless @entries;
    return $entries[0] if $id eq 'latest';
    my ($exact) = grep { $_->{id} eq $id } @entries;
    return $exact if $exact;
    my @matches = grep { index($_->{id}, $id) == 0 } @entries;
    return $matches[0] if @matches == 1;
    die "no kept core file has the id $id; qnx-mac core list shows them\n" unless @matches;
    die "ambiguous core id $id: it starts " . join(', ', map { $_->{id} } @matches[0 .. ($#matches < 4 ? $#matches : 4)])
        . (@matches > 5 ? ', ...' : '') . "\n";
}

# A process id as a number, or undef for anything that isn't one (QNX's are below 2^31): a pulled
# file's name may hold leading zeros or more digits. Usage: pid_number(<text>)
sub pid_number {
    my ($pid) = @_;
    return undef unless defined $pid && $pid =~ /\A[0-9]{1,10}\z/ && $pid <= 2147483647;
    return $pid + 0;
}

# The program's name as an id starts: at most 100 bytes, cut at a character, so that the id stays well
# within macOS's 255 bytes for a file name, whatever the name (info.json keeps it whole).
sub id_name {
    my ($name) = @_;
    return $name if length $name <= 100;
    my $cut = substr($name, 0, 100);
    # A UTF-8 character cut in two loses its start too.
    $cut =~ s/[\xc0-\xff][\x80-\xbf]*\z// if $cut =~ /[\x80-\xff]\z/;
    return $cut;
}

# Adds a core file. Arguments, as a hash:
#   core       the core file, moved into the store
#   name       the program's name on QNX
#   pid        its process id on QNX, or undef (a core pulled from QNX that dumper named without one)
#   exit_code, signal, vm ("persistent" or "one-shot"), qnx_path
#   run        the run's description file (bin/qnx-mac's core_run_file: NUL-separated program path,
#              count of --file files, their paths, then the arguments), or undef for a pulled core
#   copies     the directory holding the program and its files as they ran, named as on QNX
# Returns a hash: id, path, bytes, build_id. Dies with a message if the store can't take it.
sub add {
    my ($self, %a) = @_;
    my ($program, @files, @args);
    if (defined $a{run} && open(my $r, '<:raw', $a{run})) {
        local $/;
        my @fields = split /\0/, <$r>, -1;
        close $r;
        pop @fields if @fields && $fields[-1] eq '';
        $program = shift @fields;
        my $count = shift(@fields) // 0;
        @files = splice(@fields, 0, $count);
        @args = @fields;
    }
    my $now = Time::HiRes::time();
    my $stamp = POSIX::strftime('%Y%m%d-%H%M%S', localtime $now);
    my $short = id_name($a{name});
    $a{pid} = pid_number($a{pid});
    return $self->locked(sub {
        my $base = defined $a{pid} ? "$short-$stamp-$a{pid}" : "$short-$stamp";
        my ($id, $dir) = ($base);
        for my $n (1 .. 100) {
            $id = $n == 1 ? $base : "$base-$n";
            $dir = "$self->{dir}/$id";
            last if mkdir($dir, 0700);
            die "qnx-mac: couldn't create $dir: $!\n" unless $!{EEXIST};
        }
        my $ok = eval {
            File::Copy::move($a{core}, "$dir/core") or die "qnx-mac: couldn't move the core file into $dir: $!\n";
            chmod 0600, "$dir/core";
            my ($program_copy, @file_copies);
            if (defined $program && defined $a{copies}) {
                mkdir("$dir/program", 0700) or die "qnx-mac: couldn't create $dir/program: $!\n";
                for my $path ($program, @files) {
                    my $base_name = (split m{/}, $path)[-1];
                    File::Copy::copy("$a{copies}/$base_name", "$dir/program/$base_name")
                        or die "qnx-mac: couldn't keep a copy of $base_name in $dir/program: $!\n";
                    chmod 0700, "$dir/program/$base_name";
                    if (defined $program_copy) { push @file_copies, "$dir/program/$base_name" }
                    else { $program_copy = "$dir/program/$base_name" }
                }
            }
            my $bytes = -s "$dir/core";
            my $build_id = defined $program_copy ? build_id($program_copy) : undef;
            my $info = obj(
                id => str($id),
                created => POSIX::strftime('%Y-%m-%dT%H:%M:%S%z', localtime $now),
                created_epoch => \sprintf('%.6f', $now),
                program => $program,
                name => str($a{name}),
                program_copy => $program_copy,
                files => [@files],
                file_copies => [@file_copies],
                args => [map { str($_) } @args],
                signal => $a{signal},
                exit_code => $a{exit_code},
                pid => $a{pid},
                vm => $a{vm},
                qnx_path => $a{qnx_path},
                bytes => $bytes,
                build_id => str($build_id),
            );
            open(my $f, '>:raw', "$dir/info.json.tmp") or die "qnx-mac: can't write $dir/info.json: $!\n";
            print $f to_json($info), "\n" or die "qnx-mac: can't write $dir/info.json: $!\n";
            close $f or die "qnx-mac: can't write $dir/info.json: $!\n";
            chmod 0600, "$dir/info.json.tmp";
            rename("$dir/info.json.tmp", "$dir/info.json") or die "qnx-mac: can't write $dir/info.json: $!\n";
            $self->{added} = { id => $id, path => "$dir/core", bytes => $bytes, build_id => $build_id };
            1;
        };
        if (!$ok) {
            my $error = $@;
            File::Path::remove_tree($dir);
            die $error;
        }
        $self->retain($id);
        return $self->{added};
    });
}

# Removes the oldest entries beyond the limits, never <keep>: going from the newest, the first entry
# that would pass the count or the size is removed, and so is every entry older than it, even one
# small enough to fit. Call with the lock held.
sub retain {
    my ($self, $keep) = @_;
    my ($count, $bytes, $limit, $max, $full) = (0, 0, keep_count(), max_bytes(), 0);
    for my $entry ($self->entries) {
        my $size = entry_bytes($entry);
        if ($entry->{id} ne $keep && ($full || $count >= $limit || $bytes + $size > $max)) {
            $full = 1;
            File::Path::remove_tree($entry->{dir});
            next;
        }
        $count++;
        $bytes += $size;
    }
}

# Removes an entry. Call with the lock held.
sub remove {
    my ($self, $entry) = @_;
    File::Path::remove_tree($entry->{dir}, { error => \my $errors });
    die "qnx-mac: couldn't remove $entry->{dir}: " . _path_error($errors) . "\n" if -e $entry->{dir};
}

# A size for people: 3.2 MB, 640 KB.
sub human_size {
    my ($bytes) = @_;
    return sprintf('%.1f MB', $bytes / 1048576) if $bytes >= 1048576;
    return sprintf('%.0f KB', $bytes / 1024) if $bytes >= 1024;
    return "$bytes bytes";
}

# What a run prints about its core, on standard error, after its status line. Usage:
# run_report_text(<core result from run_core>)
sub run_report_text {
    my ($core) = @_;
    return '' unless $core;
    if (defined $core->{id}) {
        return sprintf("qnx-mac: core file kept as %s (%s): qnx-mac core show %s\n",
            $core->{id}, human_size($core->{bytes}), $core->{id});
    }
    return '' if ($core->{skipped} // '') eq '--no-core';
    return "qnx-mac: the crash wrote a core file, but it wasn't kept: $core->{skipped}\n";
}

# The run result's "core" field. Usage: run_core_json(<core result, or undef>)
sub run_core_json {
    my ($core) = @_;
    return 'null' unless $core;
    return to_json(obj(
        id => str($core->{id}),
        path => $core->{id} ? $core->{path} : undef,
        bytes => $core->{bytes},
        pid => $core->{pid},
        build_id => str($core->{build_id}),
        skipped => $core->{skipped},
    ));
}

# The run's settings, from qnx-mac run: the store (empty with --no-core) and the run's description.
sub run_settings {
    return ($ENV{QNX_MAC_RUN_CORE_STORE} // '', $ENV{QNX_MAC_CORE_RUN});
}

# The program's name on QNX, from the run's description (core_run_file in bin/qnx-mac), or undef.
sub run_name {
    my ($run) = @_;
    return undef unless defined $run && open(my $r, '<:raw', $run);
    local $/ = "\0";
    my $program = <$r>;
    close $r;
    return undef unless defined $program;
    chomp $program;
    return (split m{/}, $program)[-1];
}

# Keeps a core a run found. Returns the core result for the run's report, with skipped set if it
# couldn't be kept. Usage: keep_run_core(%add arguments)
sub keep_run_core {
    my (%a) = @_;
    my ($store_dir, $run) = run_settings();
    my $result = { pid => $a{pid}, bytes => -s $a{core} };
    my $added = eval { CoreStore->new($store_dir)->add(%a, run => $run) };
    if ($added) {
        $result->{$_} = $added->{$_} for qw(id path bytes build_id);
    } else {
        (my $error = $@) =~ s/\s+\z//;
        $error =~ s/\Aqnx-mac: //;
        $result->{skipped} = "the core store couldn't take it: $error";
        unlink $a{core};
    }
    return $result;
}

1;
