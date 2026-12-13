#!/usr/bin/perl
# qnx-mac skill: installs the Agent Skill in skills/qnx-mac for coding agents outside this checkout.
# bin/qnx-mac runs it with the checkout's root first, then the command and its options:
#
#   skill-install.pl <qnx-mac root> install [--claude] [--codex | --agents] [--zip <file>] [--force] [--json]
#   skill-install.pl <qnx-mac root> uninstall [--claude] [--codex | --agents] [--json]
#   skill-install.pl <qnx-mac root> status [--json]
#
# The links are the install: ~/.claude/skills/qnx-mac for Claude Code and ~/.agents/skills/qnx-mac for
# Codex and the other tools that read the Agent Skills user folder, each a symbolic link to this
# checkout's skills/qnx-mac, so that the skill follows the checkout. A link is made only where nothing
# is; one that leads elsewhere is replaced only with --force; a directory or file of that name is never
# touched; uninstall removes only a link that leads to this checkout's skill. The zip, for Claude
# Desktop and claude.ai, is a copy with the skill's folder at its top, holding SKILL.md (with the short
# description of share/qnx-mac/skill-zip-description.txt) and references/*.md. See
# docs/design/skill-install.md.
#
# Exit status: 0; 1 when a target was refused or failed (the others are still done); 2 for a usage
# error. Only modules that come with macOS's Perl.
use strict;
use warnings;
use Cwd qw(abs_path getcwd);
use Errno qw(ENOENT ENOTDIR EEXIST);
use File::Basename qw(dirname basename);
use File::Compare ();
use File::Copy ();
use File::Find ();
use File::Path ();
use File::Temp ();
use JSON::PP ();

my $root = shift @ARGV;
my $command = shift @ARGV // '';

my $USAGE = <<'EOF';
usage: qnx-mac skill install [--claude] [--codex | --agents] [--zip <file>] [--force] [--json]
       qnx-mac skill uninstall [--claude] [--codex | --agents] [--json]
       qnx-mac skill status [--json]
EOF

my $json_out = JSON::PP->new->utf8->canonical;
my ($json, $force, $zip) = (0, 0, undef);
my %wanted;

# One JSON object with its keys in the order given. Usage: obj(key => value, ...)
sub obj {
    my @pairs = @_;
    my @parts;
    while (my ($key, $value) = splice(@pairs, 0, 2)) {
        my $encoded = ref $value eq 'SCALAR' ? $$value : JSON::PP->new->utf8->allow_nonref->canonical->encode($value);
        push @parts, JSON::PP->new->allow_nonref->encode($key) . ': ' . $encoded;
    }
    return '{' . join(', ', @parts) . '}';
}

