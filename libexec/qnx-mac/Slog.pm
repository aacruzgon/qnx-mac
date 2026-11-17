# QNX's system log (slog2), as qnx-mac reads it: what qnx-mac's reader on QNX prints
# (share/qnx-mac/qnx/qnx-mac-slog.c, one line per packet of the log), parsed into entries, filtered,
# and printed as text with control characters escaped or as JSON. Used by log.pl (qnx-mac log), and
# by vm-run.pl and watch-console.pl for run --log. Only modules that come with macOS's Perl. See
# docs/design/log.md.
#
# The reader prints one packet per line, the fields that a program chooses in hexadecimal ("-" when
# empty), so that no message can pass for another entry or field:
#   <time ns> <flags> <pid> <tid> <sequence> <code> <severity> <type> <file> <buffer> <process> <data>
# Type 0 is a text message, which ends with a NUL byte; 1 binary data; 2 (slogger2 lost track of a
# buffer) and 3 (a buffer set coming online, in live mode) aren't entries, and are dropped.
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

my $hex = qr/-|(?:[0-9a-f]{2})+/;
my $packet = qr/\A(\d{1,20}) (\d{1,10}) (\d{1,10}) (\d{1,5}) (\d{1,5}) (\d{1,5}) (\d{1,3}) (\d{1,3}) ($hex) ($hex) ($hex) ($hex)\z/;

sub unhex { return $_[0] eq '-' ? '' : pack('H*', $_[0]) }

# Parses the reader's lines into entries, one line at a time.
# Usage: my $p = Slog::Parser->new; my @entries = $p->line($line);
# An entry is { epoch_ms, ns, file, buffer_set, pid, buffer, tid, code, level, message, process, key }:
# process is the program's name when the reader saw the process running, else undef; key tells the
# packet from every other (it leaves out what can change from one read to the next: the process's
# name, and the flag that marks a buffer's oldest packet). A line that isn't a packet is counted in
# $p->{unparsed}, a packet that isn't an entry in $p->{markers}.
package Slog::Parser;

sub new { return bless { unparsed => 0, markers => 0 }, shift }

# Takes one line (with or without its newline); returns its entry, if it is one.
sub line {
    my ($self, $line) = @_;
    $line =~ s/\n\z//;
    return () if $line eq '';
    my ($ns, $flags, $pid, $tid, $sequence, $code, $level, $type, $file, $buffer, $process, $data) = $line =~ $packet;
    if (!defined $data || $level > 7 || $type > 3) {
        $self->{unparsed}++;
        return ();
    }
    if ($type >= 2) {
        $self->{markers}++;
        return ();
    }
    my $message = Slog::unhex($data);
    # A text message ends with its NUL byte: one without it was cut short (the line was cut in its
    # data at an even number of digits), and isn't taken for a shorter message.
    if ($type == 0) {
        if ($message !~ /\x00\z/) {
            $self->{unparsed}++;
            return ();
        }
        $message =~ s/\x00.*\z//s;
    }
    $file = Slog::unhex($file);
    # The set's name is the file's without the owner's pid (and, for a further set, its number).
    (my $set = $file) =~ s/\.\Q$pid\E(?:\.\.\d+)?\z//;
    $process = Slog::unhex($process);
    return {
        ns => $ns, epoch_ms => length $ns > 6 ? substr($ns, 0, -6) + 0 : 0, file => $file, buffer_set => $set,
        pid => $pid + 0, buffer => Slog::unhex($buffer), tid => $tid + 0, code => $code + 0, level => $level + 0,
        message => $message, process => $process ne '' ? $process : undef,
        key => join(' ', $ns, $pid, $tid, $sequence, $code, $level, $type, $file, $buffer, $data),
    };
}

# Parses a whole text. Returns (entries, unparsed lines).
sub Slog::parse_text {
    my ($text) = @_;
    my $p = Slog::Parser->new;
    my @entries = map { $p->line($_) } split /\n/, $text;
    return (\@entries, $p->{unparsed});
}

package Slog;

