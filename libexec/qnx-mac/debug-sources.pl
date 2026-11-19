#!/usr/bin/perl
# Decides what to mount read-only in the GDB container so that a program's sources are found at the
# same absolute paths as on the Mac. Reads source file paths, one per line, on standard input (what
# llvm-dwarfdump --show-sources prints) and prints the absolute paths to mount, one per line: a
# directory is mounted as it is, a file as a copy (bin/qnx-mac's debug_mount_copy); a directory reached
# through a link, and a file whose real path isn't its path, as the real path, a tab, and the path to
# mount it at.
#
# The paths come from the program's debug information, which whoever built the program controls, so
# they decide nothing on their own:
#   - the roots are the program's directory and the current directory, unless one is the home
#     directory, a directory above it, a whole disk (/Volumes/<name>, /System/Volumes/Data), /Users,
#     /Users/Shared, /private or the temporary directory itself ($TMPDIR, /tmp, /var/folders/<x>/<y>/T),
#     by its path, by its real one (with symbolic links followed) or by its device and inode (the same
#     directory under another name, /System/Volumes/Data/private; the top of any disk), or a system
#     directory, by its path or its real one;
#   - for the sources inside a root, the deepest directory that holds all of them and the program's
#     directory's parent (when that is inside the root, and the program's directory isn't a project's
#     top: no .git, CMakeLists.txt, Cargo.toml and the like) is mounted whole, never anything above the root (see below for why not each source's own
#     directory);
#   - any other source is mounted as that one file, and so is a source inside a root whose real path
#     leads out of it (through a symbolic link to a directory elsewhere): the container sees the link,
#     not what it leads to, and the copy goes where the link leads in the container;
#   - but two or more sources through the same link to a directory (vendor -> ../vendorlib) have the
#     deepest directory that holds them mounted instead, from its real path, at the path the link
#     gives it, when that real path may be a root (the rules above); otherwise they stay files;
#   - a path with . or .. in it counts as the path it resolves to in its text, and only when that is
#     the same file on the Mac (a symbolic link on the way can lead elsewhere);
#   - no source is chosen that is inside the home directory's own dot-directories (~/.ssh, ~/.config)
#     or ~/Library, by its path or its real one, nor one inside a dot-directory of the project (.git)
#     or, outside the project, inside any dot-directory; the project itself may be inside one (a git
#     worktree in .claude/worktrees, say), as long as that isn't one of the home directory's own. A
#     project directory that is mounted whole still holds its own dot-directories (.git, .env);
#   - nor the container's own system directories;
#   - directories inside the Mac's copy of the target files are skipped: they are mounted already.
#
# Usage: debug-sources.pl <home directory, or '' for the user database's> <program's directory> <current directory> [<directory to skip>...]
use strict;
use warnings;
use Cwd ();
use File::Basename ();

my ($home, $program_dir, $cwd, @skip) = @ARGV;
# Without a home directory (HOME empty or unset, as under launchd or in CI), every rule that keeps the
# home directory out would keep nothing out: the user database's, then, and without one, nothing is
# mounted.
if ($home !~ m{\A/}) {
    $home = (getpwuid $<)[7] // '';
    if ($home !~ m{\A/}) {
        print STDERR "qnx-mac: warning: HOME is empty and the user database gives no home directory, so no source file is mounted for GDB\n";
        exit 0;
    }
}
for ($home, $program_dir, $cwd) {
    s{//+}{/}g;
    s{(?<=.)/\z}{};
}
my $max_files = 256;

sub dirname { return File::Basename::dirname($_[0]) }

# The file a path names, by device and inode ('' if there is none): the same directory can be reached
# by several paths (/Volumes/Macintosh HD/Users/me, /System/Volumes/Data/Users/me, $HOME//Library).
my %ids;
sub id_of {
    my ($path) = @_;
    return $ids{$path} //= do { my @s = stat $path; @s ? "$s[0]:$s[1]" : '' };
}

# The real path, with every symbolic link followed; for a path that doesn't exist, its directory's.
my %reals;
sub real {
    my ($path) = @_;
    return $reals{$path} //= do {
        my $r = -e $path ? Cwd::abs_path($path) : undef;
        if (!defined $r) {
            my $d = Cwd::abs_path(dirname($path));
            $r = defined $d ? ($d eq '/' ? '' : $d) . '/' . File::Basename::basename($path) : $path;
        }
        $r;
    };
}

