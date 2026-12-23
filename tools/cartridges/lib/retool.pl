#!/usr/bin/env perl
# lib/retool.pl - groups and ranks No-Intro names for one game, one ROM
# (1G1R) the way retool does (github.com/unexpectedpanda/retool), from its
# hand-made data (retool-clonelists-metadata): this system's clone list
# and internal-config.json. Kept identical in every tool that uses it
# (nintendo-nes, nintendo-snes, cartridges).
#
# Usage: retool.pl rank [--clonelist <json>] [--config <json>] < lines
#        retool.pl pick <hash.json> <name>...
#
# rank reads "path<TAB>No-Intro name" lines and prints for each
#   path<TAB>group<TAB>priority<TAB>flags
#   group     with a clone list: the clone list's group the name is in,
#             else the name up to its first " (" (lowercase), as retool
#             does; "-" without a clone list
#   priority  the clone list's priority (1 is first choice; 1 when unset)
#   flags     m: a modern rerelease (Virtual Console, Switch Online, a
#             collection); u: unlicensed or aftermarket; b: a budget
#             edition (Greatest Hits...); d: an edition retool demotes (a
#             homebrew label, a mapper variant); p: one it promotes (SGB
#             Enhanced...); "-" for none
# Without --config a short built-in list is used for the flags.
#
# pick prints the clone list file in hash.json for the first of the
# names (DAT names) it finds there, compared without case, spaces and
# punctuation ("Neo Geo" = "NeoGeo"), and that file's sha256.
use strict;
use warnings;
use JSON::PP;

binmode STDOUT, ':utf8';
binmode STDIN, ':utf8';

sub slurp_json {
    my ($f) = @_;
    open my $h, '<:raw', $f or die "retool.pl: can't read $f: $!\n";
    local $/; my $t = <$h>; close $h;
    return JSON::PP->new->utf8->decode($t);
}

