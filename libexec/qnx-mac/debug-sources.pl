#!/usr/bin/perl
# Decides what to mount read-only in the GDB container so that a program's sources are found at the
# same absolute paths as on the Mac. Reads source file paths, one per line, on standard input (what
# llvm-dwarfdump --show-sources prints) and prints the absolute paths to mount, one per line.
#
# The paths come from the program's debug information, which whoever built the program controls, so
# they decide nothing on their own:
#   - a source inside the program's directory or the current directory (the project) has the
#     project's directory mounted whole, the outer of the two if one holds the other, rather than the
#     source's own directory (see below), as long as that isn't the home directory, an ancestor of it,
#     a volume (/Volumes/<name>) or a system directory;
#   - any other source is mounted as that one file;
#   - a path with . or .. in it counts as the path it resolves to in its text, and only when that is
#     the same file on the Mac (a symbolic link on the way can lead elsewhere);
#   - nothing inside the home directory's own dot-directories (~/.ssh, ~/.config) or ~/Library is
#     mounted at all, nor anything inside a dot-directory of the project (.git) or, outside the
#     project, inside any dot-directory; the project itself may be inside one (a git worktree in
#     .claude/worktrees, say), as long as that isn't one of the home directory's own;
#   - nor the container's own system directories;
#   - directories inside the Mac's copy of the target files are skipped: they are mounted already.
#
# Usage: debug-sources.pl <home directory> <program's directory> <current directory> [<directory to skip>...]
use strict;
use warnings;
use File::Basename ();

my ($home, $program_dir, $cwd, @skip) = @ARGV;
s{/+\z}{} for $home, $program_dir, $cwd;
my $max_files = 256;

# Directories the container's own files live in: a mount of a Mac directory with the same path would
# hide them. /tmp and /var/folders are only containers for per-user directories below them.
my @system = qw(/bin /boot /dev /etc /home /lib /lib32 /lib64 /proc /root /run /sbin /sys /usr);

sub under {
    my ($path, $dir) = @_;
    return $path eq $dir || index($path, "$dir/") == 0;
}

# May this exact path be a mount point?
sub may_mount {
    my ($path) = @_;
    return 0 if $path eq '/' || $path eq '/tmp' || $path eq '/private' || $path eq '/private/tmp'
        || $path eq '/var' || $path eq '/private/var' || $path eq '/var/folders'
        || $path eq '/opt' || $path eq '/opt/qnx-mac' || $path eq '/opt/qnx-mac-debug';
    return 0 if grep { under($path, $_) } @system;
    return 0 if under($path, '/var') && !under($path, '/var/folders');
    return 0 if under($path, '/opt/qnx-mac') || under($path, '/opt/qnx-mac-debug');
    return 0 if $path eq $home;
    return 0 if $path =~ m{\A/Volumes(?:/[^/]+)?\z};    # a whole disk, as the home directory is
    return 0 if under($home, $path);    # an ancestor of the home directory
    return 1;
}

# Inside the home directory's own dot-directories or ~/Library? APFS is usually case-insensitive, so
# ~/library is the same directory.
sub home_private {
    my ($path) = @_;
    return index($path, "$home/.") == 0 || under(lc $path, lc "$home/Library");
}

# The directories that may be mounted whole, for the sources inside them: the project.
my @roots = grep { $_ ne '' && may_mount($_) && !home_private("$_/x") } $program_dir, $cwd;
sub in_project {
    my ($path) = @_;
    return grep { under($path, $_) } @roots;
}

# Never mounted, even as a single file: see above. The test is on the file's directory.
sub private {
    my ($path) = @_;
    return 1 if home_private($path);
    my $dir = File::Basename::dirname($path);
    my ($root) = sort { length($b) <=> length($a) } in_project($dir);
    my $below = defined $root ? substr($dir, length $root) : $dir;
    return $below =~ m{/\.} ? 1 : 0;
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

my (%dirs, %files);
while (my $path = <STDIN>) {
    chomp $path;
    next unless $path =~ m{^/} && -f $path;
    $path = resolved($path);
    next unless $path ne '' && -f $path;
    next if grep { under($path, $_) } @skip;
    next if private($path);
    my $dir = File::Basename::dirname($path);
    if (in_project($dir) && may_mount($dir)) {
        $dirs{$dir} = 1;
    } elsif (may_mount($path)) {
        $files{$path} = 1;
    }
}

# A source directory in the project is mounted as the project's directory that holds it, the
# outermost (the current directory, if the program's directory is inside it), never the source
# directory itself: a rebuild can remove a directory and make it again (rm -rf and a build, for one
# with the program in it), and OrbStack then gave a container that mounted that directory the
# removed one, without the program mounted inside it. What a rebuild replaces inside a mounted
# directory was always seen as it is now.
my %tops;
for my $dir (keys %dirs) {
    my ($top) = sort { length($a) <=> length($b) } in_project($dir);
    $tops{$top} = 1;
}
my @kept;
for my $dir (sort keys %tops) {
    push @kept, $dir unless grep { under($dir, $_) } @kept;
}
my @mounts = @kept;
my @single = grep { my $file = $_; !grep { under($file, $_) } @kept } sort keys %files;
if (@single > $max_files) {
    print STDERR "qnx-mac: warning: the program has more than $max_files source files outside its directory and the current directory; only the first $max_files are mounted. Run qnx-mac debug from the project's directory to mount its sources whole.\n";
    $#single = $max_files - 1;
}
push @mounts, @single;
print "$_\n" for @mounts;
