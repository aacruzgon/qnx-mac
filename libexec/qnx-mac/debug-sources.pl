#!/usr/bin/perl
# Decides what to mount read-only in the GDB container so that a program's sources are found at the
# same absolute paths as on the Mac. Reads source file paths, one per line, on standard input (what
# llvm-dwarfdump --show-sources prints) and prints the absolute paths to mount, one per line.
#
# A source's directory is mounted when that is safe: the home directory itself, an ancestor of it,
# and the container's own system directories are never mounted, and sources found directly in such a
# place are mounted one file at a time. Directories inside the Mac's copy of the target files are skipped.
#
# Usage: debug-sources.pl <home directory> [<directory to skip>...]
use strict;
use warnings;
use File::Basename ();

my ($home, @skip) = @ARGV;
$home =~ s{/+\z}{};
my $max_mounts = 64;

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
    return 0 if under($path, $home) && $path ne $home ? 0 : $path eq $home;
    return 0 if under($home, $path);    # an ancestor of the home directory
    return 1;
}

my (%dirs, %files);
while (my $path = <STDIN>) {
    chomp $path;
    next unless $path =~ m{^/} && -f $path;
    next if grep { under($path, $_) } @skip;
    my $dir = File::Basename::dirname($path);
    if (may_mount($dir)) {
        $dirs{$dir} = 1;
    } elsif (may_mount($path)) {
        $files{$path} = 1;
    }
}

# Keep only the top of each tree: a directory already inside a kept one adds nothing.
my @kept;
for my $dir (sort keys %dirs) {
    push @kept, $dir unless grep { under($dir, $_) } @kept;
}
if (@kept > $max_mounts) {
    # Too many mounts make the container slow to start. One common directory will do if it is safe.
    my @parts = split m{/}, $kept[0];
    for my $dir (@kept[1 .. $#kept]) {
        my @other = split m{/}, $dir;
        my $n = 0;
        $n++ while $n < @parts && $n < @other && $parts[$n] eq $other[$n];
        @parts = @parts[0 .. $n - 1];
    }
    my $common = join('/', @parts) || '/';
    if (may_mount($common)) {
        @kept = ($common);
    } else {
        print STDERR "qnx-mac: warning: the program's sources are in too many directories; only the first $max_mounts are mounted\n";
        $#kept = $max_mounts - 1;
    }
}
my @mounts = @kept;
for my $file (sort keys %files) {
    push @mounts, $file unless grep { under($file, $_) } @kept;
}
print "$_\n" for @mounts;
