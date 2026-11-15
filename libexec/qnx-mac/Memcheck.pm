# qnx-mac run --memcheck: the findings of QNX's heap checker, librcheck, read from the events file it
# writes on QNX, and the reports of UBSan's runtime from the program's standard error. Shared by the
# two run back ends (vm-run.pl over SSH, watch-console.pl over the console) and memcheck.pl.
#
# librcheck writes an event stream in the format QNX's IDE reads (docs/design/memcheck.md): an
# APPSTREAM={...} line when a process starts, EV={<seq>,<thread>,<cpu>,<time>,<kind>,<pid>,<fields>}
# lines, each followed by a line "E", and ENDAPPSTREAM={...} when the process exits normally. Kinds:
# LIB (a module loaded or unloaded, with its text address and size), ERR (an error, with librcheck's
# code, the function checked, a stack of return addresses and the block), LEAK (a block nobody points
# to at exit), and, with MALLOC_START_TRACING=1, ALLOC and FREE for every call, which the run's
# script leaves out before the file comes to the Mac (filter_command). The format is the
# IDE's, not documented for other readers, so anything not understood is counted, not fatal.
#
# The settings come from qnx-mac run, in the environment:
#   QNX_MAC_MEMCHECK          report or abort; empty without --memcheck
#   QNX_MAC_MEMCHECK_STACKS   1 with --memcheck-stacks (MALLOC_START_TRACING=1: leaks get stacks)
#   QNX_MAC_MEMCHECK_STATUS   --memcheck-status's status, or empty
#   QNX_MAC_MEMCHECK_LINES    the exact lines librcheck prints on standard error, one per line
#   QNX_MAC_MEMCHECK_MAX      the most bytes of events read
#   QNX_MAC_MEMCHECK_ERROR    why no events can come (a --env MALLOC_FILE of the user's), or empty
#   QNX_MAC_CORE_COPIES       the program and its --file files as they ran (named as on QNX)
#   QNX_MAC_SYSROOT, QNX_MAC_LLVM   the target files (QNX's libraries) and LLVM (llvm-symbolizer)
package Memcheck;
use strict;
use warnings;
no warnings "portable";    # 64-bit addresses in hex
use JSON::PP ();
use RunResult qw(json_string signal_name);
use CoreStore ();

# The most errors and leaks a result lists; the rest are counted in events_omitted.
our $max_listed = 100;
# The most of each a run's text output shows, and the frames per stack.
our $max_shown = 10;
our $max_frames_shown = 8;
# The most bytes of events read by default: what a one-shot run's console carries in about 6 seconds.
our $default_max = 1048576;

