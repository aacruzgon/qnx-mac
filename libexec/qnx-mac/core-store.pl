#!/usr/bin/perl
# The work of `qnx-mac core`, on the core store ($QNX_MAC_HOME/cores; see CoreStore.pm).
#
# Usage: core-store.pl list <store> <json 0|1>
#        core-store.pl rm <store> <json 0|1> (<id>... | --all)
#        core-store.pl export <store> <id> <directory>
#        core-store.pl add <store> <core file> <name> <pid or ""> <path on QNX>   (core pull)
#        core-store.pl debug-args <store> <id> [<program> | --fallback <program>]
#            prints qnx-mac debug's arguments for a kept core, each followed by a NUL: --core <core>,
#            --file <file> for each kept library, and the binary that crashed, or <program> instead,
#            which must be given for a core pulled from QNX, which has no kept binary. A
#            --fallback program is used only for such a core (bin/qnx-gdb, for an editor).
#        core-store.pl show <store> <json 0|1> <max frames> <qnx-mac> [--force] (<id> [<program>] | <core file> <program>)
#            what crashed and where, from GDB/MI through qnx-mac debug --interpreter mi2
# An id is a kept core's id, a unique prefix of one, or "latest" for the newest.
# Exit status: 0, 1 for a bad id or bad arguments, 126 when the work couldn't be done (show: when
# qnx-mac debug couldn't open the core).
use strict;
use warnings;
use File::Basename ();
use lib File::Basename::dirname(__FILE__);
use File::Copy ();
use File::Path ();
use JSON::PP ();
use File::Temp ();
use IPC::Open3 ();
use Symbol ();
use CoreStore qw(to_json);
use RunResult qw(json_string);

my ($command, @args) = @ARGV;
$command //= '';
my $json = 0;

# Ends with a message: status 1 for a bad id or arguments, 126 for the rest.
sub fail {
    my ($status, $message) = @_;
    $message =~ s/\s+\z//;
    $message =~ s/\Aqnx-mac: //;
    if ($json) {
        print to_json(CoreStore::obj(ok => JSON::PP::false(), error => $message)), "\n";
    } else {
        print STDERR "qnx-mac: $message\n";
    }
    exit $status;
}

sub bad_id { my ($error) = @_; fail(($error =~ /\A(?:no |ambiguous)/ ? 1 : 126), $error) }

sub open_store {
    my ($dir) = @_;
    my $store = eval { CoreStore->new($dir) } or fail(126, $@);
    return $store;
}

sub resolve {
    my ($store, $id) = @_;
    my $entry = eval { $store->resolve($id) } or bad_id($@);
    return $entry;
}

sub str { CoreStore::str(@_) }