# Stops before any target is touched: {"ok": false, "error": ...} or a message on standard error.
# Usage: fail(<message>, [<status>]): 1 by default, 2 for a usage error.
sub fail {
    my ($message, $status) = @_;
    chomp $message;
    if ($json) {
        print obj(ok => JSON::PP::false, command => $command, error => $message), "\n";
    } else {
        print STDERR "qnx-mac: $message\n";
    }
    exit($status // 1);
}
sub usage_error { fail($_[0] . ($json || $_[1] ? '' : "\n$USAGE"), 2) }

if ($command eq '-h' || $command eq '--help' || $command eq 'help' || $command eq '') {
    print $USAGE;
    exit($command eq '' ? 2 : 0);
}
$json = 1 if grep { $_ eq '--json' } @ARGV, $command;
# The command comes first, as in qnx-mac's other commands with subcommands (vm, core, vm forward):
# an option before it is a usage error that says where it goes.
if ($command =~ /\A-/) {
    my ($named) = grep { /\A(?:install|uninstall|status)\z/ } @ARGV;
    my $option = $command;
    $command = $named // '';
    usage_error("the command comes before its options: qnx-mac skill " . ($named // 'install|uninstall|status')
        . " $option");
}
usage_error("unknown skill command: $command") unless $command =~ /\A(?:install|uninstall|status)\z/;

while (@ARGV) {
    my $a = shift @ARGV;
    if ($a eq '--json') { $json = 1 }
    elsif ($a eq '--claude') { $wanted{claude} = 1 }
    elsif ($a eq '--codex' || $a eq '--agents') { $wanted{agents} = 1 }
    elsif ($a eq '--force') { $force = 1 }
    elsif ($a eq '--zip' || $a =~ /\A--zip=/) {
        my $v = $a eq '--zip' ? shift @ARGV : substr($a, 6);
        usage_error('--zip needs the file to write, such as ~/Downloads/qnx-mac.zip') unless defined $v && length $v;
        # An option where the file should be (--zip --json) would otherwise become a file named --json.
        usage_error("--zip needs the file to write, not an option: $v (for a file whose name starts with -, give ./$v)")
            if $v =~ /\A-/;
        usage_error('--zip takes one file') if defined $zip;
        $zip = $v;
    }
    elsif ($a eq '-h' || $a eq '--help') { print $USAGE; exit 0 }
    elsif ($a =~ /\A-/) { usage_error("unknown option for skill $command: $a") }
    else { usage_error("skill $command takes no arguments, only options: $a") }
}
usage_error("--zip is for skill install only: the zip is a copy you upload, which qnx-mac can't remove", 1)
    if defined $zip && $command ne 'install';
usage_error('--force is for skill install only: uninstall never removes what it didn\'t link', 1)
    if $force && $command ne 'install';
usage_error('skill status reports on every target: it takes only --json', 1) if $command eq 'status' && %wanted;

# The skill: this checkout's skills/qnx-mac (an installation's share/qnx-mac/skills/qnx-mac, which
# bin/qnx-mac passes in QNX_MAC_SKILL_DIR), by its real path, which is what a link must lead to.
my $skill_dir = $ENV{QNX_MAC_SKILL_DIR} // "$root/skills/qnx-mac";
my $skill = abs_path($skill_dir);
fail("this qnx-mac has no skill at $skill_dir/SKILL.md") unless defined $skill && -f "$skill/SKILL.md";
# What the links name: the real path in a checkout; in an installation, the path by its stable root
# (QNX_MAC_SKILL_LINK, Homebrew's opt prefix), which leads to the new version's skill after an upgrade
# rather than to a folder that brew cleanup removes. Only a path that leads to this skill.
my $skill_link = $ENV{QNX_MAC_SKILL_LINK} // $skill;
{
    my $leads = abs_path($skill_link);
    $skill_link = $skill unless $skill_link =~ m{\A/} && defined $leads && $leads eq $skill;
}

my $home = $ENV{HOME} // '';
fail('HOME isn\'t set, so there is no skills folder to link into') unless length $home;
fail("HOME is $home, which isn't an absolute path, so there is no skills folder to link into") unless $home =~ m{\A/};
fail("HOME is $home, which " . (-e $home ? "isn't a directory" : "doesn't exist") . ', so there is no skills folder to link into')
    unless -d $home;
$home =~ s{(?<=.)/+\z}{};

my %LINKS = (
    claude => { path => "$home/.claude/skills/qnx-mac", name => 'Claude Code' },
    agents => { path => "$home/.agents/skills/qnx-mac", name => 'Codex and Agent Skills tools' },
);
# No target named: both links. With only --zip, only the zip.
my @links = grep { $wanted{$_} } qw(claude agents);
@links = qw(claude agents) if !@links && !defined $zip;

# A path for messages: the home directory as ~.
sub tilde { my $p = shift; $p =~ s{\A\Q$home\E(?=/|\z)}{~}; return $p }

# What is at a link's path: absent, linked (leads to this checkout's skill), broken (a link to
# nothing), other (a link to something else), not_a_link (a directory or file), with the link's text
# and where it leads. Usage: inspect(<path>) -> {state, link_target, resolved}
sub inspect {
    my $path = shift;
    my @st = lstat $path;
    return { state => 'absent' } if !@st && ($! == ENOENT || $! == ENOTDIR);
    return { state => 'error', error => "couldn't look at " . tilde($path) . ": $!" } unless @st;
    my $resolved = abs_path($path);
    if (-l _) {
        my $target = readlink $path;
        return { state => 'linked', link_target => $target, resolved => $resolved }
            if defined $resolved && $resolved eq $skill;
        return { state => 'broken', link_target => $target } unless defined $resolved && -e $resolved;
        return { state => 'other', link_target => $target, resolved => $resolved };
    }
    # This checkout's skill folder itself, reached through a linked folder above it (a skills folder
    # that is a link to the checkout's skills/, say): installed, but not by a link of its own.
    return { state => 'linked', via_parent => 1, resolved => $resolved }
        if defined $resolved && $resolved eq $skill;
    return { state => 'not_a_link', kind => -d _ ? 'directory' : 'file' };
}

# Why a link's path can't be used, for install. Usage: refusal(<inspect result>, <path>)
sub refusal {
    my ($info, $path) = @_;
    my $where = tilde($path);
    if ($info->{state} eq 'not_a_link') {
        return "$where is a $info->{kind}, not a link: another skill named qnx-mac, or a copy of this one. "
            . 'qnx-mac never replaces it, even with --force; move it away yourself (to the Trash, say) and run this again';
    }
    if ($info->{state} eq 'broken') {
        return "$where is a link to $info->{link_target}, which doesn't exist any more (a checkout that moved?); "
            . 'pass --force to point it at this checkout';
    }
    return "$where is a link to $info->{link_target}, not to this checkout's skill ($skill): another qnx-mac "
        . 'checkout, or another skill named qnx-mac; pass --force to point it at this checkout instead';
}

# Points <path> at the skill: a new link next to it, renamed over it, so that the path is never
# missing and the old link (never what it led to) is what goes. Returns an error or undef.
sub replace_link {
    my $path = shift;
    my $temporary = dirname($path) . '/.qnx-mac-skill-link-' . $$;
    unlink $temporary;
    symlink($skill_link, $temporary) or return "couldn't make a link next to " . tilde($path) . ": $!";
    unless (rename($temporary, $path)) {
        my $error = $!;
        unlink $temporary;
        return "couldn't replace " . tilde($path) . ": $error";
    }
    return undef;
}

# A JSON file's contents, or undef if it can't be read or isn't JSON. Usage: read_json(<path>)
sub read_json {
    my $path = shift;
    open(my $fh, '<', $path) or return undef;
    my $text = do { local $/; <$fh> };
    close $fh;
    my $value = eval { JSON::PP->new->utf8->relaxed->decode($text // '') };
    return ref $value eq 'HASH' ? $value : undef;
}

# Whether an MCP server entry runs a qnx-mac MCP server that serves this skill: a
# <checkout>/bin/qnx-mac run as `mcp serve` (what qnx-mac mcp install writes), of this checkout or of
# another whose server serves skills too (it has mcp/src/skills.rs and the skill). Usage:
# serves_skill(<entry>) -> the command, or undef
sub serves_skill {
    my $entry = shift;
    return undef unless ref $entry eq 'HASH' && defined $entry->{command} && !ref $entry->{command};
    my $command = $entry->{command};
    my $args = $entry->{args};
    return undef unless $command =~ m{/bin/qnx-mac\z} && ref $args eq 'ARRAY' && @$args >= 2
        && ($args->[0] // '') eq 'mcp' && ($args->[1] // '') eq 'serve';
    my $real = abs_path($command);
    return undef unless defined $real;
    my $checkout = dirname(dirname($real));
    my $own = abs_path($root);
    return $command if defined $own && $checkout eq $own;
    # Another checkout, or an installation (its skill in share/qnx-mac/skills and its server built).
    return $command if -f "$checkout/skills/qnx-mac/SKILL.md" && -f "$checkout/mcp/src/skills.rs";
    return -f "$checkout/share/qnx-mac/skills/qnx-mac/SKILL.md" && -x "$checkout/libexec/qnx-mac/qnx-mac-mcp" ? $command : undef;
}

# Claude Code's configuration, as its documentation describes it (code.claude.com/docs/en/mcp, read
# 2026-12-10: "Scope hierarchy and precedence", "Disable a server without removing it", "Project
# server approvals and workspace trust"; settings-reference: disabledMcpjsonServers,
# enabledMcpjsonServers, enableAllProjectMcpServers; permissions: workspace trust):
#
# - Servers have three scopes: local (projects.<root>.mcpServers in ~/.claude.json), project
#   (.mcp.json) and user (mcpServers in ~/.claude.json); ~/.claude.json is
#   $CLAUDE_CONFIG_DIR/.claude.json when that is set. A name defined in more than one is taken whole
#   from the first of local, project, user; the others' entries of that name aren't used.
# - projects.<root>.disabledMcpServers in ~/.claude.json names the servers turned off for the
#   project in /mcp. Its documentation names user-configured servers; it is applied to every scope
#   here, so that a server is never said to be used when it may not be.
# - A .mcp.json server is rejected by disabledMcpjsonServers in any settings file, and is used only
#   once approved, by enabledMcpjsonServers or enableAllProjectMcpServers: from the user's
#   settings.json (~/.claude, or $CLAUDE_CONFIG_DIR), and from the project's .claude/settings.json
#   and .claude/settings.local.json only once the project is trusted (hasTrustDialogAccepted).
#
# Where those are, and what the documentation leaves out, is as Claude Code 2.1.345 does it, checked
# with claude mcp get in scratch homes on 2026-12-10, for claude started in the current directory:
# - <root> is the main checkout's top in a git working tree (a linked worktree's too), else the
#   current directory (project_dirs);
# - the .mcp.json files are the current directory's and every parent's, the nearest's entry first for
#   each name, and one that isn't JSON is skipped;
# - the project is trusted when projects.<directory>.hasTrustDialogAccepted is true for <root>, the
#   current directory or a parent of it up to the top of its git working tree;
# - the project's settings are the current directory's .claude/settings.json, and the
#   .claude/settings.local.json of the current directory and of <root>;
# - only an approved .mcp.json entry hides the user scope's of the same name: a pending or rejected
#   one hides nothing, whereas a local entry turned off with disabledMcpServers still does.
#
# Managed settings and policies, plugins and connectors aren't read. It only reads the files: claude
# mcp get would start every server.

# The members named in %$want of the JSON object at pos($$text), as [offset, length] of their values'
# text, or undef if it isn't an object. Usage: scan_object(\$text, {name => 1, ...}).
# ~/.claude.json grows with every project Claude Code has opened (tens of MB); status needs only two
# of its members, so it skips the others' values without decoding them.
sub scan_object {
    my ($text, $want) = @_;
    my %found;
    return undef unless $$text =~ /\G\s*\{\s*/gc;
    return \%found if $$text =~ /\G\}/gc;
    while (1) {
        my $at = pos($$text);
        return undef unless skip_string($text);
        my $key = eval { JSON::PP->new->utf8->allow_nonref->decode(substr($$text, $at, pos($$text) - $at)) };
        return undef unless defined $key && $$text =~ /\G\s*:\s*/gc;
        my $start = pos($$text);
        return undef unless skip_value($text);
        $found{$key} = [$start, pos($$text) - $start] if $want->{$key};
        next if $$text =~ /\G\s*,\s*/gc;
        return \%found if $$text =~ /\G\s*\}/gc;
        return undef;
    }
}

# Perl stops a repeated group such as (?:a|b)*+ after 65,534 repeats without failing the match, so
# that one pass of the patterns below may end early on valid JSON: in a string with more than about
# 32,000 escapes, or in a list of more than about 32,000 items, with a warning. Each scan repeats
# its pattern until it ends where JSON says, or makes no progress, and silences that warning.

# Moves pos($$text) past the JSON string there. Returns false if there is none.
sub skip_string {
    my $text = shift;
    no warnings "regexp";
    return 0 unless $$text =~ /\G"/gc;
    while (1) {
        my $at = pos($$text);
        $$text =~ /\G(?:[^"\\]++|\\.)*+/gcs;
        return 1 if $$text =~ /\G"/gc;
        return 0 if pos($$text) == $at;
    }
}

# Moves pos($$text) past the JSON value there. Returns false if there is none.
sub skip_value {
    my $text = shift;
    no warnings "regexp";
    return skip_string($text) if substr($$text, pos($$text) // 0, 1) eq '"';
    return 1 if $$text =~ /\G(?:true|false|null|-?[0-9][0-9.eE+-]*)/gc;
    return 0 unless $$text =~ /\G[\[{]/gc;
    my $depth = 1;
    while ($depth) {
        # Everything up to the next bracket that isn't in a string.
        my $at = pos($$text);
        $$text =~ /\G(?:[^"\[\]{}]++|"(?:[^"\\]++|\\.)*+")*+/gcs;
        if ($$text =~ /\G[\[{]/gc) {
            $depth++;
        } elsif ($$text =~ /\G[\]}]/gc) {
            $depth--;
        } elsif (substr($$text, pos($$text), 1) eq '"') {
            # A string too long for the pattern's repeats.
            return 0 unless skip_string($text);
        } elsif (pos($$text) == $at) {
            return 0;
        }
    }
    return 1;
}

# What status needs of ~/.claude.json: {servers => mcpServers or undef, projects => {<directory> =>
# projects.<directory>}} for the directories that have an object there, or undef if the file can't be
# read or isn't a JSON object. Usage: claude_json(<path>, <directory>...)
sub claude_json {
    my ($path, @dirs) = @_;
    open(my $fh, '<:raw', $path) or return undef;
    my $text = do { local $/; <$fh> };
    close $fh;
    return undef unless defined $text;
    pos($text) = 0;
    my $top = scan_object(\$text, { mcpServers => 1, projects => 1 });
    my $projects;
    if ($top && $top->{projects}) {
        pos($text) = $top->{projects}[0];
        $projects = scan_object(\$text, { map { ($_ => 1) } @dirs });
    }
    # A scan that didn't get to the end: the whole file decoded, never "no server" from a scan that
    # gave up. Slow for a large file (16 s at 62 MB), but only for one the scan can't read.
    if (!$top || ($top->{projects} && !$projects)) {
        my $all = eval { JSON::PP->new->utf8->decode($text) };
        return undef unless ref $all eq 'HASH';
        my $in = ref $all->{projects} eq 'HASH' ? $all->{projects} : {};
        return { servers => ref $all->{mcpServers} eq 'HASH' ? $all->{mcpServers} : undef,
                 projects => { map { ref $in->{$_} eq 'HASH' ? ($_ => $in->{$_}) : () } @dirs } };
    }
    my $decode = sub {
        my $at = shift or return undef;
        my $value = eval { JSON::PP->new->utf8->decode(substr($text, $at->[0], $at->[1])) };
        return ref $value eq 'HASH' ? $value : undef;
    };
    my %entries;
    for my $dir ($projects ? @dirs : ()) {
        my $entry = $decode->($projects->{$dir});
        $entries{$dir} = $entry if $entry;
    }
    return { servers => $decode->($top->{mcpServers}), projects => \%entries };
}

# Where Claude Code started in <directory> looks for a project's configuration, as Claude Code
# 2.1.345 does (checked with claude mcp get): {root => the directory that keys its local servers and
# whose .claude/settings.local.json counts, top => the top of its git working tree}. In a git working tree the
# root is the main checkout's top (a linked worktree's too, found through its .git file's gitdir and
# that directory's commondir), outside one the directory itself. Usage: project_dirs(<directory>)
sub project_dirs {
    my $cwd = shift;
    my $top;
    for (my $dir = $cwd; ; $dir = dirname($dir)) {
        if (-e "$dir/.git") {
            $top = $dir;
            last;
        }
        last if $dir eq dirname($dir);
    }
    return { root => $cwd, top => $cwd } unless defined $top;
    my $root = $top;
    if (-f "$top/.git" && open(my $fh, '<', "$top/.git")) {
        my $line = <$fh> // '';
        close $fh;
        if ($line =~ /\Agitdir:\s*(.*?)\s*\z/) {
            my $gitdir = $1;
            $gitdir = "$top/$gitdir" unless $gitdir =~ m{\A/};
            if (open(my $common, '<', "$gitdir/commondir")) {
                my $dir = <$common> // '';
                close $common;
                chomp $dir;
                my $real = length $dir ? abs_path($dir =~ m{\A/} ? $dir : "$gitdir/$dir") : undef;
                $root = dirname($real) if defined $real && basename($real) eq '.git';
            }
        }
    }
    return { root => $root, top => $top };
}

# The names in a list of server names, or none if it isn't one.
sub names {
    my $list = shift;
    return ref $list eq 'ARRAY' ? grep { defined && !ref } @$list : ();
}

# Whether a JSON value is true.
sub is_true {
    my $value = shift;
    return JSON::PP::is_bool($value) && $value;
}

# The entries in Claude Code's configuration that run a qnx-mac MCP server serving this skill, which
# Claude Code 2.1.331 and later lists as <name>:qnx-mac: (used, unused), each a list of
# {name, scope, config, command}, the unused with the reason Claude Code doesn't use them, both in
# precedence order (local, project, user).
sub claude_mcp_servers {
    my $config_dir = length($ENV{CLAUDE_CONFIG_DIR} // '') ? $ENV{CLAUDE_CONFIG_DIR} : undef;
    my $user = ($config_dir // $home) . '/.claude.json';
    my $settings_dir = $config_dir // "$home/.claude";
    my $cwd = getcwd();
    my $where = defined $cwd ? project_dirs($cwd) : undef;
    # The current directory and its parents, nearest first, and those up to the git top.
    my (@up, @in_tree);
    for (my $dir = $cwd; defined $dir; $dir = $dir eq dirname($dir) ? undef : dirname($dir)) {
        push @up, $dir;
    }
    for my $dir (@up) {
        push @in_tree, $dir;
        last if $dir eq $where->{top};
    }
    my $root = $where ? $where->{root} : undef;
    my $claude = claude_json($user, @in_tree, defined $root ? $root : ());
    my $projects = $claude ? $claude->{projects} : {};
    my $project = defined $root ? $projects->{$root} : undef;
    my @scopes;
    push @scopes, ['local', $user, $project->{mcpServers}] if $project;
    for my $dir (@up) {
        my $mcp = read_json("$dir/.mcp.json") or next;
        push @scopes, ['project', "$dir/.mcp.json", $mcp->{mcpServers}];
    }
    push @scopes, ['user', $user, $claude->{servers}] if $claude;

    my $trusted = grep { $projects->{$_} && is_true($projects->{$_}{hasTrustDialogAccepted}) } @in_tree, defined $root ? $root : ();
    my @settings = (["$settings_dir/settings.json", 1]);
    if (defined $cwd) {
        push @settings, ["$cwd/.claude/settings.json", $trusted];
        push @settings, ["$_/.claude/settings.local.json", $trusted] for $cwd, $root eq $cwd ? () : $root;
    }
    my (%rejected, %approved, $approve_all);
    for my $file (@settings) {
        my $settings = read_json($file->[0]) or next;
        $rejected{$_} //= $file->[0] for names($settings->{disabledMcpjsonServers});
        next unless $file->[1];
        $approved{$_} = 1 for names($settings->{enabledMcpjsonServers});
        $approve_all = 1 if is_true($settings->{enableAllProjectMcpServers});
    }
    my %disabled = map { ($_ => 1) } names($project ? $project->{disabledMcpServers} : undef);

    my (%defined, @used, @unused);
    for my $place (@scopes) {
        my ($scope, $config, $servers) = @$place;
        next unless ref $servers eq 'HASH';
        for my $name (sort keys %$servers) {
            my $command = serves_skill($servers->{$name});
            my $above = $defined{$name};
            my $unapproved = $scope ne 'project' ? undef
                : defined $rejected{$name} ? 'rejected by disabledMcpjsonServers in ' . tilde($rejected{$name})
                : !$approve_all && !$approved{$name} ? 'not approved yet: claude asks to approve it when it starts here'
                : undef;
            # A .mcp.json entry that isn't approved hides no entry below it.
            $defined{$name} //= { scope => $scope, serves => defined $command } unless defined $unapproved;
            next unless defined $command;
            # A copy of an entry above that serves the skill too: that one is the server.
            next if $above && $above->{serves};
            my %server = (name => $name, scope => $scope, config => $config, command => $command);
            my $reason = $above
                ? "Claude Code uses the $above->{scope} scope's $name instead, which doesn't serve the skill"
                : $disabled{$name} ? 'turned off for this project in /mcp (disabledMcpServers in ' . tilde($user) . ')'
                : $unapproved;
            if (defined $reason) {
                push @unused, { %server, reason => $reason };
            } else {
                push @used, \%server;
            }
        }
    }
    return (\@used, \@unused);
}

# The note status adds to Claude Code's link when an MCP server serves the skill too.
# Usage: mcp_note(<server>, <state>)
sub mcp_note {
    my ($server, $state) = @_;
    my $listed = "$server->{name}:qnx-mac";
    my $from = "the MCP server $server->{name} in Claude Code's $server->{scope} configuration (" . tilde($server->{config}) . ')';
    return "not needed: Claude Code gets this skill as $listed from $from, except in claude -p and cloud sessions"
        if $state eq 'absent' || $state eq 'broken';
    return "Claude Code lists this skill twice, as qnx-mac and as $listed from $from: "
        . 'qnx-mac skill uninstall --claude keeps the server\'s (keep the link if you use claude -p or cloud sessions, '
        . 'which don\'t load a server\'s skills)' if $state eq 'linked';
    return "Claude Code lists the skill this link leads to as qnx-mac, and this checkout's as $listed from $from"
        if $state eq 'other';
    return "Claude Code lists what is here as qnx-mac if it is a skill, and this checkout's as $listed from $from"
        if $state eq 'not_a_link';
    return "Claude Code gets this skill as $listed from $from; whether it lists another as qnx-mac here couldn't be checked";
}

# The note status adds when a qnx-mac MCP server that serves the skill is configured but Claude Code
# won't use it. Usage: unused_note(<server>)
sub unused_note {
    my $server = shift;
    return "the MCP server $server->{name} in Claude Code's $server->{scope} configuration ("
        . tilde($server->{config}) . ") serves this skill, but Claude Code won't use it here: $server->{reason}";
}

# status: adds to a target's result the qnx-mac MCP servers in Claude Code's configuration that serve
# the skill, for the Claude Code target, and the note that says what that means for the link.
# Usage: add_mcp_servers(<result>, <target>)
sub add_mcp_servers {
    my ($r, $key) = @_;
    my ($used, $unused) = $key eq 'claude' ? claude_mcp_servers() : ([], []);
    $r->{mcp_server} = $used->[0];
    $r->{mcp_servers_unused} = $unused;
    my @notes = $r->{mcp_server} ? mcp_note($r->{mcp_server}, $r->{state}) : map { unused_note($_) } @$unused;
    $r->{note} = join('; ', grep { defined } $r->{note}, @notes) if @notes;
}

# install, uninstall or status for one link. Returns the target's result.
sub do_link {
    my $key = shift;
    my $path = $LINKS{$key}{path};
    my $info = inspect($path);
    my %r = (target => $key, path => $path, ok => JSON::PP::true, changed => JSON::PP::false,
             state => $info->{state}, link_target => $info->{link_target}, previous => undef, error => undef, note => undef);
    if ($info->{state} eq 'error') {
        @r{qw(ok state error)} = (JSON::PP::false, 'unknown', $info->{error});
        add_mcp_servers(\%r, $key) if $command eq 'status';
        return \%r;
    }
    $r{note} = 'this checkout\'s skill folder itself, reached through a link above it' if $info->{via_parent};

    if ($command eq 'status') {
        $r{note} //= 'a link to another skill named qnx-mac or another checkout' if $info->{state} eq 'other';
        $r{note} //= 'a link to a path that doesn\'t exist any more' if $info->{state} eq 'broken';
        add_mcp_servers(\%r, $key);
        return \%r;
    }

    if ($command eq 'uninstall') {
        if ($info->{state} eq 'linked' && $info->{via_parent}) {
            @r{qw(ok error)} = (JSON::PP::false, tilde($path) . ' isn\'t a link of its own but this checkout\'s skill folder, '
                . 'reached through a link above it; remove that link yourself');
        } elsif ($info->{state} eq 'linked') {
            if (unlink $path) {
                @r{qw(state changed previous link_target)} = ('absent', JSON::PP::true, $info->{link_target}, undef);
            } else {
                @r{qw(ok error)} = (JSON::PP::false, "couldn't remove " . tilde($path) . ": $!");
            }
        } elsif ($info->{state} ne 'absent') {
            $r{note} = 'left alone: ' . ($info->{state} eq 'not_a_link' ? "a $info->{kind}, not a link"
                : "a link to $info->{link_target}, not to this checkout");
        }
        return \%r;
    }

    # install
    return \%r if $info->{state} eq 'linked';
    if ($info->{state} eq 'absent') {
        my $dir = dirname($path);
        unless (-d $dir) {
            my $error;
            File::Path::make_path($dir, { error => \$error });
            unless (-d $dir) {
                my ($detail) = map { values %$_ } @{$error // []};
                @r{qw(ok error)} = (JSON::PP::false, "couldn't create " . tilde($dir) . ': ' . ($detail // 'not a directory'));
                return \%r;
            }
            $r{note} = 'created ' . tilde($dir);
        }
        if (symlink($skill_link, $path)) {
            @r{qw(state changed link_target)} = ('linked', JSON::PP::true, $skill_link);
            return \%r;
        }
        my $error = $!;
        # Another install made it meanwhile: fine if it leads here.
        my $again = inspect($path);
        if ($error == EEXIST && $again->{state} eq 'linked') {
            $r{link_target} = $again->{link_target};
            @r{qw(state)} = ('linked');
            return \%r;
        }
        @r{qw(ok error)} = (JSON::PP::false, "couldn't link " . tilde($path) . ": $error");
        return \%r;
    }
    if (($info->{state} eq 'other' || $info->{state} eq 'broken') && $force) {
        my $error = replace_link($path);
        if (defined $error) {
            @r{qw(ok error)} = (JSON::PP::false, $error);
        } else {
            @r{qw(state changed previous link_target)} = ('linked', JSON::PP::true, $info->{link_target}, $skill_link);
        }
        return \%r;
    }
    @r{qw(ok error)} = (JSON::PP::false, refusal($info, $path));
    return \%r;
}

# A command's standard output, with its standard error dropped, or undef if it failed.
# Usage: output(<command>, <args>...)
sub output {
    my @command = @_;
    my $pid = open(my $pipe, '-|');
    return undef unless defined $pid;
    if (!$pid) {
        open(STDERR, '>', '/dev/null');
        exec(@command) or exit 127;
    }
    my $text = do { local $/; <$pipe> } // '';
    close $pipe;
    return $? == 0 ? $text : undef;
}

# The entries of a zip file, or undef if it isn't one.
sub zip_entries {
    my $text = output('/usr/bin/unzip', '-Z1', shift);
    return defined $text ? [split /\n/, $text] : undef;
}

# The files the zip holds, relative to the skill's folder: SKILL.md and references/*.md, the skill's
# own files, never whatever else lies in the folder (an editor's backup, .DS_Store, a zip written
# there). A symbolic link anywhere in the folder is refused: the zip is a copy, which would hold what
# the link leads to. Returns (\@files) or (undef, <error>).
sub skill_files {
    my @symlinks;
    File::Find::find({ no_chdir => 1, wanted => sub { push @symlinks, $File::Find::name if -l $File::Find::name } }, $skill);
    if (@symlinks) {
        my $first = substr($symlinks[0], length($skill) + 1);
        return (undef, "the skill's folder holds a symbolic link, $first" . (@symlinks > 1 ? ' (and ' . (@symlinks - 1) . ' more)' : '')
            . ', and the zip is a copy of the skill\'s own files, so qnx-mac doesn\'t follow it: put the file itself there, or remove the link');
    }
    my @files = ('SKILL.md');
    if (opendir(my $d, "$skill/references")) {
        push @files, map { "references/$_" } sort grep { /\A[^.].*\.md\z/ && -f "$skill/references/$_" } readdir $d;
        closedir $d;
    }
    return (\@files);
}

# The entries --zip writes for those files, in its order: the folders, then the files in each.
sub zip_entry_list {
    my $files = shift;
    my @top = grep { !m{/} } @$files;
    my @references = grep { m{\Areferences/} } @$files;
    return ('qnx-mac/', (map { "qnx-mac/$_" } @top), (@references ? 'qnx-mac/references/' : ()), map { "qnx-mac/$_" } @references);
}

# The short description the zip's SKILL.md carries, kept outside the skill's folder so that it is
# neither zipped nor read as part of the skill. Claude's upload asks for at most 200 characters;
# Claude Code and Codex read the full description through the links.
my $ZIP_DESCRIPTION = "$root/share/qnx-mac/skill-zip-description.txt";

# The zip's SKILL.md: the skill's, with the short description in place of its own.
# Returns (<text>) or (undef, <error>).
sub zip_skill_md {
    open(my $fh, '<:raw', $ZIP_DESCRIPTION) or return (undef, "couldn't read the zip's description, $ZIP_DESCRIPTION: $!");
    my $short = do { local $/; <$fh> } // '';
    close $fh;
    $short =~ s/\n\z//;
    my $text = $short;
    my $chars = utf8::decode($text) ? length $text : undef;
    # A plain YAML value: no ": " or " #", no indicator first, and the specification's no < or >.
    return (undef, "$ZIP_DESCRIPTION must be one line of 1 to 200 characters of UTF-8, a plain YAML value with no ': ', ' #', < or >")
        unless defined $chars && $chars >= 1 && $chars <= 200 && $short !~ /[\n<>]|: | #|:\z|\s\z/
            && $short !~ m{\A[-?:,\[\]{}#&*!|>'"%@`\s]};
    open($fh, '<:raw', "$skill/SKILL.md") or return (undef, "couldn't read $skill/SKILL.md: $!");
    my @lines = <$fh>;
    close $fh;
    my ($end) = grep { $lines[$_] eq "---\n" } 1 .. $#lines;
    my @at = defined $end ? grep { $lines[$_] =~ /\Adescription: / } 1 .. $end - 1 : ();
    return (undef, "$skill/SKILL.md has no frontmatter with one description line to put the zip's short one in")
        unless @lines && $lines[0] eq "---\n" && @at == 1;
    $lines[$at[0]] = "description: $short\n";
    return (join '', @lines);
}

# Why --zip won't replace an existing file without --force, or undef when it may: only a zip of this
# skill as --zip writes it, with the same entries and a SKILL.md named qnx-mac (an older one, whose
# text differs), is replaced; another skill's zip, or one with other files, is the person's.
sub zip_refusal {
    my ($file, $files) = @_;
    my $not = ' exists and isn\'t a zip of the qnx-mac skill';
    my $entries = -f $file && !-l $file ? zip_entries($file) : undef;
    return $not unless $entries && @$entries;
    my $md = output('/usr/bin/unzip', '-p', $file, 'qnx-mac/SKILL.md');
    return $not unless defined $md && $md =~ /\A---\n(.*?\n)---\n/s && $1 =~ /^name: qnx-mac$/m;
    return ' is a zip of a qnx-mac skill whose files aren\'t this one\'s (an older qnx-mac\'s, or a changed copy)'
        unless join("\0", sort @$entries) eq join("\0", sort(zip_entry_list($files)));
    return undef;
}

my ($zip_temporary, $zip_staging);
sub zip_cleanup {
    unlink $zip_temporary if defined $zip_temporary;
    File::Path::remove_tree($zip_staging) if defined $zip_staging;
    ($zip_temporary, $zip_staging) = (undef, undef);
}
$SIG{INT} = sub { zip_cleanup(); exit 130 };
$SIG{TERM} = sub { zip_cleanup(); exit 143 };
$SIG{HUP} = sub { zip_cleanup(); exit 129 };

# Writes the zip: the skill's folder, named qnx-mac, at the top, as Claude's upload asks, holding the
# skill's own files with the short description in SKILL.md.
sub do_zip {
    my %r = (target => 'zip', path => undef, ok => JSON::PP::false, changed => JSON::PP::false, state => 'absent',
             replaced => JSON::PP::false, bytes => undef, files => undef, error => undef,
             note => 'a copy of the skill as it is now: it doesn\'t update itself. Upload it in Claude (Plugins, Add, '
                 . 'Upload plugin; in older versions Customize, Skills, +, Create skill, Upload a skill), and write and upload it again after updating qnx-mac');
    my $path = $zip;
    $path =~ s{\A~(?=/|\z)}{$home};
    $path = getcwd() . "/$path" unless $path =~ m{\A/};
    $path .= 'qnx-mac.zip' if $path =~ m{/\z};
    $path .= '/qnx-mac.zip' if -d $path;
    my $dir = dirname($path);
    $r{path} = $path;
    unless (-d $dir) {
        $r{error} = 'there is no folder ' . tilde($dir) . ' to write the zip in';
        return \%r;
    }
    $path = abs_path($dir) . '/' . basename($path);
    $dir = dirname($path);
    $r{path} = $path;
    if (index($path, "$skill/") == 0) {
        $r{error} = tilde($path) . ' is inside the skill\'s own folder, where the zip would become part of the skill; '
            . 'write it somewhere else, such as ~/Downloads';
        return \%r;
    }
    my $existing = -e $path || -l $path;
    if ($existing && -d $path) {
        $r{error} = tilde($path) . ' is a directory';
        return \%r;
    }
    my ($files, $why) = skill_files();
    unless ($files) {
        $r{error} = $why;
        return \%r;
    }
    if ($existing && !$force) {
        my $refusal = zip_refusal($path, $files);
        if (defined $refusal) {
            $r{error} = tilde($path) . "$refusal; qnx-mac doesn't overwrite it unless you pass --force (or give another file)";
            $r{state} = 'other';
            return \%r;
        }
    }
    unless (-x '/usr/bin/zip') {
        $r{error} = 'writing the zip needs /usr/bin/zip, which macOS provides';
        return \%r;
    }
    if (basename($skill) ne 'qnx-mac') {
        $r{error} = "the skill's folder is named " . basename($skill) . ', and Claude wants it named after the skill, qnx-mac';
        return \%r;
    }
    my ($skill_md, $md_error) = zip_skill_md();
    unless (defined $skill_md) {
        $r{error} = $md_error;
        return \%r;
    }

    # The copy to zip, in a folder of its own: SKILL.md rewritten, the references copied. Each file
    # keeps its source's time (SKILL.md the later of its own and the short description's), and each
    # folder the newest of its files', so that the same skill gives the same bytes.
    $zip_staging = File::Temp::tempdir('qnx-mac-skill-XXXXXX', TMPDIR => 1);
    my $top = "$zip_staging/qnx-mac";
    my $copy_error;
    for my $folder ($top, grep({ m{\Areferences/} } @$files) ? "$top/references" : ()) {
        mkdir($folder, 0755) or $copy_error //= "couldn't make $folder: $!";
    }
    my %newest;
    for my $f (@$files) {
        last if defined $copy_error;
        my $mtime = (stat "$skill/$f")[9];
        if ($f eq 'SKILL.md') {
            my $described = (stat $ZIP_DESCRIPTION)[9];
            $mtime = $described if $described > $mtime;
            if (open(my $out, '>:raw', "$top/$f")) {
                print $out $skill_md;
                close($out) or $copy_error = "couldn't write $top/$f: $!";
            } else {
                $copy_error = "couldn't write $top/$f: $!";
            }
        } else {
            File::Copy::copy("$skill/$f", "$top/$f") or $copy_error = "couldn't copy $skill/$f: $!";
        }
        chmod 0644, "$top/$f";
        utime $mtime, $mtime, "$top/$f";
        my $folder = dirname("$top/$f");
        $newest{$folder} = $mtime if !defined $newest{$folder} || $mtime > $newest{$folder};
    }
    $newest{$top} = $newest{"$top/references"} if defined $newest{"$top/references"}
        && (!defined $newest{$top} || $newest{"$top/references"} > $newest{$top});
    utime $newest{$_}, $newest{$_}, $_ for keys %newest;
    if (defined $copy_error) {
        zip_cleanup();
        $r{error} = $copy_error;
        return \%r;
    }

    $zip_temporary = "$dir/.qnx-mac-skill-$$.zip";
    unlink $zip_temporary;
    # zip runs in the copy's folder, so that each entry starts with qnx-mac/, and is given each entry
    # (no -r): only those go in. -X leaves out macOS's extended attributes and other extra fields;
    # ZIPOPT, which would add options of the person's own, is unset.
    my @entries = zip_entry_list($files);
    my $pid = fork;
    if (defined $pid && !$pid) {
        chdir $zip_staging or exit 126;
        delete @ENV{qw(ZIPOPT ZIP)};
        open(STDOUT, '>', '/dev/null');
        exec('/usr/bin/zip', '-q', '-X', $zip_temporary, @entries) or exit 127;
    }
    waitpid($pid, 0) if defined $pid;
    my $zip_status = $?;
    File::Path::remove_tree($zip_staging);
    $zip_staging = undef;
    if (!defined $pid || $zip_status != 0) {
        zip_cleanup();
        $r{error} = 'zip couldn\'t write the skill\'s zip in ' . tilde($dir) . ' (exit status ' . (($zip_status >> 8) || $zip_status) . ')';
        return \%r;
    }
    $r{files} = scalar @$files;
    if ($existing && -f $path && File::Compare::compare($zip_temporary, $path) == 0) {
        unlink $zip_temporary;
    } elsif (!rename($zip_temporary, $path)) {
        $r{error} = "couldn't write " . tilde($path) . ": $!";
        zip_cleanup();
        return \%r;
    } else {
        $r{changed} = JSON::PP::true;
        $r{replaced} = $existing ? JSON::PP::true : JSON::PP::false;
    }
    $zip_temporary = undef;
    $r{bytes} = -s $path;
    @r{qw(ok state)} = (JSON::PP::true, 'written');
    return \%r;
}

my @results = map { do_link($_) } @links;
push @results, do_zip() if defined $zip;
my $ok = !grep { !$_->{ok} } @results;

if ($json) {
    my @targets = map {
        my $t = $_;
        my @keys = $t->{target} eq 'zip'
            ? qw(target path ok state changed replaced bytes files error note)
            : (qw(target path ok state changed link_target previous error note),
               $command eq 'status' ? qw(mcp_server mcp_servers_unused) : ());
        my $server = $t->{mcp_server};
        my $unused = '[' . join(', ', map { my $u = $_; obj(map { ($_ => $u->{$_}) } qw(name scope config command reason)) }
            @{ $t->{mcp_servers_unused} // [] }) . ']';
        obj(map { ($_ => $_ eq 'mcp_server' && $server ? \obj(map { ($_ => $server->{$_}) } qw(name scope config command))
                       : $_ eq 'mcp_servers_unused' ? \$unused : $t->{$_}) } @keys);
    } @results;
    print obj(ok => $ok ? JSON::PP::true : JSON::PP::false, command => $command, skill => $skill_link,
              targets => \('[' . join(', ', @targets) . ']')), "\n";
} else {
    for my $t (@results) {
        my $name = $t->{target} eq 'zip' ? 'Claude Desktop and claude.ai' : $LINKS{$t->{target}}{name};
        my $where = tilde($t->{path});
        if (!$t->{ok}) {
            print STDERR "qnx-mac: $name: $t->{error}\n";
            next;
        }
        my $line;
        if ($t->{target} eq 'zip') {
            $line = ($t->{changed} ? ($t->{replaced} ? 'replaced' : 'wrote') : 'unchanged') . " $where ($t->{files} files, $t->{bytes} bytes); $t->{note}";
        } elsif ($command eq 'status') {
            my %says = (linked => 'installed', absent => 'not installed', broken => 'a broken link',
                        other => 'another skill', not_a_link => 'not a link');
            $line = "$says{$t->{state}}: $where" . (defined $t->{link_target} ? " -> $t->{link_target}" : '');
        } elsif ($command eq 'uninstall') {
            $line = $t->{changed} ? "removed $where" : $t->{state} eq 'absent' ? "not installed at $where" : "$where $t->{note}";
        } else {
            $line = ($t->{changed} ? (defined $t->{previous} ? 'relinked' : 'linked') : 'already linked') . " $where -> $skill_link";
            $line .= " (it led to $t->{previous})" if defined $t->{previous};
        }
        $line .= "; $t->{note}" if defined $t->{note} && $t->{target} ne 'zip' && $command ne 'uninstall';
        print "$name: $line\n";
    }
    if ($command eq 'install' && $ok && grep { $_->{target} ne 'zip' && $_->{changed} } @results) {
        print "Agents see the skill in their next session.\n";
    }
}
exit($ok ? 0 : 1);