sub mode { return $ENV{QNX_MAC_MEMCHECK} // '' }
sub enabled { return mode() ne '' }

# The events' kinds that librcheck writes for every allocation and free with MALLOC_START_TRACING=1:
# a LEAK event carries its own allocation stack, so they aren't needed, and they would fill the file.
our @trace_kinds = qw(ALLOC FREE REALLOC CALLOC);

# A QNX shell command that writes the events file <file> to standard output without the per-call
# events and the "E" lines, at most <max> bytes of it, after a first line with the size the whole
# filtered file has, and removes the file. It exits 3 if there is no file. Usage: filter_command(<file>, <max>)
sub filter_command {
    my ($file, $max) = @_;
    my $kinds = join('|', @trace_kinds);
    return qq~f='$file'; [ -f "\$f" ] || exit 3; ~
        . qq~grep -v -E '^EV=[{][0-9]+,[0-9]+,[0-9]+,0x[0-9a-f]+,($kinds),|^E\$' "\$f" >"\$f.k"; ~
        . qq~echo "\$((\$(wc -c <"\$f.k")))"; head -c $max "\$f.k"; rm -f "\$f" "\$f.k"~;
}

# The end of a one-shot run's script, for the QNX shell, that sends the events file <file> over the
# console once the program has ended, as a core is sent (bin/qnx-mac's oneshot_core_script): without
# the per-call events, at most <max> bytes of it, gzipped and in base64 between
# "<token> memcheck <filtered bytes> <gzipped bytes>" and "<token> memcheck-end", each line of it
# starting with ":", or "<token> memcheck-none" when there is no file. The file goes either way.
# Usage: oneshot_script(<token>, <file>, <max>)
sub oneshot_script {
    my ($token, $file, $max) = @_;
    my $kinds = join('|', @trace_kinds);
    return <<EOS;
if [ -f '$file' ]; then
  grep -v -E '^EV=[{][0-9]+,[0-9]+,[0-9]+,0x[0-9a-f]+,($kinds),|^E\$' '$file' >'$file.k'
  n=\$((\$(wc -c <'$file.k')))
  if head -c $max '$file.k' | gzip -1 -c >'$file.gz'; then
    echo "$token memcheck \$n \$((\$(wc -c <'$file.gz')))"
    base64 <'$file.gz' | sed 's/^/:/'
    echo "$token memcheck-end"
  else
    echo "$token memcheck-failed"
  fi
  rm -f '$file' '$file.k' '$file.gz'
else
  echo "$token memcheck-none"
fi
EOS
}

# ------------------------------------------------------------------------------------------- parsing

# A value in librcheck's syntax: {item,item,...} where an item is key=value or a value, a value is a
# braced list, a "string" or a bare word (0x1f, malloc). Returns { list => [values], keys => {key =>
# value} }, or a string. Dies on text it can't read.
sub parse_value {
    my ($s) = @_;
    if ($$s =~ /\G\{/gc) {
        my $v = { list => [], keys => {} };
        return $v if $$s =~ /\G\}/gc;
        while (1) {
            if ($$s =~ /\G([A-Za-z_][A-Za-z0-9_]*)=/gc) {
                my $key = $1;
                $v->{keys}{$key} = parse_value($s);
            } else {
                push @{ $v->{list} }, parse_value($s);
            }
            next if $$s =~ /\G,/gc;
            return $v if $$s =~ /\G\}/gc;
            die "expected , or }\n";
        }
    }
    if ($$s =~ /\G"((?:[^"\\]|\\.)*)"/gcs) {
        (my $text = $1) =~ s/\\(.)/$1/gs;
        return $text;
    }
    return $1 if $$s =~ /\G([^,{}"=]+)/gc;
    die "unexpected text\n";
}

sub field { my ($v, @path) = @_; for my $k (@path) { return undef unless ref $v eq 'HASH'; $v = $v->{keys}{$k} } return $v }
sub words { my ($v) = @_; return ref $v eq 'HASH' ? @{ $v->{list} } : () }
sub number {
    my ($text) = @_;
    return undef unless defined $text && !ref $text;
    return hex($text) if $text =~ /\A0x[0-9a-f]+\z/i;
    return $text + 0 if $text =~ /\A[0-9]+\z/;
    return undef;
}

# Reads events text. Returns a hash:
#   processes  pid => { modules => [{ file, text, size, gone }], ended => 0|1, order => n }
#   errors     [{ pid, thread, code, message, function, signo, addresses => [...], block => {...} }]
#   leaks      [{ pid, thread, address, bytes, allocated_by, addresses => [...] }]
#   unparsed   lines that look like events but couldn't be read (the first one kept in first_unparsed)
#   other      events of kinds this doesn't know
sub parse {
    my ($text) = @_;
    my %r = (processes => {}, errors => [], leaks => [], unparsed => 0, other => 0, first_unparsed => undef);
    my $order = 0;
    # A last line without its newline may have been cut (the file's cap): it is left out.
    my @lines = split /\n/, $text, -1;
    my $last = pop @lines;
    push @lines, $last if defined $last && $last =~ /\}\s*\z/;
    for my $line (@lines) {
        $line =~ s/\r\z//;
        next if $line eq '' || $line eq 'E';
        my ($tag, $rest) = $line =~ /\A(EV|APPSTREAM|ENDAPPSTREAM)=(\{.*)\z/s or do { unparsed(\%r, $line) if $line =~ /=\{/; next };
        my $value = eval { my $s = $rest; pos($s) = 0; my $v = parse_value(\$s); die "trailing text\n" if pos($s) != length $s; $v };
        if (!$value) { unparsed(\%r, $line); next }
        if ($tag ne 'EV') {
            my $pid = number(field($value, 'pid'));
            next unless defined $pid;
            my $p = $r{processes}{$pid} //= { modules => [], ended => 0, order => $order++ };
            $p->{ended} = 1 if $tag eq 'ENDAPPSTREAM';
            next;
        }
        my ($seq, $thread, $cpu, $time, $kind, $pid) = words($value);
        $pid = number($pid);
        if (!defined $pid || !defined $kind || ref $kind) { unparsed(\%r, $line); next }
        my $p = $r{processes}{$pid} //= { modules => [], ended => 0, order => $order++ };
        $thread = number($thread);
        if ($kind eq 'LIB') {
            my $lib = field($value, 'lib');
            my ($file, $base, $size) = (field($lib, 'file'), number(field($lib, 'text')), number(field($lib, 'sz')));
            if (!defined $file || ref $file || !defined $base) { unparsed(\%r, $line); next }
            my $type = field($value, 'type') // 'load';
            if ($type eq 'unload') {
                $_->{gone} = 1 for grep { $_->{file} eq $file && $_->{text} == $base } @{ $p->{modules} };
            } else {
                push @{ $p->{modules} }, { file => $file, text => $base, size => $size // 0, gone => 0 };
            }
        } elsif ($kind eq 'ERR') {
            my $loc = field($value, 'loc');
            my $dh = field($value, 'dh');
            my $message = field($value, 'merrstr');
            push @{ $r{errors} }, {
                pid => $pid, thread => $thread, code => number(field($value, 'merrno')),
                message => ref $message ? undef : $message,
                function => scalar_word(field($loc, 'fn')),
                signo => number(field($loc, 'signo')),
                addresses => [map { number($_) } grep { defined number($_) } words(field($loc, 'bt'))],
                block => block($dh),
                modules => snapshot($p),
            };
        } elsif ($kind eq 'LEAK') {
            my $dh = field($value, 'dh');
            my $b = block($dh);
            push @{ $r{leaks} }, {
                pid => $pid, thread => $thread, %$b,
                addresses => [map { number($_) } grep { defined number($_) } words(field($dh, 'bt'))],
                modules => snapshot($p),
            };
        } else {
            $r{other}++;
        }
    }
    return \%r;
}

sub scalar_word { my ($v) = @_; return defined $v && !ref $v ? $v : undef }

sub unparsed {
    my ($r, $line) = @_;
    $r->{unparsed}++;
    $r->{first_unparsed} //= length $line > 300 ? substr($line, 0, 300) . '...' : $line;
}

# A block (dh={uptr=...,fn=malloc,sz=40,usz=32,...}): its address, the size asked for (usz, not the
# block's own sz), and the function that allocated it.
sub block {
    my ($dh) = @_;
    my $address = scalar_word(field($dh, 'uptr'));
    return {
        address => defined $address && $address =~ /\A0x[0-9a-f]+\z/i ? lc $address : undef,
        bytes => number(field($dh, 'usz')),
        allocated_by => scalar_word(field($dh, 'fn')),
    };
}

# The modules loaded in the process when an event came: frames are looked up in these, and then in
# any module it loaded before, for a leak reported after a library was unloaded.
sub snapshot {
    my ($p) = @_;
    return [@{ $p->{modules} }];
}

# ---------------------------------------------------------------------------------------- symbolising

# The module an address is in, or undef. Usage: module_of(<modules>, <address>)
sub module_of {
    my ($modules, $address) = @_;
    for my $pass (0, 1) {
        for my $m (reverse @$modules) {
            next if $pass == 0 && $m->{gone};
            return $m if $address >= $m->{text} && $address < $m->{text} + ($m->{size} || 1);
        }
    }
    return undef;
}

sub is_librcheck { return $_[0] =~ m{(?:\A|/)librcheck\.so(?:\.[0-9]+)*\z} }

# The file on the Mac that a module on QNX is: the program or a --file file as they ran (by name, from
# QNX_MAC_CORE_COPIES), else a library of QNX's from the target files (/proc/boot/libc.so.6 is
# aarch64le/lib/libc.so.6), or undef.
sub local_file {
    my ($qnx_path, $settings) = @_;
    my ($name) = $qnx_path =~ m{([^/]+)\z} or return undef;
    my $copies = $settings->{copies};
    return "$copies/$name" if defined $copies && $copies ne '' && -f "$copies/$name" && !is_system_path($qnx_path);
    my $sysroot = $settings->{sysroot};
    return undef unless defined $sysroot && $sysroot ne '';
    for my $dir ('lib', 'usr/lib') {
        my $file = "$sysroot/target/qnx/aarch64le/$dir/$name";
        return $file if -f $file;
    }
    return undef;
}

# QNX's own directories, whose files are never the run's.
sub is_system_path { return $_[0] =~ m{\A/(?:proc/boot|system/lib|usr/lib|lib)/} }

# Symbolises every stack in the parsed events: each address becomes one frame or more (inlined
# functions), with function, file and line from llvm-symbolizer, run once per module for all its
# addresses. Frames in librcheck itself are left out. A return address is looked up one byte back,
# so that the frame names the line of the call; an error's first address for a signal is where it
# happened, and is looked up as it is.
sub symbolise {
    my ($parsed, $settings) = @_;
    my $symbolizer = "$settings->{llvm}/bin/llvm-symbolizer";
    my %wanted;    # local file => { offset => 1 }
    my @all = ((map { ["error", $_] } @{ $parsed->{errors} }), (map { ["leak", $_] } @{ $parsed->{leaks} }));
    for my $item (@all) {
        my ($kind, $e) = @$item;
        my @frames;
        my $i = 0;
        for my $address (@{ $e->{addresses} }) {
            my $exact = $kind eq 'error' && $i++ == 0 && defined $e->{signo};
            my $m = module_of($e->{modules}, $address);
            my $frame = { address => sprintf('0x%x', $address), module => $m, lookup => undef };
            if ($m) {
                next if is_librcheck($m->{file});
                $m->{local} //= local_file($m->{file}, $settings) // '';
                my $offset = $address - $m->{text} - ($exact ? 0 : 1);
                if ($m->{local} ne '' && $offset >= 0) {
                    $frame->{lookup} = [$m->{local}, $offset];
                    $wanted{ $m->{local} }{$offset} = 1;
                }
            }
            push @frames, $frame;
        }
        $e->{frames} = \@frames;
    }
    my %found;    # local file => offset => [symbol frames]
    if (-x $symbolizer) {
        for my $file (sort keys %wanted) {
            my @offsets = sort { $a <=> $b } keys %{ $wanted{$file} };
            $found{$file} = run_symbolizer($symbolizer, $file, \@offsets);
        }
    }
    for my $item (@all) {
        my ($kind, $e) = @$item;
        my @stack;
        for my $frame (@{ $e->{frames} }) {
            my $library = $frame->{module} && !is_run_module($frame->{module}, $settings) ? $frame->{module}{file} : undef;
            my $symbols = $frame->{lookup} ? $found{ $frame->{lookup}[0] }{ $frame->{lookup}[1] } : undef;
            if (!$symbols || !@$symbols) {
                push @stack, { address => $frame->{address}, function => undef, file => undef, line => undef, library => $library };
                next;
            }
            push @stack, map { { address => $frame->{address}, %$_, library => $library } } @$symbols;
        }
        $e->{stack} = \@stack;
        delete @$e{qw(frames modules)};
    }
}

# Whether a module is the run's own program or --file file, which have no "library" in a frame.
sub is_run_module {
    my ($m, $settings) = @_;
    return 0 if is_system_path($m->{file});
    my $copies = $settings->{copies} // '';
    return defined $m->{local} && $m->{local} ne '' && $copies ne '' && index($m->{local}, "$copies/") == 0;
}

# Runs llvm-symbolizer on one file for some offsets. Returns offset => [{ function, file, line }],
# innermost inlined frame first.
sub run_symbolizer {
    my ($symbolizer, $file, $offsets) = @_;
    my %out;
    require IPC::Open2;
    my ($from, $to);
    my $pid = eval {
        IPC::Open2::open2($from, $to, $symbolizer, "--obj=$file", '--output-style=JSON', '--inlining',
            '--relativenames', '--demangle', '--functions=linkage');
    } or return \%out;
    print $to join('', map { sprintf("0x%x\n", $_) } @$offsets);
    close $to;
    my $json = JSON::PP->new;
    my @offsets = @$offsets;
    while (defined(my $line = <$from>)) {
        my $result = eval { $json->decode($line) } or next;
        next unless defined $result->{Address} && $result->{Address} =~ /\A0x[0-9a-f]+\z/i;
        my $offset = hex $result->{Address};
        my @symbols;
        for my $s (@{ $result->{Symbol} || [] }) {
            my $function = $s->{FunctionName};
            $function = undef if !defined $function || $function eq '' || $function eq '??';
            my $source = $s->{FileName};
            $source = undef if !defined $source || $source eq '' || $source eq '??';
            my $line_number = $s->{Line} ? $s->{Line} + 0 : undef;
            next unless defined $function || defined $source;
            utf8::encode($function) if defined $function && utf8::is_utf8($function);
            utf8::encode($source) if defined $source && utf8::is_utf8($source);
            push @symbols, { function => $function, file => $source, line => defined $source ? $line_number : undef };
        }
        $out{$offset} = \@symbols;
    }
    close $from;
    waitpid($pid, 0);
    return \%out;
}

# ------------------------------------------------------------------------------------------- results

# The result of a run's memcheck, from the events text that came back (undef if none did). Arguments:
#   text       the events, or undef
#   bytes      the size of the filtered file on QNX (more than the text when it was cut)
#   why        why no events came, if text is undef (the transfer failed, the program was killed...)
# Returns a hash for to_json and report_text.
sub result {
    my (%a) = @_;
    my $settings = settings();
    my %r = (mode => mode(), stacks => $settings->{stacks}, errors => [], leaks => [], error_count => 0,
        leak_count => 0, leaked_bytes => 0, events_omitted => 0, truncated => 0, complete => 0,
        unparsed_events => 0, error => undef, status_applied => 0);
    if (!defined $a{text}) {
        $r{error} = $ENV{QNX_MAC_MEMCHECK_ERROR} || $a{why} || 'librcheck wrote no events file: the program may have been killed before it started';
        return \%r;
    }
    my $parsed = parse($a{text});
    my $max = $settings->{max};
    if (defined $a{bytes} && $a{bytes} > length $a{text}) {
        $r{truncated} = 1;
    }
    $r{unparsed_events} = $parsed->{unparsed};
    # Leaks are found when a process exits normally: one that didn't (a crash, a kill, --memcheck=abort)
    # had none checked. The first process is the program.
    my @processes = sort { $parsed->{processes}{$a}{order} <=> $parsed->{processes}{$b}{order} } keys %{ $parsed->{processes} };
    $r{complete} = @processes && $parsed->{processes}{ $processes[0] }{ended} ? 1 : 0;
    $r{processes} = scalar @processes;
    $r{error_count} = @{ $parsed->{errors} };
    $r{leak_count} = @{ $parsed->{leaks} };
    $r{leaked_bytes} += $_->{bytes} // 0 for @{ $parsed->{leaks} };
    my @errors = @{ $parsed->{errors} };
    my @leaks = @{ $parsed->{leaks} };
    $r{events_omitted} = (@errors > $max_listed ? @errors - $max_listed : 0) + (@leaks > $max_listed ? @leaks - $max_listed : 0);
    splice(@errors, $max_listed) if @errors > $max_listed;
    splice(@leaks, $max_listed) if @leaks > $max_listed;
    my $listed = { errors => \@errors, leaks => \@leaks, processes => $parsed->{processes} };
    symbolise($listed, $settings);
    $r{errors} = \@errors;
    $r{leaks} = \@leaks;
    if (!@processes && $parsed->{unparsed}) {
        $r{error} = "qnx-mac couldn't read librcheck's events; the first was: $parsed->{first_unparsed}";
    } elsif (!@processes) {
        $r{error} = $ENV{QNX_MAC_MEMCHECK_ERROR} || 'librcheck wrote no events: the program never started under it';
    } elsif ($r{truncated}) {
        $r{error} = sprintf("librcheck's events were larger than %s, and only the first %s were read: the counts are at least these",
            CoreStore::human_size($max), CoreStore::human_size($max));
    }
    return \%r;
}

sub settings {
    my $max = $ENV{QNX_MAC_MEMCHECK_MAX} // '';
    return {
        stacks => ($ENV{QNX_MAC_MEMCHECK_STACKS} // '') eq '1' ? 1 : 0,
        max => $max =~ /\A[1-9][0-9]*\z/ ? $max + 0 : $default_max,
        copies => $ENV{QNX_MAC_CORE_COPIES},
        sysroot => $ENV{QNX_MAC_SYSROOT},
        llvm => $ENV{QNX_MAC_LLVM} // '/opt/homebrew/opt/llvm',
    };
}

# Whether the result has findings, for --memcheck-status.
sub has_findings { my ($r) = @_; return $r && ($r->{error_count} || $r->{leak_count}) }

# --memcheck-status's status, or undef.
sub status_option {
    my $n = $ENV{QNX_MAC_MEMCHECK_STATUS} // '';
    return $n =~ /\A[0-9]+\z/ ? $n + 0 : undef;
}

# The run's status after --memcheck-status: <n> when there are findings and the program exited 0.
# Sets the result's status_applied. Usage: apply_status(<result>, <status>)
sub apply_status {
    my ($r, $status) = @_;
    my $n = status_option();
    return $status unless defined $n && $r && $status == 0 && has_findings($r);
    $r->{status_applied} = 1;
    return $n;
}

sub frame_json {
    my ($f) = @_;
    return CoreStore::obj(address => CoreStore::str($f->{address}), function => $f->{function}, file => $f->{file},
        line => $f->{line}, library => $f->{library});
}

sub block_json {
    my ($b) = @_;
    return CoreStore::obj(address => CoreStore::str($b->{address}), bytes => $b->{bytes}, allocated_by => $b->{allocated_by});
}

# The result's "memcheck" field: null without --memcheck. Usage: to_json(<result or undef>)
sub to_json {
    my ($r) = @_;
    return 'null' unless $r;
    my $bool = sub { $_[0] ? JSON::PP::true() : JSON::PP::false() };
    return CoreStore::to_json(CoreStore::obj(
        tool => 'librcheck',
        mode => $r->{mode},
        stacks => $bool->($r->{stacks}),
        errors => [map {
            my $e = $_;
            CoreStore::obj(code => $e->{code}, message => $e->{message}, function => $e->{function},
                signal => defined $e->{signo} ? signal_name(128 + $e->{signo}) : undef,
                pid => $e->{pid}, thread => $e->{thread}, block => block_json($e->{block}),
                stack => [map { frame_json($_) } @{ $e->{stack} }])
        } @{ $r->{errors} }],
        leaks => [map {
            my $l = $_;
            CoreStore::obj(address => CoreStore::str($l->{address}), bytes => $l->{bytes}, allocated_by => $l->{allocated_by},
                pid => $l->{pid}, stack => [map { frame_json($_) } @{ $l->{stack} }])
        } @{ $r->{leaks} }],
        error_count => $r->{error_count},
        leak_count => $r->{leak_count},
        leaked_bytes => $r->{leaked_bytes},
        events_omitted => $r->{events_omitted},
        complete => $bool->($r->{complete}),
        truncated => $bool->($r->{truncated}),
        unparsed_events => $r->{unparsed_events},
        status_applied => $bool->($r->{status_applied}),
        error => $r->{error},
    ));
}

sub plural { my ($n, $one, $many) = @_; return "$n " . ($n == 1 ? $one : $many // "${one}s") }

sub frame_text {
    my ($f, $i) = @_;
    my $where = defined $f->{file} ? " at $f->{file}" . (defined $f->{line} ? ":$f->{line}" : '') : '';
    my $library = defined $f->{library} ? ' in ' . ($f->{library} =~ s{.*/}{}r) : '';
    return "    #$i " . ($f->{function} // $f->{address}) . ($where ne '' ? $where : $library) . "\n";
}

sub stack_text {
    my ($stack, $none) = @_;
    return "    ($none)\n" unless @$stack;
    my $text = '';
    my $i = 0;
    for my $f (@$stack) {
        if ($i == $max_frames_shown) { $text .= "    ...\n"; last }
        $text .= frame_text($f, $i++);
    }
    return $text;
}

# What a run prints about its memcheck on standard error, after its status line. Usage:
# report_text(<result>, <core result or undef>, <status>)
sub report_text {
    my ($r, $core) = @_;
    return '' unless $r;
    my $text = '';
    if ($r->{error_count} || $r->{leak_count}) {
        my @found;
        push @found, plural($r->{error_count}, 'error') if $r->{error_count};
        push @found, plural($r->{leak_count}, 'leak') . ' (' . plural($r->{leaked_bytes}, 'byte') . ')' if $r->{leak_count};
        $text .= 'qnx-mac: memcheck found ' . join(' and ', @found) . "\n";
    } elsif (!defined $r->{error} || $r->{truncated}) {
        $text .= "qnx-mac: memcheck found no heap errors" . ($r->{complete} ? ' or leaks' : '')
            . " (librcheck can't see a use after free, a plain store past a block until it is freed, or stack and global overruns)\n";
    }
    my $abort = $r->{mode} eq 'abort';
    my $no_error_stack = $abort
        ? 'no stack with --memcheck=abort: ' . ($core && defined $core->{id} ? "qnx-mac core show $core->{id} has it" : 'the core file has it')
        : 'no stack';
    my $shown = 0;
    for my $e (@{ $r->{errors} }) {
        last if $shown++ == $max_shown;
        my $what = $e->{message} // "librcheck error $e->{code}";
        my $in = defined $e->{function} ? "in $e->{function}: " : '';
        my $signal = defined $e->{signo} ? ' (' . (signal_name(128 + $e->{signo}) // "signal $e->{signo}") . ')' : '';
        my $b = $e->{block};
        my $block = defined $b->{bytes} ? sprintf(' (a %d-byte block from %s)', $b->{bytes}, $b->{allocated_by} // 'an allocator') : '';
        $text .= "  error: $in$what$signal$block\n" . stack_text($e->{stack}, $no_error_stack);
    }
    $text .= sprintf("  ... and %s more\n", plural($r->{error_count} - $max_shown, 'error')) if $r->{error_count} > $max_shown;
    $shown = 0;
    for my $l (@{ $r->{leaks} }) {
        last if $shown++ == $max_shown;
        my $leak = sprintf('  leak: %s from %s', plural($l->{bytes} // 0, 'byte'), $l->{allocated_by} // 'an allocator');
        $text .= @{ $l->{stack} } ? "$leak\n" . stack_text($l->{stack}, '')
            : "$leak (no stack" . ($r->{stacks} ? '' : ': use --memcheck-stacks') . ")\n";
    }
    $text .= sprintf("  ... and %s more\n", plural($r->{leak_count} - $max_shown, 'leak')) if $r->{leak_count} > $max_shown;
    $text .= "qnx-mac: the program didn't exit normally, so librcheck didn't look for leaks\n"
        if !$r->{complete} && !defined($r->{error}) && !$abort;
    $text .= "qnx-mac: memcheck: $r->{error}\n" if defined $r->{error};
    $text .= "qnx-mac: $r->{unparsed_events} of librcheck's events weren't understood, and were left out\n" if $r->{unparsed_events};
    return $text;
}

# ------------------------------------------------------------------------------------- standard error

# The exact lines librcheck prints on standard error (its settings at start, in every process that
# loads it, and its notice at exit), which the run takes out of the program's standard error.
my $lines;
sub librcheck_line {
    my ($line) = @_;
    return 0 unless enabled();
    if (!defined $lines) {
        $lines = {};
        $lines->{$_} = 1 for grep { $_ ne '' } split /\n/, $ENV{QNX_MAC_MEMCHECK_LINES} // '';
    }
    (my $bare = $line) =~ s/\r?\n\z//;
    $bare =~ s/\r\z//;
    return $lines->{$bare} ? 1 : 0;
}

# UBSan's runtime reports ("file:line:column: runtime error: message"), from the program's standard
# error, at most $max_listed. Usage: my $u = Memcheck::Ubsan->new; $u->line(<line>); $u->to_json
package Memcheck::Ubsan;

sub new { return bless { found => [], more => 0 }, $_[0] }

sub line {
    my ($self, $line) = @_;
    return unless index($line, 'runtime error: ') >= 0;
    (my $bare = $line) =~ s/\r?\n\z//;
    $bare =~ s/\r\z//;
    # On a terminal (a one-shot run's console) the runtime colours its reports.
    $bare =~ s/\e\[[0-9;]*m//g;
    my ($file, $number, $column, $message) = $bare =~ /\A(.+?):(\d+):(\d+): runtime error: (.*)\z/s or return;
    if (@{ $self->{found} } >= $Memcheck::max_listed) { $self->{more}++; return }
    push @{ $self->{found} }, { file => $file, line => $number + 0, column => $column + 0, message => $message };
}

sub count { return scalar @{ $_[0]{found} } + $_[0]{more} }

# The result's "ubsan" field: null when there were no reports.
sub to_json {
    my ($self) = @_;
    return 'null' unless @{ $self->{found} };
    return CoreStore::to_json([map {
        CoreStore::obj(file => $_->{file}, line => $_->{line}, column => $_->{column}, message => $_->{message})
    } @{ $self->{found} }]);
}

sub report_text {
    my ($self) = @_;
    my $n = $self->count or return '';
    return sprintf("qnx-mac: UBSan reported %d runtime error%s (above)\n", $n, $n == 1 ? '' : 's');
}

1;