if ($command eq 'list') {
    my ($dir);
    ($dir, $json) = @args;
    my $store = open_store($dir);
    my @entries = $store->entries;
    my $total = 0;
    $total += $_->{size} = CoreStore::entry_bytes($_) for @entries;
    if ($json) {
        print to_json(CoreStore::obj(
            ok => JSON::PP::true(),
            cores => [map {
                CoreStore::obj(id => str($_->{id}), created => $_->{created}, program => $_->{program},
                    signal => $_->{signal}, bytes => $_->{bytes}, vm => $_->{vm}, pid => CoreStore::pid_number($_->{pid}),
                    has_binary => defined $_->{program_copy} && -f $_->{program_copy} ? JSON::PP::true() : JSON::PP::false(),
                    core => "$_->{dir}/core",
                    binary => defined $_->{program_copy} && -f $_->{program_copy} ? $_->{program_copy} : undef,
                    files => [grep { -f } @{ $_->{file_copies} || [] }])
            } @entries],
            bytes_total => $total,
            store => $store->dir,
        )), "\n";
    } elsif (!@entries) {
        print STDERR "qnx-mac: no core files are kept (qnx-mac run keeps one when a program crashes)\n";
    } else {
        my @rows = map {
            [$_->{id}, ($_->{created} // '') =~ s/T/ /r =~ s/[+-]\d{4}\z//r, $_->{signal} // '-',
             CoreStore::human_size($_->{bytes} // 0), $_->{program} // "$_->{name} (pulled from QNX)"]
        } @entries;
        my @width = (2, 7, 6, 4);
        for my $row (@rows) {
            for my $i (0 .. 3) { $width[$i] = length $row->[$i] if length $row->[$i] > $width[$i] }
        }
        my $format = join('  ', map { "%-${_}s" } @width) . "  %s\n";
        printf $format, 'ID', 'CREATED', 'SIGNAL', 'SIZE', 'PROGRAM';
        printf $format, @$_ for @rows;
        printf "%d core file%s, %s, in %s\n", scalar @entries, @entries == 1 ? '' : 's',
            CoreStore::human_size($total), $store->dir;
    }
    exit 0;
}

if ($command eq 'rm') {
    my ($dir, @ids);
    ($dir, $json, @ids) = @args;
    my $store = open_store($dir);
    my @removed = $store->locked(sub {
        my @entries;
        if (@ids == 1 && $ids[0] eq '--all') {
            @entries = $store->entries;
        } else {
            # Every id is checked before anything is removed.
            my %seen;
            @entries = grep { !$seen{$_->{id}}++ } map { resolve($store, $_) } @ids;
        }
        for my $entry (@entries) {
            eval { $store->remove($entry); 1 } or fail(126, $@);
        }
        return map { $_->{id} } @entries;
    });
    if ($json) {
        print to_json(CoreStore::obj(ok => JSON::PP::true(), removed => [map { str($_) } @removed])), "\n";
    } else {
        print STDERR "qnx-mac: removed $_\n" for @removed;
        print STDERR "qnx-mac: no core files are kept\n" unless @removed;
    }
    exit 0;
}

if ($command eq 'export') {
    my ($dir, $id, $target) = @args;
    my $store = open_store($dir);
    my $entry = resolve($store, $id);
    fail(1, "$target isn't a directory") if -e $target && !-d $target;
    my $out = "$target/$entry->{id}";
    fail(1, "$out exists already; remove it or export somewhere else") if -e $out || -l $out;
    File::Path::make_path($target, { error => \my $errors });
    fail(126, "couldn't create $target") unless -d $target;
    mkdir($out, 0700) or fail(126, "couldn't create $out: $!");
    my @copied;
    for my $file ('core', 'info.json', map { "program/$_" } list_dir("$entry->{dir}/program")) {
        next unless -f "$entry->{dir}/$file";
        mkdir("$out/program", 0700) if $file =~ m{\Aprogram/} && !-d "$out/program";
        File::Copy::copy("$entry->{dir}/$file", "$out/$file") or fail(126, "couldn't copy $file to $out: $!");
        chmod((stat "$entry->{dir}/$file")[2] & 07777, "$out/$file");
        push @copied, $file;
    }
    print "$out\n";
    print STDERR "qnx-mac: exported $entry->{id} to $out: it holds the crashed process's memory, so share it with care\n";
    exit 0;
}

if ($command eq 'add') {
    my ($dir, $core, $name, $pid, $qnx_path) = @args;
    my $store = open_store($dir);
    my $added = eval {
        $store->add(core => $core, name => $name, pid => ($pid eq '' ? undef : $pid), vm => 'persistent',
            qnx_path => $qnx_path);
    } or fail(126, $@);
    print to_json(CoreStore::obj(id => str($added->{id}), qnx_path => $qnx_path, bytes => $added->{bytes})), "\n";
    exit 0;
}

if ($command eq 'debug-args') {
    my ($dir, $id, $program, $fallback) = @args;
    my $store = open_store($dir);
    my $entry = resolve($store, $id);
    if (defined $program && $program eq '--fallback') {
        $program = defined $entry->{program_copy} && -f $entry->{program_copy} ? undef : $fallback;
    }
    print join("\0", debug_args($entry, $program)), "\0";
    exit 0;
}

if ($command eq 'show') {
    my ($dir, $max, $qnx_mac, @rest);
    ($dir, $json, $max, $qnx_mac, @rest) = @args;
    my @force = @rest && $rest[0] eq '--force' ? (shift @rest) : ();
    my ($target, $program) = @rest;
    my ($entry, @debug);
    # A path has a slash (./core); anything else is an id, even if a file of that name is here.
    if (index($target, '/') >= 0) {
        fail(1, "no core file at $target") unless -f $target;
        fail(1, "a core file needs its program: qnx-mac core show $target <program>") unless defined $program;
        @debug = ('--core', $target, $program);
    } else {
        $entry = resolve(open_store($dir), $target);
        @debug = debug_args($entry, $program);
    }
    show($entry, $max, $qnx_mac, @force, @debug);
}

fail(1, "usage: core-store.pl list|rm|export|add|debug-args|show ...");

sub list_dir {
    my ($dir) = @_;
    opendir(my $d, $dir) or return ();
    my @names = sort grep { !/\A\./ } readdir $d;
    closedir $d;
    return @names;
}

# qnx-mac debug's arguments for a kept core.
sub debug_args {
    my ($entry, $program) = @_;
    my @args = ('--core', "$entry->{dir}/core");
    if (defined $program) {
        return (@args, $program);
    }
    if (!defined $entry->{program_copy} || !-f $entry->{program_copy}) {
        fail(1, "$entry->{id} was pulled from QNX, so the binary that crashed wasn't kept: give it after the id"
            . " (qnx-mac core debug $entry->{id} <program>); its build ID is checked against the core's");
    }
    push @args, map { ('--file', $_) } grep { -f } @{ $entry->{file_copies} || [] };
    return (@args, $entry->{program_copy});
}

# ------------------------------------------------------------------------------------------------ show

# GDB/MI's values: a C string, a tuple {name=value,...} (a hash, with its keys' order in {-order}) or
# a list [value,...] or [name=value,...] (an array of values).
sub mi_cstring {
    my ($s) = @_;
    $$s =~ /\G"/gc or die "expected a string\n";
    my $out = '';
    while (1) {
        if ($$s =~ /\G([^"\\]+)/gc) { $out .= $1 }
        elsif ($$s =~ /\G\\([0-7]{1,3})/gc) { $out .= chr(oct $1) }
        elsif ($$s =~ /\G\\(.)/gcs) { $out .= { n => "\n", t => "\t", r => "\r", e => "\e" }->{$1} // $1 }
        elsif ($$s =~ /\G"/gc) { return $out }
        else { die "unterminated string\n" }
    }
}
sub mi_value {
    my ($s) = @_;
    return mi_cstring($s) if $$s =~ /\G(?=")/gc;
    if ($$s =~ /\G\{/gc) {
        my %tuple;
        return \%tuple if $$s =~ /\G\}/gc;
        while (1) {
            $$s =~ /\G([\w-]+)=/gc or die "expected a name\n";
            my $name = $1;
            $tuple{$name} = mi_value($s);
            next if $$s =~ /\G,/gc;
            $$s =~ /\G\}/gc or die "expected }\n";
            return \%tuple;
        }
    }
    if ($$s =~ /\G\[/gc) {
        my @list;
        return \@list if $$s =~ /\G\]/gc;
        while (1) {
            $$s =~ /\G[\w-]+=/gc;    # a list of results: the names repeat, the values matter
            push @list, mi_value($s);
            next if $$s =~ /\G,/gc;
            $$s =~ /\G\]/gc or die "expected ]\n";
            return \@list;
        }
    }
    die "unexpected MI text\n";
}
# The results of a ^done record, as a hash.
sub mi_results {
    my ($text) = @_;
    my %results;
    pos($text) = 0;
    while ($text =~ /\G,([\w-]+)=/gc) {
        my $name = $1;
        $results{$name} = mi_value(\$text);
    }
    return \%results;
}

my ($mi_in, $mi_out, $mi_pid, @console, $exited);

# Reads GDB's records up to its next prompt. Returns the result record's class and results.
sub mi_read {
    my ($class, $results, $message);
    while (defined(my $line = <$mi_out>)) {
        $line =~ s/\r?\n\z//;
        return ($class, $results, $message) if $line eq '(gdb)' || $line eq '(gdb) ';
        if ($line =~ /\A~(".*")\z/) {
            my $text = $1;
            push @console, eval { mi_cstring(\$text) } // '';
        } elsif ($line =~ /\A\^(done|error|exit)(.*)\z/) {
            $class = $1;
            $results = eval { mi_results($2) } || {};
            $message = $results->{msg};
            return ($class, $results, $message) if $class eq 'exit';
        }
    }
    $exited = 1;
    return ($class, $results, $message);
}

sub mi_command {
    my ($line) = @_;
    return ('error', {}, 'GDB has exited') if $exited;
    print $mi_in "$line\n";
    return mi_read();
}

sub show {
    my ($entry, $max, $qnx_mac, @debug) = @_;
    my $errors = File::Temp->new;
    my $check = File::Temp->new;
    local $ENV{QNX_MAC_DEBUG_CORE_CHECK_FILE} = $check->filename;
    $mi_out = Symbol::gensym();
    open(my $err, '>', $errors->filename) or fail(126, "can't write a temporary file: $!");
    $mi_pid = eval { IPC::Open3::open3($mi_in, $mi_out, '>&' . fileno($err), $qnx_mac, 'debug', '--interpreter', 'mi2', @debug) }
        or fail(126, "couldn't run qnx-mac debug: $@");
    close $err;
    $mi_in->autoflush(1);
    mi_read();
    my ($class, $info) = mi_command('-thread-info');
    my @threads;
    my $faulting;
    if (($class // '') eq 'done') {
        $faulting = $info->{'current-thread-id'};
        for my $thread (@{ $info->{threads} || [] }) {
            my ($c, $frames) = mi_command("-stack-list-frames --thread $thread->{id} 0 $max");
            my @frames = ($c // '') eq 'done' ? @{ $frames->{stack} || [] } : ();
            my @args;
            if (!$json) {
                my ($a, $arguments) = mi_command("-stack-list-arguments --thread $thread->{id} 2 0 " . ($max - 1));
                @args = ($a // '') eq 'done' ? @{ $arguments->{'stack-args'} || [] } : ();
            }
            my $more = @frames > $max;
            splice(@frames, $max) if $more;
            push @threads, { id => $thread->{id}, name => $thread->{name}, frames => \@frames, args => \@args, more => $more };
        }
    }
    mi_command('-gdb-exit') unless $exited;
    close $mi_in;
    waitpid($mi_pid, 0);
    my $status = $? >> 8;
    my @stderr = do { open(my $f, '<', $errors->filename); <$f> };
    chomp @stderr;
    if (!@threads) {
        my @messages = grep { /\S/ } @stderr;
        my $why = @messages ? $messages[-1] : "GDB found no threads in the core file (status $status)";
        fail($status == 1 ? 1 : 126, $why);
    }
    my $match = do { open(my $f, '<', $check->filename); my $l = <$f>; chomp $l if defined $l; $l } // '';
    my ($signal) = map { /Program terminated with signal (SIG\w+)/ ? $1 : () } @console;
    my ($exe) = map { /Core was generated by `(.*)'/ ? $1 : () } @console;
    my @warnings = ((map { s/\Aqnx-mac: warning: //r } grep { /\Aqnx-mac: warning: / } @stderr),
        (map { s/\s+\z//r } grep { /\Awarning: / } @console));
    # A backtrace that can't help: no source lines anywhere, or no function names where it crashed.
    my @all = map { @{ $_->{frames} } } @threads;
    my ($crashed) = grep { defined $faulting && $_->{id} eq $faulting } @threads;
    if (@all && !grep { defined $_->{file} } @all) {
        push @warnings, 'no frame has a source file and line: build the program with -g, and don\'t strip it, to see them';
    }
    if ($crashed && @{ $crashed->{frames} } && !grep { defined $_->{func} && $_->{func} ne '??' } @{ $crashed->{frames} }) {
        push @warnings, "the frames of the thread that crashed have no function names: the binary is stripped, or isn't the one that crashed";
    }
    my %seen;
    @warnings = grep { !$seen{$_}++ } @warnings;
    my $binary = $debug[-1];
    $signal //= $entry->{signal} if $entry;
    if ($json) {
        print to_json(CoreStore::obj(
            ok => JSON::PP::true(),
            id => str($entry ? $entry->{id} : undef),
            core => $debug[1],
            program => $entry ? $entry->{program} // $binary : $binary,
            binary => $binary,
            signal => $signal,
            pid => $entry ? $entry->{pid} : undef,
            args => $entry ? [map { str($_) } @{ $entry->{args} || [] }] : undef,
            qnx_command => $exe,
            build_id_match => $match eq 'match' ? JSON::PP::true() : $match eq 'mismatch' ? JSON::PP::false() : undef,
            faulting_thread => defined $faulting ? $faulting + 0 : undef,
            threads => [map {
                my $t = $_;
                CoreStore::obj(id => $t->{id} + 0, name => $t->{name},
                    frames => [map { frame_json($_) } @{ $t->{frames} }],
                    more_frames => $t->{more} ? JSON::PP::true() : JSON::PP::false(),
                    ubsan_check => ubsan_check($t->{frames}))
            } @threads],
            warnings => [@warnings],
        )), "\n";
    } else {
        if ($entry) {
            print "core $entry->{id}: ", join(' ', $entry->{program} // $entry->{name}, @{ $entry->{args} || [] }), "\n";
            printf "  %s, process %s on QNX, %s VM, %s, %s\n", $signal // 'no signal recorded', $entry->{pid} // '?',
                $entry->{vm} // '?', ($entry->{created} // '') =~ s/T/ /r =~ s/[+-]\d{4}\z//r, CoreStore::human_size($entry->{bytes} // 0);
            print "  binary: $binary\n";
        } else {
            print "core $debug[1]: ", $exe // '?', "\n  ", $signal // 'no signal recorded', "\n  binary: $binary\n";
        }
        print "  warning: $_\n" for @warnings;
        for my $t (@threads) {
            my %args = map { ($_->{level} => $_->{args}) } @{ $t->{args} };
            print "\nThread $t->{id}", (defined $t->{name} ? " \"$t->{name}\"" : ''),
                (defined $faulting && $t->{id} eq $faulting ? ' (the one that crashed)' : ''), ":\n";
            my $check = ubsan_check($t->{frames});
            print "  UBSan's check that trapped: $check\n" if defined $check;
            for my $f (@{ $t->{frames} }) {
                my $args = join(', ', map { defined $_->{value} ? "$_->{name}=$_->{value}" : $_->{name} } @{ $args{$f->{level}} || [] });
                printf "  #%-2s %s %s (%s)%s\n", $f->{level}, $f->{addr} // '', $f->{func} // '??', $args,
                    defined $f->{file} ? " at $f->{file}:$f->{line}" : defined $f->{from} ? " from $f->{from}" : '';
            }
            print "  (more frames: qnx-mac core show --max-frames)\n" if $t->{more};
        }
    }
    exit 0;
}

# The UBSan check that trapped in a thread, built with -fsanitize-trap: Clang names it in the debug
# information as a function of its own, __clang_trap_msg$Undefined Behavior Sanitizer$<check>, which
# GDB shows as the innermost frame. Clang gives both shift checks (shift-base and shift-exponent) one
# trap and the exponent's words, so that one is named for both. Usage: ubsan_check(<frames>)
sub ubsan_check {
    my ($frames) = @_;
    for my $f (@$frames) {
        next unless ($f->{func} // '') =~ /\A__clang_trap_msg\$Undefined Behavior Sanitizer\$(.+)\z/s;
        my $check = $1;
        return $check eq 'Shift exponent is too large for the type'
            ? 'Shift out of bounds: an exponent too large or negative, or a set bit shifted out of a signed base' : $check;
    }
    return undef;
}

sub frame_json {
    my ($f) = @_;
    return CoreStore::obj(
        level => $f->{level} + 0,
        function => $f->{func},
        file => $f->{file},
        line => defined $f->{line} ? $f->{line} + 0 : undef,
        address => $f->{addr},
        library => $f->{from},
    );
}