# The home directory and every directory above it, by identity, as the home path and its real one
# name them.
my $home_id = id_of($home);
my %home_or_above;
for my $start ($home, real($home)) {
    for (my $d = $start; ; $d = dirname($d)) {
        $home_or_above{id_of($d)} = 1 if id_of($d) ne '';
        last if $d eq '/' || $d eq '.';
    }
}
my @tmpdirs = grep { $_ ne '' } map { (my $t = $_) =~ s{/+\z}{}; ($t, real($t)) } grep { defined } $ENV{TMPDIR};

# Directories the container's own files live in: a mount of a Mac directory with the same path would
# hide them. /tmp and /var/folders are only containers for per-user directories below them.
my @system = qw(/bin /boot /dev /etc /home /lib /lib32 /lib64 /proc /root /run /sbin /sys /usr);

sub under {
    my ($path, $dir) = @_;
    return $path eq $dir || index($path, $dir eq '/' ? '/' : "$dir/") == 0;
}

# May this exact path be a mount point, by its text?
sub may_mount_text {
    my ($path) = @_;
    return 0 if $path eq '/' || $path eq '/tmp' || $path eq '/private' || $path eq '/private/tmp'
        || $path eq '/var' || $path eq '/private/var' || $path eq '/opt' || $path eq '/opt/qnx-mac'
        || $path eq '/opt/qnx-mac-debug' || $path eq '/Users' || $path eq '/Users/Shared';
    # /var/folders, and the per-user directories in it down to $TMPDIR itself (/var/folders/<x>/<y>/T):
    # every program's temporary files.
    return 0 if $path =~ m{\A(?:/private)?/var/folders(?:/[^/]+){0,3}\z};
    return 0 if grep { $path eq $_ } @tmpdirs;
    return 0 if grep { under($path, $_) } @system;
    return 0 if under($path, '/var') && !under($path, '/var/folders');
    return 0 if under($path, '/opt/qnx-mac') || under($path, '/opt/qnx-mac-debug');
    return 0 if $path eq $home;
    return 0 if $path =~ m{\A/Volumes(?:/[^/]+)?\z};    # a whole disk, as the home directory is
    return 0 if $path =~ m{\A/System(?:/Volumes(?:/[^/]+)?)?\z};
    return 0 if under($home, $path);    # an ancestor of the home directory
    return 1;
}

# The directories never mounted whole, by identity too: the same directory has other names that
# neither the text nor the real path gives (/System/Volumes/Data/private is /private,
# /System/Volumes/Data/Volumes/<name> a whole disk).
my %refused;
for my $dir (qw(/ /Users /Users/Shared /Volumes /System /System/Volumes /System/Volumes/Data /private
    /private/tmp /private/var /opt), @tmpdirs) {
    $refused{id_of($dir)} = 1 if id_of($dir) ne '';
}
my $folders_id = id_of('/private/var/folders');
sub refused_id {
    my ($path) = @_;
    return 0 if id_of($path) eq '' || !-d $path;
    return 1 if $refused{id_of($path)};
    # The top of a disk, under any name: its parent is on another device.
    my @here = stat $path;
    my @parent = stat "$path/..";
    return 1 if @here && @parent && $here[0] != $parent[0];
    # /var/folders and the per-user directories in it, down to $TMPDIR itself (/var/folders/<x>/<y>/T),
    # whatever the name: the parent, the one above it, or the one above that is /var/folders.
    for my $up ("$path/..", "$path/../..", "$path/../../..") {
        return 1 if $folders_id ne '' && id_of($up) eq $folders_id;
    }
    return 0;
}

# May this path be a mount point: by its text, by its real path (also as the container would name
# it, without macOS's /private: /etc is /private/etc), and as long as it isn't the home directory or
# a directory above it, or another directory never mounted whole, reached another way?
sub may_mount {
    my ($path) = @_;
    return 0 unless may_mount_text($path);
    return 0 if id_of($path) ne '' && $home_or_above{id_of($path)};
    return 0 if refused_id($path);
    my $real = real($path);
    (my $outside = $real) =~ s{\A/private(?=/)}{};
    return $real eq $path || (may_mount_text($real) && may_mount_text($outside));
}

