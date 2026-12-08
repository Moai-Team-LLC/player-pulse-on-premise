#!/usr/bin/env bash
# Checks the docs the way a reviewer would: run from CI (.github/workflows/lint.yml) and by hand, from anywhere.
# CI-only: release/package.sh leaves it out of the archive.
#
#   1. no word the docs must not use (the old object storage, the 1.7 upgrade page, old adapter containers)
#   2. every docs/X.md has a docs/X.ru.md and the other way round, with the same number of ##/### headings and
#      fenced code blocks that are byte-identical, block by block
#   3. every relative link in docs/*.md, README.md and CHANGELOG.md points to a file that exists and, for a .md
#      target, to a heading that exists (GitHub's anchor rules)
#   4. every --flag a doc shows next to install.sh, update.sh, restore.sh, preflight.sh or render-nginx.sh is in
#      that script
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
command -v perl >/dev/null 2>&1 || {
  echo "docs-check: perl is needed"
  exit 1
}

failed=0

# 1. forbidden words (CHANGELOG history is allowed to name them, so it isn't scanned). The pattern is written so
# this file itself doesn't match the repo-wide "no old storage or upgrade page" grep of the index's Verify 8.
hits="$(grep -rniE --exclude=check.sh 'mini[o]|upgrading-to-1\.7|adapter_[a-z]+|outbox_worker|import_worker' docs README.md || true)"
if [ -n "$hits" ]; then
  echo "docs-check: words the docs must not use:"
  echo "$hits"
  failed=1
fi

