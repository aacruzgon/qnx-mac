#!/bin/bash
# Checks the links in qnx-mac's Markdown documents: every relative link leads to a file or directory
# that exists, and every #anchor, in the same document or another one, names a heading there, as
# GitHub makes heading anchors. A few seconds; needs nothing but Perl.
#
#   tests/doc-links.sh              # README.md, AGENTS.md, CLAUDE.md, docs/, skills/, share/, mcp/
#   tests/doc-links.sh <file>...    # only these
#
# Exits 1 and names each broken link. It first checks itself on a document with a broken anchor.
set -euo pipefail
trap 'exit 130' INT

root="$(cd "$(dirname "$0")/.." && pwd)"

# Prints one line per broken link: <file>:<line>: <link>: <why>.
check() {
  perl -CSD -Mutf8 -e '
    use strict;
    use warnings;
    use File::Basename qw(dirname);
    use File::Spec;

    # The anchors of a Markdown file: its headings, made into anchors as GitHub does (lowercase, every
    # character but letters, digits, _, - and spaces left out, spaces as -, -1, -2 after repeats),
    # and the ids and names of its HTML anchors.
    my %anchors_of;
    sub anchors {
      my ($file) = @_;
      return $anchors_of{$file} if $anchors_of{$file};
      my (%seen, %anchors);
      open my $in, "<", $file or return $anchors_of{$file} = {};
      my $fence = "";
      while (my $line = <$in>) {
        if ($line =~ /^\s*(`{3,}|~{3,})/) {
          my $mark = substr($1, 0, 1) x 3;
          if ($fence eq "") { $fence = $mark } elsif (index($1, $fence) == 0) { $fence = "" }
          next;
        }
        next if $fence ne "";
        $anchors{lc $1} = 1 while $line =~ /<a\s+(?:name|id)="([^"]+)"/g;
        next unless $line =~ /^#{1,6}\s+(.*?)\s*#*\s*$/;
        my $slug = lc $1;
        $slug =~ s/\[([^\]]*)\]\([^)]*\)/$1/g;    # a link in a heading keeps its text
        $slug =~ s/[^\p{L}\p{M}\p{N}_\- ]//g;
        $slug =~ s/ /-/g;
        my $n = $seen{$slug}++;
        $anchors{$n ? "$slug-$n" : $slug} = 1;
      }
      return $anchors_of{$file} = \%anchors;
    }

    for my $file (@ARGV) {
      open my $in, "<", $file or die "can not read $file: $!\n";
      my $fence = "";
      my $number = 0;
      while (my $line = <$in>) {
        $number++;
        if ($line =~ /^\s*(`{3,}|~{3,})/) {
          my $mark = substr($1, 0, 1) x 3;
          if ($fence eq "") { $fence = $mark } elsif (index($1, $fence) == 0) { $fence = "" }
          next;
        }
        next if $fence ne "";
        $line =~ s/(`+)(?:(?!\1).)+?\1//g;        # code spans hold no links
        my @links;
        push @links, $1 while $line =~ /\]\(\s*<?([^)\s>]+)>?(?:\s+"[^"]*")?\s*\)/g;
        push @links, $1 if $line =~ /^\s*\[[^\]]+\]:\s*(\S+)/;
        for my $link (@links) {
          next if $link =~ m{^[a-z][a-z0-9+.-]*:}i;   # https:, mailto: and the like
          my ($path, $anchor) = $link =~ /^([^#]*)(?:#(.*))?$/;
          my $target = $path eq "" ? $file : File::Spec->catfile(dirname($file), $path);
          if ($path ne "" && !-e $target) {
            print "$file:$number: $link: $path does not exist\n";
            next;
          }
          next unless defined $anchor && $anchor ne "";
          next if -d $target || $target !~ /\.md$/i;
          next if $anchor =~ /^L\d+(-L\d+)?$/;      # a line of a file on GitHub
          print "$file:$number: $link: no heading makes #$anchor in $target\n"
            unless anchors($target)->{lc $anchor};
        }
      }
    }
  ' "$@"
}

# The checker finds a broken anchor and a missing file, and passes good links, or its passes mean
# nothing.
scratch="$(mktemp -d "${TMPDIR:-/tmp}/qnx-mac-doc-links.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
cat >"$scratch/a.md" <<'EOF'
# A title

## The `run --memcheck` part

## Repeat

## Repeat

[good](#a-title), [good](#the-run---memcheck-part), [good](#repeat-1), [good](b.md#other)
`[not a link](#nowhere)`

```sh
[not a link](#nowhere-either)
```

[broken](#no-such-heading) and [missing](c.md) and [broken](b.md#no-such-heading)
EOF
printf '# Other\n' >"$scratch/b.md"
self="$(cd "$scratch" && check a.md)"
expected="a.md:16: #no-such-heading: no heading makes #no-such-heading in a.md
a.md:16: c.md: c.md does not exist
a.md:16: b.md#no-such-heading: no heading makes #no-such-heading in ./b.md"
if [[ "$self" != "$expected" ]]; then
  printf 'FAIL: the link checker itself: it found\n%s\ninstead of\n%s\n' "$self" "$expected" >&2
  exit 1
fi

cd "$root"
if [[ $# -gt 0 ]]; then
  files=("$@")
else
  files=(README.md AGENTS.md CLAUDE.md)
  # Every Markdown file of docs/, the skill, share/ (the templates' READMEs, which each new project
  # gets: a new template is found without a change here) and mcp/, but cargo's target directory.
  while IFS= read -r file; do files+=("$file"); done < <(find docs skills share mcp -name target -prune -o -name '*.md' -print | sort)
fi
broken="$(check "${files[@]}")"
if [[ -n "$broken" ]]; then
  printf '%s\n' "$broken" >&2
  printf 'FAIL: %s broken link(s) in %s file(s)\n' "$(printf '%s\n' "$broken" | wc -l | tr -d ' ')" "${#files[@]}" >&2
  exit 1
fi
printf 'ok: the links in %s Markdown files resolve\n' "${#files[@]}"
