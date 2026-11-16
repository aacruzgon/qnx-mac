# QNX's system log (slog2), as qnx-mac reads it: the text that QNX's slog2info prints with -f -t -s
# (time in seconds since the epoch, thread id, severity as a number), parsed into entries, filtered,
# and printed as text with control characters escaped or as JSON. Used by log.pl (qnx-mac log), and
# by vm-run.pl and watch-console.pl for run --log. Only modules that come with macOS's Perl. See
# docs/design/log.md.
#
# slog2info prints one entry per line:
#   <seconds>.<ms> <buffer set>.<pid>[..<n>] <buffer>[*] <thread id> <code> <severity>  <message>
# right-aligned in columns, the message after two spaces. A message written with newlines goes on as
# lines of its own, without the columns. In wait mode (-w), slogger2 also prints a line with no buffer,
# "-----ONLINE-----", when a buffer set comes online; it isn't an entry, and is dropped.
package Slog;
use strict;
use warnings;
use POSIX ();
use RunResult qw(json_string);

our @severity_names = qw(shutdown critical error warning notice info debug1 debug2);
my %severity_level = map { $severity_names[$_] => $_ } 0 .. $#severity_names;

# A severity given as a name (any case, with or without SLOG2_) or a number from 0 to 7; undef if it
# is neither.
sub severity_level {
    my ($given) = @_;
    return undef unless defined $given;
    return $given + 0 if $given =~ /\A[0-7]\z/;
    (my $name = lc $given) =~ s/\Aslog2_//;
    return $severity_level{$name};
}

my $header = qr/\A(\d{1,12})\.(\d{3}) +(\S+) +(?:(\S(?:.*?\S)?)(\*?) +)?(\d{1,10}) +(\d{1,5}) +([0-7])(?:  (.*))?\z/s;

# Parses slog2info's lines into entries, a line at a time, so that a follow keeps little in memory.
# Usage: my $p = Slog::Parser->new; my @entries = $p->line($line); ...; my @last = $p->finish;
# An entry is { epoch_ms, file, buffer_set, pid, buffer, tid, code, level, message, raw }; a line that
# is neither an entry nor a continuation (before the first entry) is counted in $p->{unparsed}.
package Slog::Parser;

sub new { return bless { pending => undef, unparsed => 0, markers => 0 }, shift }