# The name slogger2 stores for a buffer set registered as <name>, such as the one it gives a
# program's syslog() lines, named after the program (docs/design/log.md): a first byte that isn't a
# letter or _ becomes _, and so do space and # & * + , - / ? @ | anywhere; the name is cut to 63 bytes.
# So 9prog's set is _prog, and v1.2-x's v1.2_x.
sub set_name_for {
    my ($name) = @_;
    $name =~ s/\A[^A-Za-z_]/_/;
    $name =~ tr{ #&*+,\-/?@|}{_};
    return substr($name, 0, 63);
}

# A filter from the options: { level => max severity number, pids => [..], programs => [..],
# buffer_sets => [..] }. Each list, when given, must match; entries match any item of a list.
# A program matches the process's name, when it is known (a running process), or a buffer set named
# after it, as given or as slogger2 stores that name (set_name_for).
sub matches {
    my ($filter, $entry) = @_;
    return 0 if defined $filter->{level} && $entry->{level} > $filter->{level};
    if (@{ $filter->{pids} // [] }) {
        return 0 unless grep { $_ == $entry->{pid} } @{ $filter->{pids} };
    }
    if (@{ $filter->{buffer_sets} // [] }) {
        return 0 unless grep { $_ eq $entry->{buffer_set} } @{ $filter->{buffer_sets} };
    }
    if (@{ $filter->{programs} // [] }) {
        my $process = $entry->{process};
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
# reads differently from one holding ESC. Newlines are left to the caller: a message's further lines
# are indented, and a name's newlines are escaped (name_escape).
sub text_escape {
    my ($s) = @_;
    $s =~ s/\G(?:([\x20-\x5b\x5d-\x7e\n]+)|($utf8)|(.))/
        defined $1 ? $1 : defined $2 ? utf8_char($2) : control($3)/gse;
    return $s;
}

# A name (a process's, a buffer set's, a buffer's) made safe for its place in one line of text: as
# text_escape, and a newline as \n, so that no name can start a line of its own. slogger2 keeps a
# newline in a set's or a buffer's name [tested on QNX].
sub name_escape {
    (my $s = text_escape($_[0])) =~ s/\n/\\n/g;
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
    my $process = defined $entry->{process} ? name_escape($entry->{process}) : '';
    my $message = text_escape($entry->{message});
    $message =~ s/\n/\n    /g;
    return sprintf("%s %s[%d] %s/%s %s %s%s\n", local_time($entry->{epoch_ms}), $process, $entry->{pid},
        name_escape($entry->{buffer_set}), name_escape($entry->{buffer}), uc $severity_names[$entry->{level}],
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
# buffer set files in /dev/shmem/slogger2 before the program started, as qnx-mac's reader, <reader>
# on QNX, lists them with -l: each name in hexadecimal, since a set's name may hold a newline), pids
# (the processes running then: what `ls /proc` lists), "entries <lines> <bytes>" (what the reader
# printed, once the program had ended and before its process group was killed, of the files that
# weren't there before (-N, which compares whole names), leaving out the processes that ran then
# (-P) and packets that aren't entries (-e), so that its lines are the run's entries and nothing
# else; then its first <max bytes>, and a newline: a cut may leave the last line incomplete), stderr
# (what the reader said there), then "<token> end <the reader's status> <seconds>", 127 when it
# isn't there. The reader has <seconds> (30 by default) to finish, then is killed: status 124, and
# the run goes on without its log. The text is written to <file prefix>.part, which becomes <file
# prefix> once whole, so that a capture cut short (the run's script killed during it) is never read
# as one. A shell text for both run back ends: its files are <file prefix> and next to it.
# Usage: Slog::run_capture_script(<token>, <file prefix>, <reader>, <max bytes>, <seconds>)
#        -> (before the program, after it)
sub run_capture_script {
    my ($token, $prefix, $reader, $max, $seconds) = @_;
    $max = 16777216 unless defined $max && $max =~ /\A[1-9][0-9]{0,11}\z/;
    $seconds = 30 unless defined $seconds && $seconds =~ /\A[1-9][0-9]{0,3}\z/;
    my $ticks = $seconds * 10;
    # A listing that failed (no /dev/shmem/slogger2) is marked, so that the capture fails with the
    # reader's reason rather than take every set for new.
    my $before = qq{'$reader' -l >'$prefix.before' 2>'$prefix.err' || : >'$prefix.nolist'; ls /proc >'$prefix.pids' 2>/dev/null;};
    my $after = join(' ',
        q[{],
        qq{echo '$token before'; cat '$prefix.before' 2>/dev/null;},
        qq{echo '$token pids'; cat '$prefix.pids' 2>/dev/null;},
        qq{: >'$prefix.entries'; if [ ! -x '$reader' ]; then e=127; elif [ -e '$prefix.nolist' ]; then e=1;},
        # The reader runs in the background, watched every tenth of a second (QNX has no timeout
        # command), and is killed when its time runs out; the shell's own message about it goes
        # to /dev/null.
        qq{else '$reader' -e -N '$prefix.before' -P '$prefix.pids' >'$prefix.entries' 2>'$prefix.err' & r=\$!; i=0;},
        qq{while kill -0 \$r 2>/dev/null && [ \$i -lt $ticks ]; do sleep 0.1; i=\$((i + 1)); done;},
        q{if kill -0 $r 2>/dev/null; then { kill -KILL $r; wait $r; } 2>/dev/null; e=124; else wait $r; e=$?; fi; fi;},
        qq{echo "$token entries \$((\$(wc -l <'$prefix.entries'))) \$((\$(wc -c <'$prefix.entries')))";},
        qq{head -c $max '$prefix.entries'; echo;},
        qq{echo '$token stderr'; cat '$prefix.err' 2>/dev/null;},
        qq{echo "$token end \$e $seconds";},
        qq[} >'$prefix.part' 2>&1; mv -f '$prefix.part' '$prefix';],
        qq[rm -f '$prefix.before' '$prefix.pids' '$prefix.entries' '$prefix.err' '$prefix.nolist';]);
    return ($before, $after);
}

# The files next to <file prefix> that run_capture_script may leave on QNX, for a run that ended
# before it removed them.
sub run_capture_files {
    my ($prefix) = @_;
    return map { "'$prefix$_'" } '', '.part', '.before', '.pids', '.entries', '.err', '.nolist';
}

# Reads what run_capture_script wrote, and returns the run's log as
# { entries => [...], error => text or undef, size_omitted => n, limit => <max bytes> }: the entries
# of buffer sets that appeared during the run, of processes that weren't running when it started: the program (<pid>, whose name is <name>)
# and every process started meanwhile, its children whether they still run (in its process group or
# a session of their own: a daemon), or have exited. A process that was already running, such as
# io-sock, isn't the run's, even with a new buffer set; in a VM where other runs start programs at
# the same time, theirs are counted too: QNX keeps no record of an exited process's parent. When the
# reader printed more than the capture's <max bytes>, the complete entries within them are kept, and
# size_omitted counts the entries left out: the reader printed only the run's (-N, -P, -e), so each of
# its lines is one.
# Usage: Slog::run_log(<text>, <token>, <pid>, <name>, <max bytes>)
sub run_log {
    my ($text, $token, $pid, $name, $max) = @_;
    my %part;
    my $current;
    my ($status, $seconds);
    my ($lines, $bytes) = (0, 0);
    for my $line (split /\n/, $text // '', -1) {
        if (index($line, "$token ") == 0) {
            my $rest = substr($line, length("$token "));
            if ($rest =~ /\Aend (\d+)(?: (\d+))?/) { ($status, $seconds) = ($1, $2); $current = undef; next }
            if ($rest =~ /\A(before|pids|stderr)\z/) { $current = $1; $part{$1} = ''; next }
            if ($rest =~ /\Aentries (\d+) (\d+)\z/) { ($lines, $bytes) = ($1, $2); $current = 'entries'; $part{entries} = ''; next }
        }
        $part{$current} .= "$line\n" if defined $current;
    }
    return { entries => [], error => "the run's log wasn't read: the script that reads it on QNX didn't finish" }
        unless defined $status;
    return { entries => [], error => "qnx-mac's reader of the system log (qnx-mac-slog) isn't on QNX, so the log can't be read" }
        if $status == 127;
    return { entries => [], error => "qnx-mac's reader of the system log didn't finish within "
        . ($seconds // 30) . "s, so the run's log is missing (QNX_MAC_LOG_CAPTURE_SECONDS gives it longer)" }
        if $status == 124;
    if ($status != 0) {
        my $said = ($part{stderr} // '') =~ /([^\n]+)\n*\z/ ? $1 : '';
        $said =~ s/\Aqnx-mac-slog: //;
        return { entries => [], error => "qnx-mac's reader of the system log failed" . ($said ne '' ? ": $said" : " (status $status)") };
    }
    # The files listed before the program started, each name in hexadecimal.
    my %before = map { pack('H*', $_) => 1 } grep { /\A(?:[0-9a-f]{2})+\z/ } split /\n/, $part{before} // '';
    my %running = map { $_ => 1 } grep { /\A\d+\z/ } split /\n/, $part{pids} // '';
    # The entries' text ends with the newline the script added after it. Cut short, its last line is
    # incomplete, unless the cut fell at a line's end.
    my $head = $part{entries} // '';
    $head =~ s/\n\z//;
    my $cut = length($head) < $bytes;
    $head =~ s/[^\n]*\z// if $cut;
    my $complete = () = $head =~ /\n/g;
    my ($entries) = parse_text($head);
    my @kept;
    for my $e (@$entries) {
        next if $before{ $e->{file} } || $running{ $e->{pid} };
        $e->{process} = $name if defined $pid && $e->{pid} == $pid;
        push @kept, $e;
    }
    return { entries => \@kept, error => undef, size_omitted => $cut ? $lines - $complete : 0, limit => $max };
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
    $text .= cut_text($log) if $log->{size_omitted};
    return $text;
}

# What a cut capture lost: the reader printed more than a run brings back.
sub cut_text {
    my ($log) = @_;
    my $n = $log->{size_omitted};
    my $limit = defined $log->{limit} ? sprintf(' (%s)', size_text($log->{limit})) : '';
    return sprintf("qnx-mac: --log: the system log's entries passed what a run brings back%s: %d more entr%s left out\n",
        $limit, $n, $n == 1 ? 'y was' : 'ies were');
}

sub size_text {
    my ($bytes) = @_;
    return $bytes % 1048576 == 0 ? ($bytes / 1048576) . ' MB' : $bytes % 1024 == 0 ? ($bytes / 1024) . ' KB' : "$bytes bytes";
}

# run --json's "log" for a run's log: the newest entries whose messages fit in <max bytes> (run
# --max-output), how many were left out, and size_omitted: how many the capture's own limit left out.
sub run_log_json {
    my ($log, $max_bytes) = @_;
    return 'null' unless $log;
    my ($shown, $omitted) = select_last($log->{entries}, undef, $max_bytes);
    return entries_json(shown => $shown, matched => scalar @{ $log->{entries} }, omitted => $omitted,
        extra => ['size_omitted' => $log->{size_omitted} // 0], error => $log->{error});
}

1;