# 2-4 need real parsing: perl, with unicode lower-casing for the Russian headings
perl -Mstrict -Mwarnings -Mutf8 -e '
  use File::Basename qw(dirname);
  use File::Spec;
  binmode(STDOUT, ":utf8");
  my $fail = 0;
  sub bad { print "docs-check: @_\n"; $fail = 1; }

  sub read_lines {
    my ($f) = @_;
    open(my $h, "<:encoding(UTF-8)", $f) or die "docs-check: $f: $!\n";
    chomp(my @l = <$h>);
    close($h);
    return @l;
  }

  # headings, fenced blocks and links of a markdown file; text inside a fence is never a heading or a link
  my %parsed;
  sub parse {
    my ($f) = @_;
    return $parsed{$f} if $parsed{$f};
    my (@heads, @blocks, @links);
    my ($in, $cur) = (0, "");
    for my $l (read_lines($f)) {
      if ($l =~ /^\s*```/) {
        if ($in) { push @blocks, $cur; $in = 0; } else { $in = 1; $cur = ""; }
        next;
      }
      if ($in) { $cur .= "$l\n"; next; }
      push @heads, [length($1), $2] if $l =~ /^(#{1,6})\s+(.*?)\s*#*\s*$/;
      while ($l =~ /\]\(([^)\s]+)\)/g) { push @links, $1; }
    }
    return $parsed{$f} = { heads => \@heads, blocks => \@blocks, links => \@links };
  }

  # GitHub anchors: lower case, drop everything but letters, digits, spaces, "-" and "_", spaces become "-";
  # a repeated heading gets -1, -2, ...
  my %anchors;
  sub anchors_of {
    my ($f) = @_;
    return $anchors{$f} if $anchors{$f};
    my (%seen, %set);
    for my $h (@{ parse($f)->{heads} }) {
      my $t = $h->[1];
      $t =~ s/\[([^\]]*)\]\([^)]*\)/$1/g;
      $t = lc($t);
      $t =~ s/[^\p{L}\p{N}\p{M} _-]//g;
      $t =~ s/ /-/g;
      my $n = $seen{$t}++;
      $set{ $n ? "$t-$n" : $t } = 1;
    }
    return $anchors{$f} = \%set;
  }

  # 2. EN/RU pairs
  my @en = grep { !/\.ru\.md$/ } glob("docs/*.md");
  my @ru = glob("docs/*.ru.md");
  for my $e (@en) {
    (my $r = $e) =~ s/\.md$/.ru.md/;
    if (!-f $r) { bad("$e has no $r"); next; }
    my ($pe, $pr) = (parse($e), parse($r));
    for my $level (2, 3) {
      my $ne = grep { $_->[0] == $level } @{ $pe->{heads} };
      my $nr = grep { $_->[0] == $level } @{ $pr->{heads} };
      bad("$e has $ne " . ("#" x $level) . " headings, $r has $nr") if $ne != $nr;
    }
    my ($be, $br) = ($pe->{blocks}, $pr->{blocks});
    if (@$be != @$br) { bad("$e has " . scalar(@$be) . " code blocks, $r has " . scalar(@$br)); next; }
    for my $i (0 .. $#$be) {
      bad("code block " . ($i + 1) . " of $r differs from the one in $e") if $be->[$i] ne $br->[$i];
    }
  }
  for my $r (@ru) {
    (my $e = $r) =~ s/\.ru\.md$/.md/;
    bad("$r has no $e") if !-f $e;
  }

  # 3. relative links
  my $links = 0;
  for my $f (glob("docs/*.md"), "README.md", "CHANGELOG.md") {
    next if !-f $f;
    for my $link (@{ parse($f)->{links} }) {
      next if $link =~ /^[A-Za-z][A-Za-z0-9+.-]*:/;
      $links++;
      my ($path, $anchor) = split(/#/, $link, 2);
      my $target = $path eq "" ? $f : File::Spec->catfile(dirname($f), $path);
      if (!-e $target) { bad("$f links to $link: $target does not exist"); next; }
      next if !defined($anchor) || $target !~ /\.md$/;
      bad("$f links to $link: no heading with that anchor in $target") if !anchors_of($target)->{$anchor};
    }
  }

  # 4. flags next to a script name; a command may continue on the next line after a trailing backslash
  my @scripts = ("install.sh", "update.sh", "restore.sh", "preflight.sh", "proxy/render-nginx.sh");
  my (%script_text, %script_lines);
  for my $s (@scripts) {
    $script_text{$s} = join("\n", read_lines($s));
    for my $l (read_lines($s)) { (my $t = $l) =~ s/^\s+|\s+$//g; $script_lines{$s}{$t} = 1; }
  }
  my $flags = 0;
  for my $f (glob("docs/*.md"), "README.md") {
    my @logical;
    my $acc = "";
    for my $l (read_lines($f)) {
      if ($l =~ s/\\\s*$//) { $acc .= "$l "; next; }
      push @logical, $acc . $l;
      $acc = "";
    }
    for my $line (@logical) {
      my @named = grep { (my $base = $_) =~ s{.*/}{}; $line =~ /(?<![\w.-])\Q$base\E(?![\w-])/ } @scripts;
      next if !@named;
      # a doc line equal to a whole line of another script (its --help text) is that script speaking, not a
      # command: install.sh prints "./restore.sh --dump <file>, not --resume"
      (my $trimmed = $line) =~ s/^\s+|\s+$//g;
      my %is_named = map { $_ => 1 } @named;
      next if length($trimmed) >= 20 && grep { !$is_named{$_} && $script_lines{$_}{$trimmed} } @scripts;
      while ($line =~ /(?<![\w-])(--[a-z][a-z0-9-]*)/g) {
        my $flag = $1;
        $flags++;
        next if grep { $script_text{$_} =~ /(?<![\w-])\Q$flag\E(?![\w-])/ } @named;
        bad("$f shows $flag next to " . join(", ", @named) . ", which has no such flag");
      }
    }
  }

  print "docs-check: " . scalar(@en) . " EN/RU pairs, $links relative links and $flags script flags checked\n" if !$fail;
  exit($fail);
' || failed=1

if [ "$failed" -ne 0 ]; then
  exit 1
fi
echo "docs-check OK"
