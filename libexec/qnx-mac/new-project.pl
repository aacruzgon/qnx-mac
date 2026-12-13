#!/usr/bin/perl
# qnx-mac new: writes a QNX project from one of the templates in share/qnx-mac/templates, then
# configures it with CMake and writes its editor files with qnx-mac editor. bin/qnx-mac runs it with
# the checkout's root first, then the command's own arguments:
#
#   new-project.pl <qnx-mac root> [options] <template> <name> [<directory>]
#   new-project.pl <qnx-mac root> --list [--json]
#
# A template is a directory of files that are already a project, with three placeholders in their
# names and contents: @name@ (the name as given), @name_c@ (the name as a C identifier, with - made _)
# and @NAME_C@ (the same in upper case). Substitution is those three literal replacements, never a
# template language, so a template's other @ signs stay as they are. common/ holds the files every
# project gets; a template's own file of the same name takes its place. A file name that starts with
# "dot-" is written with a "." instead (dot-gitignore becomes .gitignore), so that the template's files
# don't act on the qnx-mac repository itself.
#
# Exit status: 0; 1 for a bad name, an unknown template, a directory in the way or a bad option;
# 126 if writing the files failed. A failed configure or editor step only warns.
use strict;
use warnings;
use Cwd qw(getcwd);
use Encode qw(decode encode);
use Fcntl qw(O_WRONLY O_CREAT O_EXCL);
use File::Path ();
use File::Spec;
use JSON::PP;

my $root = shift @ARGV;
# The path to this qnx-mac that outlives an upgrade (Homebrew's opt prefix; a checkout's own path),
# which bin/qnx-mac passes: what the project's files name.
my $stable_root = $ENV{QNX_MAC_STABLE_ROOT} // $root;
my $templates_dir = "$root/share/qnx-mac/templates";
my $qnx_mac = "$root/bin/qnx-mac";

my $USAGE = 'usage: qnx-mac new [options] <template> <name> [<directory>], or qnx-mac new --list [--json]';

# Names a project can't have, since the name becomes a CMake target, a C identifier and, in the cpp
# template, a namespace: CMake's own targets (preinstall among them), m (a target named m would take
# the place of the maths library the c template links), the C library's lowercase macros, and C and
# C++ keywords. A project's header is include/<name>/<name>.h, so it can't hide a system header of
# the same name (<time.h>, <string.h>); names whose <name/name.h> the SDP has are refused below.
my %RESERVED = map { $_ => 1 } qw(
  all clean help install preinstall test package package_source edit_cache rebuild_cache depend m
  errno stdin stdout stderr assert offsetof setjmp va_arg va_copy va_end va_start isnan isinf
  isfinite isnormal signbit fpclassify complex imaginary noreturn
  alignas alignof and and_eq asm auto bitand bitor bool break case catch char char8_t char16_t
  char32_t class compl concept const consteval constexpr constinit const_cast continue co_await
  co_return co_yield decltype default delete do double dynamic_cast else enum explicit export extern
  false float for friend goto if inline int long mutable namespace new noexcept not not_eq nullptr
  operator or or_eq private protected public register reinterpret_cast requires restrict return short
  signed sizeof static static_assert static_cast struct switch template this thread_local throw true
  try typedef typeid typename union unsigned using virtual void volatile wchar_t while xor xor_eq
  main std posix);

my ($json_mode, $list, $force, $configure, $editor, $zed) = (0, 0, 0, 1, 1, 0);
my @words;
my $json = JSON::PP->new->utf8->allow_nonref->canonical;