sub norm { my $s = lc shift; $s =~ s/\(no-intro\)\.json$//; $s =~ s/[^a-z0-9]//g; return $s; }

my $cmd = shift @ARGV // '';
if ($cmd eq 'pick') {
    my $hash = slurp_json(shift @ARGV);
    my %by; $by{norm($_)} //= $_ for grep { /\(No-Intro\)\.json$/ } keys %$hash;
    for my $n (@ARGV) {
        next if $n eq '' || $n eq '-';
        (my $b = $n) =~ s/ \(Parent-Clone\)$//;
        for my $c ($b, do { (my $x = $b) =~ s/(?: \([^()]*\))+$//; $x }) {
            my $f = $by{norm($c)} or next;
            print "$f\t$hash->{$f}\n"; exit 0;
        }
    }
    exit 1;
}
$cmd eq 'rank' or die "Usage: retool.pl rank [--clonelist <json>] [--config <json>] < lines\n       retool.pl pick <hash.json> <name>...\n";

my ($clf, $cff);
while (@ARGV) {
    my $a = shift @ARGV;
    if ($a eq '--clonelist') { $clf = shift @ARGV }
    elsif ($a eq '--config') { $cff = shift @ARGV }
    else { die "retool.pl: unknown option $a\n" }
}
$clf = undef if defined $clf && !-s $clf;
$cff = undef if defined $cff && !-s $cff;

# ---- tags: [string or regex, is regex]
sub tags_of {
    my ($list) = @_;
    my @out;
    for my $t (@{ $list || [] }) {
        my ($v, $kind) = @$t;
        if (($kind // '') eq 'regex') { my $re = eval { qr/$v/ }; push @out, [$re, 1] if $re; }
        else { push @out, [$v, 0]; }
    }
    return \@out;
}
sub has_tag {
    my ($name, $tags) = @_;
    for my $t (@$tags) { return 1 if $t->[1] ? $name =~ $t->[0] : index($name, $t->[0]) >= 0; }
    return 0;
}
sub drop_tags {
    my ($name, $tags) = @_;
    for my $t (@$tags) {
        if ($t->[1]) { $name =~ s/$t->[0]//g; }
        else { my $i; while (($i = index($name, $t->[0])) >= 0) { substr($name, $i, length $t->[0]) = ''; } }
        $name =~ s/  +/ /g;
    }
    return $name;
}

my (%REGION, @LANG, $modern, $demote, $budget, $promote, $ignore);
if ($cff) {
    my $c = slurp_json($cff);
    $REGION{$_} = 1 for keys %{ $c->{defaultRegionOrder} || {} };
    for my $l (values %{ $c->{languages} || {} }) { my $re = eval { qr/^(?:$l)$/ }; push @LANG, $re if $re; }
    $modern = tags_of($c->{modernEditions});
    $demote = tags_of($c->{demoteEditions});
    $budget = tags_of($c->{budgetEditions});
    $promote = tags_of($c->{promoteEditions});
    $ignore = tags_of($c->{ignoreTags});
}
unless (%REGION) {
    $REGION{$_} = 1 for ('USA', 'World', 'Canada', 'Europe', 'UK', 'Australia', 'New Zealand', 'Japan', 'Asia',
        'Spain', 'Mexico', 'Brazil', 'Portugal', 'France', 'Belgium', 'Netherlands', 'Germany', 'Austria', 'Italy',
        'Switzerland', 'Hong Kong', 'China', 'Taiwan', 'Korea', 'Russia', 'Poland', 'Denmark', 'Norway', 'Sweden',
        'Scandinavia', 'Finland', 'Greece', 'India', 'Unknown');
}
@LANG = (qr/^[A-Z][a-z](?:-[A-Z][A-Za-z]+)?$/) unless @LANG;
$modern ||= [[qr/\((?:[^()]*, )?(?:[^()]* )?(?:Virtual Console|Switch Online|Classic Mini|Mini Console|Collection|Collector's Series|Museum|Archives|e-Reader)(?:,[^()]*)?\)/, 1]];
$demote ||= [[qr/\(Aftermarket\)/, 1]];
$budget ||= [[qr/\((?:Budget|Greatest Hits|Player's Choice|Classics)\)/, 1]];
$promote ||= [];
$ignore ||= [];
# grouped with the rest of the edition tags: retool leaves them out of the
# short name it matches the clone list against
my $edition_tags = [@$ignore, @$modern, @$demote, @$budget, @$promote];

# a "(...)" group whose every element is a region / a language / one of
# these leaves the short name: versions, pre-release, dates, licensing
my $OTHER = qr/^(?:Rev [0-9A-Z.]+|v ?[0-9][0-9A-Za-z.]*|Version [0-9][0-9A-Za-z.]*|Alt(?: [0-9A-Z]+)?|(?:Alpha|Beta|Proto|Prototype|Preproduction|Pre-production|Dev(?:elopment)?|Demo|Sample|Promo|Kiosk|Preview|Trial|Debug)(?: [0-9A-Za-z.]+)?|\d{4}-\d{2}(?:-\d{2})?|\d{4}-xx-xx|\d{8}|Unl|Pirate|Aftermarket|Rerelease|OEM|Magazine|NTSC|PAL|PAL 60Hz|MPAL|SECAM)$/;
sub is_region { my @e = split /,\s*/, shift; return @e && !grep { !$REGION{$_} } @e; }
sub is_lang {
    my @e = split /,\s*|\+/, shift;
    for my $e (@e) { return 0 unless grep { $e =~ $_ } @LANG; }
    return scalar @e;
}
sub short_name {
    my ($n) = @_;
    $n = drop_tags($n, $edition_tags);
    $n =~ s/\s*\(([^()]*)\)/ my $in = $1; my @e = split m{,\s*}, $in;
        (is_region($in) || is_lang($in) || (@e && !grep { $_ !~ $OTHER } @e)) ? '' : " ($in)" /ge;
    $n =~ s/\s*\[b\]//g; $n =~ s/  +/ /g; $n =~ s/^ +| +$//g;
    return lc $n;
}
sub region_free_name {
    my ($n) = @_;
    $n =~ s/\s*\(([^()]*)\)/ my $in = $1; (is_region($in) || is_lang($in)) ? '' : " ($in)" /ge;
    $n =~ s/  +/ /g; $n =~ s/^ +| +$//g;
    return $n;
}
sub group_name { my ($n) = @_; $n =~ s/ *\(.*//; $n =~ s/  +/ /g; $n =~ s/ +$//; return lc $n; }

# ---- the clone list: search term -> [group, priority]
my (%SHORT, %RFREE, %FULL, @REGEX);
if ($clf) {
    my $cl = slurp_json($clf);
    for my $v (@{ $cl->{variants} || [] }) {
        my $g = lc($v->{group} // next);
        for my $t (@{ $v->{titles} || [] }, @{ $v->{supersets} || [] }) {
            my $s = $t->{searchTerm} // next;
            my $e = [$g, $t->{priority} // 1];
            my $type = $t->{nameType} // 'short';
            if ($type eq 'full') { $FULL{$s} //= $e }
            elsif ($type eq 'regionFree') { $RFREE{$s} //= $e }
            elsif ($type eq 'regex') { my $re = eval { qr/$s/ }; push @REGEX, [$re, $e] if $re }
            else { $SHORT{lc $s} //= $e }
        }
    }
}

while (my $line = <STDIN>) {
    chomp $line;
    my ($path, $name) = split /\t/, $line, 2;
    next unless defined $name;
    my ($group, $prio) = ('-', 1);
    if ($clf) {
        my $e = $FULL{$name} // $RFREE{region_free_name($name)} // $SHORT{short_name($name)};
        unless ($e) { for my $r (@REGEX) { if ($name =~ $r->[0]) { $e = $r->[1]; last } } }
        ($group, $prio) = $e ? @$e : (group_name($name), 1);
        $group = '-' if $group eq '';
    }
    my $flags = '';
    $flags .= 'm' if has_tag($name, $modern);
    $flags .= 'u' if $name =~ /\((?:Unl|Aftermarket)\)/;
    $flags .= 'b' if has_tag($name, $budget);
    $flags .= 'd' if has_tag($name, $demote);
    $flags .= 'p' if has_tag($name, $promote);
    print join("\t", $path, $group, $prio, $flags eq '' ? '-' : $flags), "\n";
}
