#!/usr/bin/env perl
# lib/romhash.pl - checksums of the ROMs in a games folder, for finding the
# ROM a patch is for. Perl and its standard modules only.
#
# Usage: romhash.pl [--cheap | --zips-only] [--all [--max <bytes>]] [--sizes <n,n,...>] < paths (NUL-separated)
#
# Each path is a loose ROM or a .zip. Prints one line per ROM, and one more
# per header it may carry (a copier's 512 bytes when the size is 512 over a
# multiple of 1 KiB; an iNES header, "NES\x1a", of 16 bytes):
#   path<TAB>name inside the zip or -<TAB>header bytes left off (0, 512,
#   16)<TAB>size<TAB>crc32<TAB>sha1<TAB>md5
# Only ROMs that may be wanted are read: those of the --sizes given (with
# or without a header), or every one with --all.
#   --cheap      a zip's files are taken from its central directory, size
#                and CRC32 as the zip records them (nothing unpacked; sha1
#                and md5 "-")
#   --zips-only  only the files inside zips (loose ROMs were done already)
#   --max <n>    with --all, leave out files over n bytes (disc images,
#                Switch games: no ROM patch is for them)
use strict;
use warnings;
use Compress::Raw::Zlib ();
use Digest::SHA ();
use Digest::MD5 ();

my ($all, $cheap, $zipsonly, $max, %sizes) = (0, 0, 0, 0);
while (@ARGV) {
    my $a = shift @ARGV;
    if ($a eq '--all') { $all = 1 }
    elsif ($a eq '--cheap') { $cheap = 1 }
    elsif ($a eq '--zips-only') { $zipsonly = 1 }
    elsif ($a eq '--max') { $max = shift(@ARGV) // 0 }
    elsif ($a eq '--sizes') { $sizes{$_} = 1 for grep { length } split /,/, (shift(@ARGV) // '') }
    else { die "usage: romhash.pl [--cheap | --zips-only] [--all] [--sizes <n,n,...>] < paths\n" }
}
my $skip = qr/\.(ips|ups|bps|xdelta|ppf|txt|nfo|diz|md|pdf|html?|jpe?g|png|gif|bmp|sh|bat|dat|xml|tsv|cue|m3u|sav|srm|state\d*)$/i;
binmode STDOUT;

sub wanted { my ($n) = @_; return ($all && (!$max || $n <= $max)) || $sizes{$n} || $sizes{$n - 512} || $sizes{$n - 16}; }
sub crc { return sprintf('%08x', Compress::Raw::Zlib::crc32($_[0]) & 0xffffffff) }
sub out {
    my ($path, $inner, $data) = @_;
    my @v = ([0, $data]);
    my $n = length $data;
    push @v, [512, substr($data, 512)] if $n > 512 && $n % 1024 == 512;
    push @v, [16, substr($data, 16)] if $n > 16 && substr($data, 0, 4) eq "NES\x1a";
    for (@v) {
        my ($h, $d) = @$_;
        print join("\t", $path, $inner, $h, length $d, crc($d), Digest::SHA::sha1_hex($d), Digest::MD5::md5_hex($d)), "\n";
    }
}

# zip_entries <fh> - the central directory: [name, method, csize, usize, crc, local header offset]
sub zip_entries {
    my ($fh) = @_;
    my $len = -s $fh;
    return () if $len < 22;
    my $tail = $len < 65557 ? $len : 65557;
    seek($fh, $len - $tail, 0); read($fh, my $buf, $tail);
    my $e = rindex($buf, "PK\x05\x06");
    return () if $e < 0;
    my ($n, $cdsize, $cdoff) = unpack('v V V', substr($buf, $e + 10, 10));
    seek($fh, $cdoff, 0); read($fh, my $cd, $cdsize) == $cdsize or return ();
    my ($p, @out) = (0);
    for (1 .. $n) {
        last if substr($cd, $p, 4) ne "PK\x01\x02";
        my ($method, $crc, $cs, $us, $nl, $xl, $cl, $off) = unpack('v x4 V V V v v v x8 V', substr($cd, $p + 10, 36));
        my $name = substr($cd, $p + 46, $nl);
        push @out, [$name, $method, $cs, $us, $crc, $off];
        $p += 46 + $nl + $xl + $cl;
    }
    return @out;
}
# zip_read <fh> <entry> - the file's bytes (stored or deflated), undef if not
sub zip_read {
    my ($fh, $en) = @_;
    my (undef, $method, $cs, $us, undef, $off) = @$en;
    seek($fh, $off, 0); read($fh, my $lh, 30) == 30 or return undef;
    return undef if substr($lh, 0, 4) ne "PK\x03\x04";
    my ($nl, $xl) = unpack('v v', substr($lh, 26, 4));
    seek($fh, $off + 30 + $nl + $xl, 0);
    read($fh, my $raw, $cs) == $cs or return undef;
    return $raw if $method == 0;
    return undef if $method != 8;
    my ($inf) = Compress::Raw::Zlib::Inflate->new(-WindowBits => -15, -Bufsize => $us || 4096);
    my $outb = '';
    $inf->inflate($raw, $outb);
    return $outb;
}

local $/ = "\0";
while (my $path = <STDIN>) {
    chomp $path;
    next unless -f $path;
    if ($path =~ /\.zip$/i) {
        open(my $fh, '<:raw', $path) or next;
        for my $en (zip_entries($fh)) {
            my ($name, undef, undef, $us, $crc) = @$en;
            next if $name eq '' || $name =~ m{/$} || $name =~ $skip;
            if ($cheap) { print join("\t", $path, $name, 0, $us, sprintf('%08x', $crc), '-', '-'), "\n"; next; }
            next unless wanted($us);
            my $d = zip_read($fh, $en);
            out($path, $name, $d) if defined $d;
        }
        close $fh;
    } elsif (!$zipsonly) {
        next if $path =~ $skip;
        next unless wanted(-s $path);
        open(my $fh, '<:raw', $path) or next;
        local $/; my $data = <$fh>; close $fh;
        out($path, '-', $data // '');
    }
}
