# What the persistent VM keeps on its disk for qnx-mac, installed once rather than copied on every
# run: kits, each in a directory named after a checksum of what it holds, beside its other versions
# (UBSan's runtime in /data/qnx-mac/lib/<key>, qnx-mac's reader of the system log in
# /data/qnx-mac/slog/<key>, each <key> 16 hexadecimal digits). Shared by vm-run.pl, which installs
# both for a run, and log.pl, which installs the reader for qnx-mac log.
#
# Checkouts of qnx-mac that share one QNX_MAC_HOME share its VM, and may need different versions of
# a kit at once, so a version is removed only once it has gone unused for KEEP_DAYS, as bin/qnx-mac
# does with its builds on the Mac (slog_reader_use). Each use marks the kit (the modification time of
# its .complete file), and then removes the other <key> directories beside it whose mark is older
# than that: never the one being used or installed, nor an install under way (<key>.<token>), nor
# anything whose name isn't a key. Marking and removing happen under a lock, so that a kit that one
# run has just marked can't be taken by another for an unused one: QNX's shell has no flock, so the
# lock is a directory, <parent>/.qnx-mac-lock, made with mkdir. It is held for a few file operations;
# one older than LOCK_STALE_SECONDS was left by a call killed while holding it, or a VM stopped then,
# and is removed. A kit to remove is renamed under the lock and deleted after it.
#
# Also the test, shared by vm-run.pl, log.pl and vm-forward.pl, of an ssh call to the VM that failed
# before anything came back and may be tried again (ssh_retry).
package VmKit;
use strict;
use warnings;

our $KEEP_DAYS = 30;
our $LOCK_STALE_SECONDS = 10;
# How long a call waits for the lock, in tenths of a second, before it marks without it (and removes
# nothing): the kit it uses is then marked all the same, which matters more than the rest.
our $LOCK_TRIES = 150;

my $hex16 = '[0-9a-f]' x 16;

# The shell text (QNX's ksh, or bash in the tests' fakes) that uses the kit in <dir>: under the lock,
# with <install> (a complete directory of the call's own), first puts that in place unless the kit is
# already there, then marks the kit, if it's there, and removes the unused versions beside it.
# Afterwards $qnx_mac_kit is 0 if the kit is there, 1 if not. <token> is unique to the call. Paths
# are quoted with single quotes, so they must not hold one.
sub use_script {
    my (%a) = @_;
    my ($dir, $token, $install) = @a{qw(dir token install)};
    die "VmKit: a quote in a path\n" if grep { defined && /'/ } $dir, $token, $install;
    (my $parent = $dir) =~ s{/[^/]+\z}{};
    my $old = $KEEP_DAYS * 86400 - 1;
    my $stale = $LOCK_STALE_SECONDS - 1;
    return join(' ',
        qq{qk_d='$dir'; qk_p='$parent'; qk_l="\$qk_p/.qnx-mac-lock"; qk_n=0; mkdir -p "\$qk_p" 2>/dev/null;},
        # find -mtime +<n>s: modified more than <n> seconds ago (toybox's find on QNX, BSD's on the Mac).
        qq{while ! mkdir "\$qk_l" 2>/dev/null; do qk_n=\$((qk_n + 1)); [ \$qk_n -le $LOCK_TRIES ] || break;},
        qq{[ -n "\$(find "\$qk_l" -maxdepth 0 -mtime +${stale}s 2>/dev/null)" ] && rmdir "\$qk_l" 2>/dev/null || sleep 0.1; done;},
        (defined $install
            ? qq{if [ -f "\$qk_d/.complete" ]; then rm -rf '$install'; else rm -rf "\$qk_d"; mv '$install' "\$qk_d" || rm -rf '$install'; fi;}
            : ()),
        qq{if [ -f "\$qk_d/.complete" ] && touch "\$qk_d/.complete"; then qnx_mac_kit=0; else qnx_mac_kit=1; fi;},
        qq{if [ \$qk_n -le $LOCK_TRIES ]; then},
        qq{for qk_o in "\$qk_p"/$hex16; do [ "\$qk_o" != "\$qk_d" ] && [ -d "\$qk_o" ] || continue;},
        qq{qk_m="\$qk_o/.complete"; [ -e "\$qk_m" ] || qk_m="\$qk_o";},
        qq{[ -n "\$(find "\$qk_m" -maxdepth 0 -mtime +${old}s 2>/dev/null)" ] && mv "\$qk_o" "\$qk_o.$token.gone"; done;},
        qq{rmdir "\$qk_l" 2>/dev/null; rm -rf "\$qk_p"/*.$token.gone; fi;});
}

# Whether ssh's standard error <err> tells of a connection that ended before the VM's SSH server took
# it up: refused, reset or closed under load. macOS's "setsockopt SO_KEEPALIVE: Invalid argument" is
# a socket reset as it connected (seen 1 in 600 runs at once on QNX).
sub ssh_transient {
    my ($err) = @_;
    return $err =~ /kex_exchange_identification|Connection reset|Connection closed|Connection timed out|lost connection|Broken pipe|setsockopt SO_KEEPALIVE: Invalid argument/i;
}

# Whether an ssh call to the VM that exited with <status> (undef if it was killed), with nothing on
# its standard output, and said <err> on standard error, may be worth another connection: ssh itself
# failed (255) and said either a transient error or nothing at all. QEMU's user network listens on the
# VM's SSH port with a backlog of one, so connections opened at the same instant are reset now and
# then (about 2 in 100 rounds of four runs at once); ssh's "Connection reset by" and "Connection
# closed by" are INFO messages, which LogLevel=ERROR leaves out, so such a reset prints nothing. ssh
# says the same nothing for a connection lost after the remote command started: the caller must
# know that its command is safe to run again, or that it never started.
sub ssh_retry {
    my ($status, $err) = @_;
    return 0 unless defined $status && $status == 255;
    return $err !~ /\S/ || ssh_transient($err);
}

1;