# Inside the home directory's own dot-directories or ~/Library, by the path's text or by identity:
# some directory on the way is a dot-directory or Library of a directory that is the home directory.
# APFS is usually case-insensitive, so ~/library is the same directory.
sub home_private_path {
    my ($path) = @_;
    return 1 if index($path, "$home/.") == 0 || under(lc $path, lc "$home/Library");
    return 0 if $home_id eq '';
    for (my $p = $path; $p ne '/' && $p ne '.'; $p = dirname($p)) {
        my $name = File::Basename::basename($p);
        return 1 if ($name =~ /\A\./ || lc $name eq 'library') && id_of(dirname($p)) eq $home_id;
    }
    return 0;
}
sub home_private {
    my ($path) = @_;
    return home_private_path($path) || home_private_path(real($path));
}

# The directories whose sources may be mounted together: the project.
my @roots = grep { $_ ne '' && may_mount($_) && !home_private("$_/x") } $program_dir, $cwd;
my %root_real = map { $_ => real($_) } @roots;
sub in_project {
    my ($path) = @_;
    return grep { under($path, $_) } @roots;
}

# Is a dot-directory on the way to this file, below the project root that holds it (any, outside the
# project)? By the path's text, against the roots as named, or by its real path, against theirs.
sub in_dot_dir {
    my ($path, @dirs) = @_;
    my $dir = dirname($path);
    my ($root) = sort { length($b) <=> length($a) } grep { under($dir, $_) } @dirs;
    my $below = defined $root ? substr($dir, length $root) : $dir;
    return $below =~ m{/\.} ? 1 : 0;
}

# Never mounted, even as a single file: see above.
sub private {
    my ($path) = @_;
    return home_private($path) || in_dot_dir($path, @roots) || in_dot_dir(real($path), values %root_real);
}

# A path with . or .. in it (#include "../common/util.h", or an out-of-tree build's ../src/main.c), as
# the container resolves it: there each directory on the way is a real one or a mount point, so .. is
# the parent in the path's text. Only if that names the same file on the Mac, where a symbolic link on
# the way leads elsewhere; otherwise nothing (an empty string).
sub resolved {
    my ($path) = @_;
    return $path unless $path =~ m{/\.\.?(/|\z)};
    my @parts;
    for my $part (split m{/}, $path) {
        next if $part eq '' || $part eq '.';
        if ($part eq '..') { pop @parts } else { push @parts, $part }
    }
    my $plain = '/' . join('/', @parts);
    my @given = stat $path;
    my @found = stat $plain;
    return @given && @found && $given[0] == $found[0] && $given[1] == $found[1] ? $plain : '';
}

# The deepest directory that holds all of these.
sub common {
    my @split = map { [ grep { $_ ne '' } split m{/} ] } @_;
    my @common = @{ shift @split };
    for my $parts (@split) {
        my $n = 0;
        $n++ while $n < @common && $n < @$parts && $common[$n] eq $parts->[$n];
        $#common = $n - 1;
    }
    return '/' . join('/', @common);
}

# The symbolic link to a directory through which a source in a root leads out of it (vendor ->
# ../vendorlib), as the path names it: the first directory below the root whose real path is outside
# the root's. Only if the rest of the path names the same files below the link's real path (no other
# link on the way). Otherwise '': a link to the file itself, say.
sub link_out {
    my ($path, $root) = @_;
    my $dir = dirname($path);
    my $link = $root;
    for my $part (grep { $_ ne '' } split m{/}, substr($dir, length $root)) {
        $link = $link eq '/' ? "/$part" : "$link/$part";
        next if under(real($link), $root_real{$root});
        return real($path) eq real($link) . substr($path, length $link) ? $link : '';
    }
    return '';
}