# Takes one line (with or without its newline); returns the entry that it completes, if any.
sub line {
    my ($self, $line) = @_;
    $line =~ s/\n\z//;
    if ($line =~ $header) {
        my ($seconds, $ms, $file, $buffer, $tid, $code, $level, $message) = ($1, $2, $3, $4, $6, $7, $8, $9);
        my ($set, $pid) = $file =~ /\A(.*?)\.(\d+)(?:\.\.\d+)?\z/s;
        if (defined $pid) {
            my $done = $self->{pending};
            $self->{pending} = undef;
            if (!defined $buffer && defined $message && $message =~ /\A-+[A-Z]+-+\z/) {
                $self->{markers}++;
            } else {
                $self->{pending} = { epoch_ms => $seconds * 1000 + $ms, file => $file, buffer_set => $set, pid => $pid + 0,
                    buffer => $buffer // '', tid => $tid + 0, code => $code + 0, level => $level + 0,
                    message => $message // '', raw => $line };
            }
            return defined $done ? ($done) : ();
        }
    }
    if ($self->{pending}) {
        $self->{pending}{message} .= "\n$line";
        $self->{pending}{raw} .= "\n$line";
    } elsif ($line ne '') {
        $self->{unparsed}++;
    }
    return ();
}

# Whether an entry is waiting for the line after it, which may continue its message.
sub pending { return defined $_[0]{pending} }

# Returns the entry still waiting for a continuation: at the end of the text, or when a follow has
# had no line for a while.
sub finish {
    my ($self) = @_;
    my $done = $self->{pending};
    $self->{pending} = undef;
    return defined $done ? ($done) : ();
}

# Parses a whole text. Returns (entries, unparsed lines).
sub Slog::parse_text {
    my ($text) = @_;
    my $p = Slog::Parser->new;
    my @entries;
    push @entries, $p->line($_) for split /\n/, $text;
    push @entries, $p->finish;
    return (\@entries, $p->{unparsed});
}

package Slog;

# Process names by process id, from what `pidin -F '%a %n'` prints: the pid, then the program's path
# (without its first slash), of which the name is the last part. The header line is skipped.
sub process_names {
    my ($text) = @_;
    my %names;
    for my $line (split /\n/, $text // '') {
        next unless $line =~ /\A\s*(\d+)\s+(\S.*?)\s*\z/;
        my ($pid, $path) = ($1, $2);
        $path =~ s{.*/}{};
        $names{$pid} = $path if $path ne '';
    }
    return \%names;
}

# The buffer set name slogger2 gives a program's syslog() lines, and that libraries usually choose:
# the program's name with characters other than letters, digits and _ as _.
sub set_name_for { (my $name = $_[0]) =~ s/[^A-Za-z0-9_]/_/g; return $name }

# A filter from the options: { level => max severity number, pids => [..], programs => [..],
# buffer_sets => [..] }. Each list, when given, must match; entries match any item of a list.
# A program matches the process's name, when it is known (a running process), or a buffer set named
# after it.
sub matches {
    my ($filter, $entry, $names) = @_;
    return 0 if defined $filter->{level} && $entry->{level} > $filter->{level};
    if (@{ $filter->{pids} // [] }) {
        return 0 unless grep { $_ == $entry->{pid} } @{ $filter->{pids} };
    }
    if (@{ $filter->{buffer_sets} // [] }) {
        return 0 unless grep { $_ eq $entry->{buffer_set} } @{ $filter->{buffer_sets} };
    }
    if (@{ $filter->{programs} // [] }) {
        my $process = $entry->{process} // $names->{ $entry->{pid} };
        return 0 unless grep {
            (defined $process && $process eq $_) || $entry->{buffer_set} eq $_ || $entry->{buffer_set} eq set_name_for($_)
        } @{ $filter->{programs} };
    }
    return 1;
}

# The time as ISO 8601 in UTC, with milliseconds.
sub iso_time {
    my ($ms) = @_;
    return POSIX::strftime('%Y-%m-%dT%H:%M:%S', gmtime(int($ms / 1000))) . sprintf('.%03dZ', $ms % 1000);
}

# The time on the Mac's clock, for text.
sub local_time {
    my ($ms) = @_;
    return POSIX::strftime('%Y-%m-%d %H:%M:%S', localtime(int($ms / 1000))) . sprintf('.%03d', $ms % 1000);
}

# A well-formed UTF-8 sequence, as RunResult's.
my $utf8 = qr/[\xc2-\xdf][\x80-\xbf]|\xe0[\xa0-\xbf][\x80-\xbf]|[\xe1-\xec\xee\xef][\x80-\xbf]{2}
    |\xed[\x80-\x9f][\x80-\xbf]|\xf0[\x90-\xbf][\x80-\xbf]{2}|[\xf1-\xf3][\x80-\xbf]{3}|\xf4[\x80-\x8f][\x80-\xbf]{2}/x;

# Log text made safe for a terminal: it is data from QNX, and could move the cursor, change colours or
# the window's title. Tab and carriage return become \t and \r, other control characters (C0, DEL,
# and C1, U+0080 to U+009F) \xNN or \u{NNNN}, as do the characters that reorder text (U+200E, U+200F,
# U+202A to U+202E, U+2066 to U+2069) and the Unicode line and paragraph separators; a byte that isn't
# part of well-formed UTF-8 is \xNN. A backslash becomes \\, so that a message holding the text \x1b
# reads differently from one holding ESC. Newlines are left to the caller.
sub text_escape {
    my ($s) = @_;
    $s =~ s/\G(?:([\x20-\x5b\x5d-\x7e\n]+)|($utf8)|(.))/
        defined $1 ? $1 : defined $2 ? utf8_char($2) : control($3)/gse;
    return $s;
}

sub control {
    my ($c) = @_;
    return '\t' if $c eq "\t";
    return '\r' if $c eq "\r";
    return "\\\\" if $c eq "\\";
    return sprintf('\x%02x', ord $c);
}

sub utf8_char {
    my ($bytes) = @_;
    my $code = ord(decoded($bytes));
    return sprintf('\u{%04x}', $code)
        if ($code >= 0x80 && $code <= 0x9f) || $code == 0x200e || $code == 0x200f || ($code >= 0x202a && $code <= 0x202e)
        || ($code >= 0x2066 && $code <= 0x2069) || $code == 0x2028 || $code == 0x2029;
    return $bytes;
}

# One well-formed UTF-8 sequence as a character.
sub decoded {
    my ($bytes) = @_;
    my $s = $bytes;
    utf8::decode($s);
    return $s;
}

# One entry as a line of text (or several, for a message with newlines, each further line indented):
#   2026-11-15 15:14:21.096 io-sock[143372] io_sock/main_buffer INFO code 13: lo0: link state changed to UP
# The process is the name and pid, or the pid alone when the name isn't known.
sub entry_text {
    my ($entry) = @_;
    my $process = defined $entry->{process} ? text_escape($entry->{process}) : '';
    my $message = text_escape($entry->{message});
    $message =~ s/\n/\n    /g;
    return sprintf("%s %s[%d] %s/%s %s %s%s\n", local_time($entry->{epoch_ms}), $process, $entry->{pid},
        text_escape($entry->{buffer_set}), text_escape($entry->{buffer}), uc $severity_names[$entry->{level}],
        $entry->{code} ? "code $entry->{code}: " : '', $message);
}

# One entry as a JSON object.
sub entry_json {
    my ($entry) = @_;
    return '{' . join(',',
        '"time":' . json_string(iso_time($entry->{epoch_ms})),
        "\"epoch_ms\":$entry->{epoch_ms}",
        "\"pid\":$entry->{pid}",
        "\"tid\":$entry->{tid}",
        '"process":' . (defined $entry->{process} ? json_string($entry->{process}) : 'null'),
        '"buffer_set":' . json_string($entry->{buffer_set}),
        '"buffer":' . json_string($entry->{buffer}),
        '"severity":' . json_string($severity_names[$entry->{level}]),
        "\"severity_level\":$entry->{level}",
        "\"code\":$entry->{code}",
        '"message":' . json_string($entry->{message}),
    ) . '}';
}

# The entries to show of those that matched: the last <lines> (all of them when undef), and with
# <max bytes>, as many of the newest as keep their messages within it. Returns (shown, omitted).
sub select_last {
    my ($matched, $lines, $max_bytes) = @_;
    my @shown = @$matched;
    @shown = @shown[$#shown - $lines + 1 .. $#shown] if defined $lines && @shown > $lines;
    if (defined $max_bytes) {
        my ($bytes, $from) = (0, scalar @shown);
        while ($from > 0 && $bytes + length($shown[$from - 1]{message}) <= $max_bytes) {
            $bytes += length $shown[--$from]{message};
        }
        @shown = @shown[$from .. $#shown];
    }
    return (\@shown, @$matched - @shown);
}

# The JSON object of a set of entries: {"entries":[...],"matched":n,"omitted":n,"error":...}, with
# the head fields before them and the extra ones after, each given as name => JSON text.
sub entries_json {
    my (%a) = @_;
    my @extra = @{ $a{extra} // [] };
    my @head = @{ $a{head} // [] };
    my @fields;
    while (@head) {
        my ($name, $value) = splice(@head, 0, 2);
        push @fields, "\"$name\":$value";
    }
    push @fields, (
        '"entries":[' . join(',', map { entry_json($_) } @{ $a{shown} }) . ']',
        '"matched":' . ($a{matched} // scalar @{ $a{shown} }),
        '"omitted":' . ($a{omitted} // 0),
    );
    while (@extra) {
        my ($name, $value) = splice(@extra, 0, 2);
        push @fields, "\"$name\":$value";
    }
    push @fields, '"error":' . (defined $a{error} ? json_string($a{error}) : 'null');
    return '{' . join(',', @fields) . '}';
}

# --------------------------------------------------------------------------------------- run --log

# What a run's script on QNX writes for run --log, between "<token> <part>" lines: before (the
# buffer set files in /dev/shmem/slogger2 before the program started), after (the same once it
# ended), ps (`pidin -F '%a %P %n'` once it ended, before its process group was killed), slog2info
# (the entries of the buffer sets that appeared meanwhile), then "<token> end <status>". A shell
# text for both run back ends; <dir> is where its files go, <program pid> a shell expression.
# Usage: Slog::run_capture_script(<token>, <file prefix>) -> (before the program, after it)
sub run_capture_script {
    my ($token, $prefix) = @_;
    my $before = qq{ls /dev/shmem/slogger2 >'$prefix.before' 2>/dev/null;};
    my $after = join(' ',
        qq{pidin -F '%a %P %n' >'$prefix.ps' 2>/dev/null;},
        q{n=;},
        qq{for f in \$(ls /dev/shmem/slogger2 2>/dev/null); do grep -q -x -F "\$f" '$prefix.before' 2>/dev/null ||},
        q{{ b=${f%%.[0-9]*}; case ",$n," in (*",$b,"*) ;; (*) n=${n:+$n,}$b ;; esac; }; done;},
        q[{],
        qq{echo '$token before'; cat '$prefix.before' 2>/dev/null;},
        qq{echo '$token after'; ls /dev/shmem/slogger2 2>/dev/null;},
        qq{echo '$token ps'; cat '$prefix.ps' 2>/dev/null;},
        qq{echo '$token slog2info';},
        q{if [ -z "$n" ]; then e=0; elif command -v slog2info >/dev/null 2>&1; then slog2info -f -t -s -b "$n" 2>&1; e=$?; else e=127; fi;},
        qq{echo "$token end \$e";},
        qq[} >'$prefix' 2>&1; rm -f '$prefix.before' '$prefix.ps';]);
    return ($before, $after);
}

# Reads what run_capture_script wrote, and returns the run's log as
# { entries => [...], error => text or undef }: the entries of buffer sets that appeared during the
# run, from the program (<pid>, whose name is <name>), from processes in its process group at its end
# and from processes that had ended by then (its children; in a VM where other runs start programs at
# the same time, also theirs). Usage: Slog::run_log(<text>, <token>, <pid>, <name>)
sub run_log {
    my ($text, $token, $pid, $name) = @_;
    my %part;
    my $current;
    my $status;
    for my $line (split /\n/, $text // '') {
        if (index($line, "$token ") == 0) {
            my $rest = substr($line, length("$token "));
            if ($rest =~ /\Aend (\d+)/) { $status = $1; $current = undef; next }
            if ($rest =~ /\A(before|after|ps|slog2info)\z/) { $current = $1; $part{$1} = ''; next }
        }
        $part{$current} .= "$line\n" if defined $current;
    }
    return { entries => [], error => "the run's log wasn't read: the script that reads it on QNX didn't finish" }
        unless defined $status;
    return { entries => [], error => "slog2info isn't in QNX's image, so the system log can't be read" } if $status == 127;
    my %before = map { $_ => 1 } grep { $_ ne '' } split /\n/, $part{before} // '';
    my %new = map { $_ => 1 } grep { $_ ne '' && !$before{$_} } split /\n/, $part{after} // '';
    # The processes alive at the program's end, with their process groups.
    my (%alive, %names);
    for my $line (split /\n/, $part{ps} // '') {
        my ($alive_pid, $group, $path) = $line =~ /\A\s*(\d+)\s+(\d+)\s+(\S.*?)\s*\z/ or next;
        $alive{$alive_pid} = $group;
        $path =~ s{.*/}{};
        $names{$alive_pid} = $path;
    }
    my ($entries) = parse_text($part{slog2info} // '');
    my @kept;
    for my $e (@$entries) {
        next unless $new{ $e->{file} };
        next unless (defined $pid && $e->{pid} == $pid) || !exists $alive{ $e->{pid} }
            || (defined $pid && $alive{ $e->{pid} } == $pid);
        $e->{process} = defined $pid && $e->{pid} == $pid ? $name : $names{ $e->{pid} };
        push @kept, $e;
    }
    my $error;
    if (@kept == 0 && ($part{slog2info} // '') =~ /\A(slog2info[^\n]*|Error[^\n]*)/) {
        $error = "slog2info failed: $1";
    }
    return { entries => \@kept, error => $error };
}

# Text for run --log, after the run's result: the entries, or that there were none.
sub run_log_text {
    my ($log) = @_;
    return '' unless $log;
    my $text = '';
    my @shown = @{ $log->{entries} };
    if ($log->{error}) {
        $text .= "qnx-mac: --log: $log->{error}\n";
    } elsif (!@shown) {
        $text .= "qnx-mac: the program and its children wrote nothing to the system log (slog2)\n";
    } else {
        $text .= sprintf("qnx-mac: %d system log entr%s from the program and its children (slog2):\n", scalar @shown,
            @shown == 1 ? 'y' : 'ies');
        $text .= entry_text($_) for @shown;
    }
    return $text;
}

# run --json's "log" for a run's log: the newest entries whose messages fit in <max bytes> (run
# --max-output), and how many were left out.
sub run_log_json {
    my ($log, $max_bytes) = @_;
    return 'null' unless $log;
    my ($shown, $omitted) = select_last($log->{entries}, undef, $max_bytes);
    return entries_json(shown => $shown, matched => scalar @{ $log->{entries} }, omitted => $omitted, error => $log->{error});
}

1;