# Text for a JSON string or a message: a path's bytes that aren't UTF-8 become U+FFFD.
sub text { return decode('UTF-8', $_[0] // '', Encode::FB_DEFAULT) }

# One JSON object with its keys in the order given. Usage: object(key => value, ...)
sub object {
  my @pairs = @_;
  my @parts;
  while (my ($key, $value) = splice(@pairs, 0, 2)) {
    my $encoded = ref $value eq 'SCALAR' ? $$value : $json->encode($value);
    push @parts, $json->encode($key) . ': ' . $encoded;
  }
  return '{' . join(', ', @parts) . '}';
}

sub say_err { print STDERR encode('UTF-8', text("qnx-mac: $_[0]")), "\n" }

# While the files are being written, what undoes a write that stopped part-way: fail() and the
# signal handlers run it, so that a failure leaves no half project behind. It returns what to add
# to the message.
my $undo;

# Stops with an error: a JSON result with --json, else a message. Usage: fail <status> <message>
sub fail {
  my ($status, $message) = @_;
  if ($undo) {
    my $undone = $undo->();
    $undo = undef;
    $message .= $undone if defined $undone;
  }
  if ($json_mode) {
    print object(ok => JSON::PP::false, error => text($message)), "\n";
  } else {
    say_err($message);
  }
  exit $status;
}

while (@ARGV) {
  my $arg = shift @ARGV;
  if ($arg eq '--json') { $json_mode = 1 }
  elsif ($arg eq '--list') { $list = 1 }
  elsif ($arg eq '--force') { $force = 1 }
  elsif ($arg eq '--no-configure') { $configure = 0 }
  elsif ($arg eq '--no-editor') { $editor = 0 }
  elsif ($arg eq '--zed') { $zed = 1 }
  elsif ($arg eq '-h' || $arg eq '--help') { print "$USAGE\n"; exit 0 }
  elsif ($arg eq '--') { push @words, @ARGV; last }
  elsif ($arg =~ /^-/) { $json_mode = 1 if grep { $_ eq '--json' } @ARGV; fail(1, "unknown new option: $arg ($USAGE)") }
  else { push @words, $arg }
}

# The templates: name => manifest, from each directory with a template.json.
sub templates {
  my %found;
  opendir(my $d, $templates_dir) or fail(126, "couldn't read the templates in $templates_dir: $!");
  for my $name (sort readdir $d) {
    my $manifest = "$templates_dir/$name/template.json";
    next if $name =~ /^\./ || !-f $manifest;
    open(my $f, '<:raw', $manifest) or fail(126, "couldn't read $manifest: $!");
    local $/;
    my $data = eval { JSON::PP->new->utf8->decode(<$f>) };
    fail(126, "$manifest isn't valid JSON") unless ref $data eq 'HASH' && $data->{version} && $data->{description};
    $found{$name} = $data;
  }
  return \%found;
}

my $templates = templates();
# The order --list shows them in: the QNX system templates first, then the plain programs.
my @order = sort { ($templates->{$a}{order} // 99) <=> ($templates->{$b}{order} // 99) || $a cmp $b } keys %$templates;

if ($list) {
  fail(1, "--list takes no other arguments ($USAGE)") if @words || $force || !$configure || !$editor || $zed;
  if ($json_mode) {
    my @list = map {
      object(name => $_, version => $templates->{$_}{version} + 0, description => $templates->{$_}{description},
        programs => $templates->{$_}{programs} // [], tests => $templates->{$_}{tests} // [])
    } @order;
    print object(ok => JSON::PP::true, templates => \('[' . join(', ', @list) . ']')), "\n";
  } else {
    print "Templates for qnx-mac new <template> <name> [<directory>]:\n";
    printf "  %-8s %s\n", $_, $templates->{$_}{description} for @order;
  }
  exit 0;
}

fail(1, $USAGE) if @words < 2 || @words > 3;
my ($template, $name, $directory) = @words;
if (!$templates->{$template}) {
  fail(1, "unknown template: $template (the templates are " . join(', ', @order)
    . "; qnx-mac new --list describes them)");
}
my $manifest = $templates->{$template};
if ($name !~ /\A[a-z][a-z0-9_-]{0,31}\z/) {
  fail(1, "can't name a project '$name': a name is 1 to 32 characters, a lowercase letter first, then"
    . " lowercase letters, digits, - and _ (such as sensor or temp-logger)");
}
my $name_c = $name =~ tr/-/_/r;
if ($RESERVED{$name} || $RESERVED{$name_c}) {
  fail(1, "can't name a project '$name': CMake, the C library, C or C++ keeps that name for itself; choose another");
}
# A template whose server takes /dev/<name> (its manifest's "serves") can't be named after a device
# QNX's own drivers serve: a new server of a path goes in front of the one that has it. The servers
# also refuse a path that exists when they start.
my $SYSTEM_DEVICE = qr/\A(?:null|zero|full|random|urandom|tty|console|text|slog2?|shmem|mqueue|sem|pipe|socket|name|io-sock|bpf|pf|pfil|tun|tap|netmap|vmnet|mem|kmem|profiler|fsnotify|fsmgr|usb|(?:ser|vcon|hd|ptyp?|ttyp?|i2c|spi|gpio|can)[0-9a-z]*)\z/;
if ($manifest->{serves} && $name =~ $SYSTEM_DEVICE) {
  fail(1, "can't name a $template project '$name': it would serve /dev/$name, which QNX's own drivers "
    . "use; choose another name");
}
# A library in the SDP whose header the project's would hide: <curl/curl.h>, <zstd/zstd.h>.
my $sdp_include = ($ENV{QNX_MAC_SYSROOT} // '') . '/target/qnx/usr/include';
for my $header ("$name/$name.h", "$name/$name.hpp") {
  if (($ENV{QNX_MAC_SYSROOT} // '') ne '' && -e "$sdp_include/$header") {
    fail(1, "can't name a project '$name': its header, include/$name/$name.h, would hide the SDP's <$header>; choose another");
  }
}
my $NAME_C = uc $name_c;
$directory = $name unless defined $directory && length $directory;

# The directory must not exist, or be empty; --force writes into one that isn't, keeping its files.
if (-l $directory && !-d $directory) {
  fail(1, "$directory is a link to nothing: remove it or choose another directory");
}
if (-e $directory && !-d $directory) {
  fail(1, "$directory exists and isn't a directory: choose another directory");
}
if (-d $directory && !$force) {
  opendir(my $d, $directory) or fail(1, "couldn't read $directory: $!");
  my @entries = grep { $_ ne '.' && $_ ne '..' } readdir $d;
  if (@entries) {
    fail(1, "$directory exists and isn't empty: choose another directory, or add --force to write"
      . " the template's files into it (a file that exists is never replaced)");
  }
}

# Every file the project gets: relative path in the project => source file, common/ first.
my %sources;
sub collect {
  my ($base, $rel) = @_;
  my $dir = length $rel ? "$base/$rel" : $base;
  opendir(my $d, $dir) or fail(126, "couldn't read $dir: $!");
  for my $entry (sort readdir $d) {
    next if $entry eq '.' || $entry eq '..' || ($rel eq '' && $entry eq 'template.json');
    my $path = length $rel ? "$rel/$entry" : $entry;
    if (-d "$base/$path") {
      collect($base, $path);
    } else {
      my $out = join('/', map { s/\Adot-/./r } split m{/}, $path);
      $out =~ s/\@name\@/$name/g;
      $out =~ s/\@name_c\@/$name_c/g;
      $out =~ s/\@NAME_C\@/$NAME_C/g;
      $sources{$out} = "$base/$path";
    }
  }
}
collect("$templates_dir/common", '');
collect("$templates_dir/$template", '');

sub substitute {
  my ($content) = @_;
  $content =~ s/\@name\@/$name/g;
  $content =~ s/\@name_c\@/$name_c/g;
  $content =~ s/\@NAME_C\@/$NAME_C/g;
  return $content;
}

sub slurp {
  my ($file) = @_;
  open(my $f, '<:raw', $file) or fail(126, "couldn't read $file: $!");
  local $/;
  my $content = <$f>;
  return $content // '';
}

# qnx-mac's commit, when the checkout is a git repository, for .qnx-mac-template; for an installation,
# its version (share/qnx-mac/VERSION).
sub commit {
  if (!-e "$root/.git") {
    open(my $v, '<', "$root/share/qnx-mac/VERSION") or return 'unknown';
    my $version = <$v> // '';
    chomp $version;
    return $version =~ /\A[0-9A-Za-z.+-]{1,64}\z/ ? $version : 'unknown';
  }
  my $pid = open(my $git, '-|') // return 'unknown';
  if (!$pid) {
    open(STDERR, '>', File::Spec->devnull);
    exec('git', '-C', $root, 'rev-parse', '--short', 'HEAD') or exit 127;
  }
  my $id = <$git> // '';
  close $git;
  chomp $id;
  return $id =~ /\A[0-9a-f]{4,64}\z/ ? $id : 'unknown';
}

# The generated files that aren't copies of the template: the record of what made the project, and
# the path of this qnx-mac's toolchain file, which cmake/qnx-mac.cmake reads (CMake string escapes), by
# the stable root, so that a Homebrew upgrade doesn't leave it naming a removed version's folder.
my %generated;
$generated{'.qnx-mac-template'} = "# Written by qnx-mac new: the template this project started from.\n"
  . "template=$template\nversion=$manifest->{version}\nname=$name\nqnx_mac=" . commit() . "\n";
my $toolchain = "$stable_root/share/qnx-mac/qnx-mac.toolchain.cmake";
my $cmake_path = $toolchain =~ s/([\\"\$;])/\\$1/gr;
$generated{'cmake/qnx-mac.local.cmake'} = "# Written by qnx-mac new: the toolchain file of the qnx-mac that made this project, which\n"
  . "# cmake/qnx-mac.cmake uses when QNX_MAC_CMAKE_TOOLCHAIN isn't set. It is a path on this Mac, so\n"
  . "# .gitignore keeps it out of version control.\nset(_qnx_mac_toolchain \"$cmake_path\")\n";

# Every file's content, read before anything is written, so that a template that can't be read
# stops new with nothing written.
my %content;
for my $rel (keys %sources, keys %generated) {
  $content{$rel} = exists $generated{$rel} ? $generated{$rel} : substitute(slurp($sources{$rel}));
}

# Writes the files. A file that exists is never replaced (O_EXCL), and is listed as kept. A new
# directory is written as a hidden one beside it and renamed into place at the end, so that it
# appears whole or not at all; an existing one (empty, or any with --force) is written in place,
# and what new wrote there is removed again if it fails part-way.
my $directory_bare = $directory =~ s{(?<=.)/+\z}{}r;
my ($staging, $target);
my (@written, @kept, @made_dirs);
if (!-e $directory) {
  my ($volume, $parent_dir, $base) = File::Spec->splitpath($directory_bare);
  my $parent = File::Spec->catpath($volume, $parent_dir, '');
  $parent = '.' if $parent eq '';
  # Parents that don't exist are made, as mkdir -p would, and removed again if new fails.
  my @made_parents;
  if (!-d $parent) {
    my $error;
    @made_parents = File::Path::make_path($parent, { error => \$error });
    if ($error && @$error) {
      my ($path, $message) = %{ $error->[0] };
      File::Path::remove_tree($_, { safe => 1 }) for reverse @made_parents;
      fail(126, "couldn't create $path: $message");
    }
  }
  $staging = File::Spec->catfile($parent, ".$base.qnx-mac-new.$$");
  $undo = sub {
    File::Path::remove_tree($staging, { safe => 1 });
    rmdir($_) for reverse @made_parents;
    return undef;
  };
  mkdir($staging) or fail(126, "couldn't create $directory: $!");
  $target = $staging;
} else {
  $target = $directory_bare;
  $undo = sub {
    unlink("$target/$_") for @written;
    rmdir($_) for reverse @made_dirs;
    return @written ? '. It removed the files it had written: ' . join(', ', @written) : undef;
  };
}
for my $sig (qw(INT TERM HUP)) {
  my $status = { INT => 130, TERM => 143, HUP => 129 }->{$sig};
  $SIG{$sig} = sub { fail($status, "interrupted by SIG$sig while writing the project") };
}
for my $rel (sort keys %content) {
  my $out = "$target/$rel";
  if (-e $out || -l $out) {
    push @kept, $rel;
    next;
  }
  my @parts = split m{/}, $rel;
  my $dir = $target;
  for my $part (@parts[0 .. $#parts - 1]) {
    $dir .= "/$part";
    if (-l $dir || (-e $dir && !-d $dir)) {
      fail(126, "couldn't write $directory_bare/$rel: $directory_bare/" . substr($dir, length($target) + 1)
        . " isn't a directory");
    }
    next if -d $dir;
    mkdir($dir) or fail(126, "couldn't create $directory_bare/" . substr($dir, length($target) + 1) . ": $!");
    push @made_dirs, $dir;
  }
  sysopen(my $f, $out, O_WRONLY | O_CREAT | O_EXCL, 0666) or fail(126, "couldn't write $directory_bare/$rel: $!");
  binmode $f;
  (print {$f} $content{$rel}) && close($f) or fail(126, "couldn't write $directory_bare/$rel: $!");
  push @written, $rel;
}
if (defined $staging) {
  rename($staging, $directory_bare) or fail(126, "couldn't create $directory: $!");
}
$undo = undef;
$SIG{$_} = 'DEFAULT' for qw(INT TERM HUP);
my $absolute = Cwd::abs_path($directory) // fail(126, "couldn't find the path of $directory: $!");

if (!$json_mode) {
  my $shown = $directory =~ s{/*\z}{/}r;
  my $count = @written == 1 ? '1 file' : scalar(@written) . ' files';
  say_err("wrote $shown from the $template template (version $manifest->{version}): $count");
  say_err("kept your $_") for @kept;
}

# Runs a command in the project's directory, and returns its exit status and its output, standard
# output and standard error together.
sub capture {
  my @command = @_;
  my $pid = open(my $out, '-|') // return (126, "couldn't start $command[0]: $!");
  if (!$pid) {
    open(STDERR, '>&', \*STDOUT);
    open(STDIN, '<', File::Spec->devnull);
    chdir($absolute) or exit 126;
    exec(@command) or do { print "couldn't run $command[0]: $!\n"; exit 127 };
  }
  local $/;
  my $output = <$out> // '';
  close $out;
  return ($? >> 8 || ($? & 127 ? 128 + ($? & 127) : 0), $output);
}

sub find_in_path {
  my ($program) = @_;
  for my $dir (split /:/, $ENV{PATH} // '') {
    return "$dir/$program" if length $dir && -x "$dir/$program" && !-d "$dir/$program";
  }
  return undef;
}

# The last lines of a command's output that say what went wrong.
sub tail {
  my ($output, $lines) = @_;
  my @all = grep { /\S/ } split /\n/, $output;
  return join("\n", @all > $lines ? @all[-$lines .. -1] : @all);
}

# Configure once, so that build/compile_commands.json exists before the editor opens the project:
# clangd then finds the project's own include/ directory.
my ($configured, $configure_error) = (0, undef);
if ($configure) {
  my $cmake = find_in_path('cmake');
  if (!$cmake) {
    $configure_error = 'cmake isn\'t installed (brew install cmake), so the project wasn\'t configured';
  } else {
    my ($status, $output) = capture($cmake, '--preset', 'qnx');
    if ($status == 0) {
      $configured = 1;
    } else {
      $configure_error = "cmake --preset qnx failed (status $status):\n" . tail($output, 15);
    }
  }
  if (!$json_mode) {
    if ($configured) {
      say_err("configured " . ($directory =~ s{/*\z}{/}r) . "build with cmake --preset qnx");
    } else {
      say_err("warning: $configure_error");
    }
  }
}

# The editor files, from qnx-mac editor itself: .clangd, VS Code's, and Zed's with --zed. Its
# "wrote" lines are summed up in one; its notes and warnings pass through. What became of the target
# files' .clangd, outside the project, it says in QNX_MAC_EDITOR_TARGET_RESULT: "ok" when it is this
# checkout's, else "left" and its warning, which is the JSON's clangd_target_warning.
my %editor = (clangd => 0, vscode => 0, zed => 0, clangd_target => 0);
my ($editor_error, $clangd_target_warning, @editor_notes);
sub first_line {
  my ($file) = @_;
  return '' if -l $file || !-f $file;
  open(my $f, '<', $file) or return '';
  my $line = <$f> // '';
  return $line;
}
if ($editor) {
  my $program = $manifest->{programs} && @{$manifest->{programs}} ? substitute($manifest->{programs}[0]) : $name;
  my @command = ($qnx_mac, 'editor', '--vscode', ($zed ? '--zed' : ()), '--program', "build/$program", '--', $absolute);
  require File::Temp;
  my $result = File::Temp->new(TEMPLATE => 'qnx-mac-editor-XXXXXX', TMPDIR => 1);
  local $ENV{QNX_MAC_EDITOR_TARGET_RESULT} = $result->filename;
  my ($status, $output) = capture(@command);
  if (open(my $r, '<', $result->filename)) {
    my ($what, $warning) = (scalar(<$r>) // '', scalar(<$r>) // '');
    chomp($what, $warning);
    $editor{clangd_target} = $what eq 'ok' ? 1 : 0;
    $clangd_target_warning = $warning if $what eq 'left' && $warning ne '';
  }
  # Its lines about the project's own files are summed up below; the rest pass through, among them
  # the one that says it wrote the target files' .clangd, which is outside the project.
  @editor_notes = grep { !/\Aqnx-mac: (wrote |.* is up to date)\Q$absolute\E\// && !/\Aqnx-mac: \Q$absolute\E\/.* is up to date/ }
    split /\n/, $output;
  $editor{clangd} = first_line("$directory/.clangd") =~ /\A# Written by qnx-mac editor/ ? 1 : 0;
  $editor{vscode} = first_line("$directory/.vscode/settings.json") =~ m{\A// Written by qnx-mac editor --vscode} ? 1 : 0;
  $editor{zed} = first_line("$directory/.zed/debug.json") =~ m{\A// Written by qnx-mac editor --zed} ? 1 : 0;
  if ($status != 0) {
    my @lines = grep { /^qnx-mac: / } split /\n/, $output;
    $editor_error = @lines ? ($lines[-1] =~ s/^qnx-mac: //r) : "qnx-mac editor failed (status $status)";
  }
  if (!$json_mode && $editor{clangd}) {
    my (@what, @for);
    for (['clangd', '.clangd', 'clangd'], ['vscode', '.vscode/', 'VS Code'], ['zed', '.zed/debug.json', 'Zed']) {
      next unless $editor{$_->[0]};
      push @what, $_->[1];
      push @for, $_->[2];
    }
    my $list = sub { @_ > 1 ? join(', ', @_[0 .. $#_ - 1]) . " and $_[-1]" : $_[0] };
    say_err('wrote ' . $list->(@what) . ' for ' . $list->(@for));
  }
  say_err("warning: the editor files weren't all written: $editor_error") if !$json_mode && defined $editor_error;
  # qnx-mac editor's notes, such as which clangd the editor will start, after the summary.
  print STDERR "$_\n" for grep { !defined $editor_error || $_ ne "qnx-mac: $editor_error" } @editor_notes;
}

my @next = (($configured ? () : ('cmake --preset qnx')), 'cmake --build --preset qnx', 'qnx-mac vm start', 'ctest --preset qnx');
if ($json_mode) {
  print object(
    ok => JSON::PP::true,
    template => $template,
    template_version => $manifest->{version} + 0,
    name => $name,
    directory => text($absolute),
    files => \@written,
    kept => \@kept,
    configured => $configured ? JSON::PP::true : JSON::PP::false,
    configure_error => defined $configure_error ? text($configure_error) : undef,
    editor => \object((map { ($_ => $editor{$_} ? JSON::PP::true : JSON::PP::false) } qw(clangd vscode zed clangd_target)),
      clangd_target_warning => defined $clangd_target_warning ? text($clangd_target_warning) : undef),
    editor_error => defined $editor_error ? text($editor_error) : undef,
    next => \@next,
  ), "\n";
} else {
  my $cd = $directory =~ m{\A[A-Za-z0-9_./+-]+\z} ? $directory : "'" . ($directory =~ s/'/'\\''/gr) . "'";
  say_err('next: ' . join(' && ', "cd $cd", @next));
}
exit 0;