my (%in_root, %files, %linked);
while (my $path = <STDIN>) {
    chomp $path;
    $path =~ s{//+}{/}g;
    next unless $path =~ m{^/} && -f $path;
    $path = resolved($path);
    next unless $path ne '' && -f $path;
    next if grep { under($path, $_) } @skip;
    next if private($path);
    my $dir = dirname($path);
    my @holders = in_project($dir);
    # In the project, and really there: not through a symbolic link to a directory outside it.
    if (@holders && may_mount($dir) && grep { under(real($path), $root_real{$_}) } @holders) {
        $in_root{$path} = 1;
    } elsif (may_mount($path)) {
        $files{$path} = 1;
        # Through a link to a directory outside the project: kept with the others through that link.
        my ($root) = sort { length($b) <=> length($a) } @holders;
        my $link = defined $root ? link_out($path, $root) : '';
        push @{ $linked{$link} }, $path if $link ne '';
    }
}

# For the sources through one link to a directory out of the project, two or more of them: the
# deepest directory that holds them, by its real path, mounted from there at the path the link gives
# it (docker places it where the link leads in the container), once that real path passes the rules
# for a root: never the home directory or above, a private directory, a system directory, a whole
# disk, /Users/Shared, $TMPDIR. Then a vendor directory with many sources needs no copy for each.
# One source alone through a link stays a copy, and so do the sources of a directory the rules refuse.
my %linked_dirs;
for my $link (sort keys %linked) {
    my @paths = @{ $linked{$link} };
    next if @paths < 2;
    my $real_top = common(map { dirname(real($_)) } @paths);
    next unless under($real_top, real($link));
    my $named = $link . substr($real_top, length real($link));
    next if "$real_top$named" =~ /\t/;
    next unless may_mount($named) && may_mount($real_top) && !private("$named/x") && !private("$real_top/x");
    next if grep { under($_, $real_top) || under($real_top, $_) } @skip;
    $linked_dirs{$named} = $real_top;
    delete @files{@paths};
}

# For each root with sources in it, the deepest directory that holds them and the program's
# directory's parent, never above the root. Not each source's own directory: a rebuild can remove a
# directory and make it again (rm -rf and a build, for one with the program in it), and OrbStack then
# gave a container that mounted that directory the removed one, without the program mounted inside
# it. A file that was replaced (a new file) inside a mounted directory was always seen as it is now.
# The program's directory's parent keeps the program's directory out of the mounts when it is inside
# the root; when it is the root, it is the root that is mounted. Not when the program's directory is
# the top of a project, which a rebuild doesn't remove (cd ~/Documents && qnx-mac debug proj/prog would
# mount ~/Documents): a checkout's .git (a directory, or a worktree's or submodule's file), or a build
# system's file that a build doesn't write into a build directory. Not a Makefile, which CMake and
# configure write into build/, the directory a rebuild replaces.
my @project_tops = qw(.git .hg .svn .jj CMakeLists.txt meson.build Cargo.toml configure.ac);
my %tops;
for my $root (@roots) {
    my @dirs = map { dirname($_) } grep { under($_, $root) } keys %in_root;
    next unless @dirs;
    push @dirs, dirname($program_dir) if under($program_dir, $root) && !grep { -e "$program_dir/$_" } @project_tops;
    my $top = common(@dirs);
    $top = $root unless under($top, $root);
    $tops{$top} = 1 if may_mount($top) && !home_private("$top/x");
}
my @kept;
for my $dir (sort { length($a) <=> length($b) || $a cmp $b } keys %tops) {
    push @kept, $dir unless grep { under($dir, $_) } @kept;
}

# A source the container sees inside a mounted directory needs nothing more. The others are mounted
# one at a time: those outside the project, those whose root had nothing mounted, and those reached
# through a symbolic link that leads out of the directory mounted.
sub seen {
    my ($file) = @_;
    return grep { under($file, $_) && under(real($file), real($_)) } @kept;
}
my @single = grep { !seen($_) && may_mount($_) } sort(keys %in_root, keys %files);
my %once;
@single = grep { !$once{$_}++ } @single;
if (@single > $max_files) {
    print STDERR "qnx-mac: warning: the program has more than $max_files source files outside its directory and the current directory; only the first $max_files are mounted. Run qnx-mac debug from the project's directory to mount its sources whole.\n";
    $#single = $max_files - 1;
}
print "$_\n" for sort @kept;
print "$linked_dirs{$_}\t$_\n" for sort keys %linked_dirs;
# A file is copied from its real path, which the rules checked, without following links (a file swapped
# for a link afterwards isn't copied): that path, a tab, and the path it is mounted at, when they differ.
for (@single) {
    my $real = real($_);
    print $real eq $_ || "$real$_" =~ /\t/ ? "$_\n" : "$real\t$_\n";
}
