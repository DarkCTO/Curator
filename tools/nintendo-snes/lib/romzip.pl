#!/usr/bin/env perl
# romzip.pl - zips for ROM sets, with Perl's own modules only (its
# Compress::Raw::Zlib carries the classic zlib, whose deflate output
# TorrentZip is defined by; a system zlib may be zlib-ng, which compresses
# differently). Kept identical in every tool that uses it.
#
# Usage: romzip.pl torrentzip <out.zip> <file>...
#        romzip.pl zip <level 1-9> <out.zip> <file>...
#        romzip.pl info <zip>
#        romzip.pl remote <url> <member name regex> <out file>
#
#   torrentzip  a TorrentZip: the files (named by their base names, sorted
#               case-insensitively) deflated at level 9, with the fixed
#               date (1996-12-24 23:32), no extra fields, and the comment
#               "TORRENTZIPPED-<CRC32 of the central directory>". The same
#               files always give the same zip, byte for byte, as the
#               TorrentZip and RomVault tools make (No-Intro sets use it).
#   zip         a plain zip at that deflate level, with the files' dates
#   info        how a zip is made: "torrentzip", or "zip <level>" (the
#               level class its header records: 9 maximum, 6 normal, 2
#               fast, 1 super fast; 0 stored)
#   remote      one file from a zip on a web server, without downloading
#               the whole zip (HTTP range requests, through curl): its
#               central directory first, then just that file, inflated and
#               checked against its CRC32. Prints the member's name.
use strict;
use warnings;
use Compress::Raw::Zlib;
use File::Basename qw(basename);

sub crc32_of { my $c = Compress::Raw::Zlib::crc32($_[0]); return $c & 0xffffffff; }
sub slurp { my ($f) = @_; open my $h, '<:raw', $f or die "Can't read $f: $!\n"; local $/; my $d = <$h>; close $h; return $d // ''; }

sub deflate_raw {
    my ($data, $level) = @_;
    my ($z, $st) = Compress::Raw::Zlib::Deflate->new(-Level => $level, -WindowBits => -MAX_WBITS, -MemLevel => 8,
                                                      -Strategy => Z_DEFAULT_STRATEGY, -AppendOutput => 1);
    die "deflate: $st\n" unless $z;
    my $out = '';
    $z->deflate($data, $out) == Z_OK or die "deflate failed\n";
    $z->flush($out) == Z_OK or die "deflate failed\n";
    return $out;
}

sub inflate_raw {
    my ($data) = @_;
    my ($z, $st) = Compress::Raw::Zlib::Inflate->new(-WindowBits => -MAX_WBITS, -AppendOutput => 1, -ConsumeInput => 1);
    die "inflate: $st\n" unless $z;
    my $out = '';
    my $r = $z->inflate($data, $out);
    die "inflate failed: $r\n" unless $r == Z_STREAM_END || $r == Z_OK;
    return $out;
}

sub dos_time {
    my @t = localtime($_[0]);
    my $y = $t[5] + 1900; $y = 1980 if $y < 1980;
    return (($t[2] << 11) | ($t[1] << 5) | int($t[0] / 2), (($y - 1980) << 9) | (($t[4] + 1) << 5) | $t[3]);
}

# write_zip <out> <level> <torrentzip?> <files...>
sub write_zip {
    my ($out, $level, $tz, @files) = @_;
    my @m = map { { path => $_, name => basename($_) } } @files;
    @m = sort { lc($a->{name}) cmp lc($b->{name}) } @m if $tz;
    my %seen;
    for (@m) { die "Two files named $_->{name}\n" if $seen{lc $_->{name}}++; }
    my $flags = $level >= 8 ? 2 : $level <= 1 ? 6 : $level <= 2 ? 4 : 0;   # deflate level class (bits 1-2)
    my ($zip, $cd) = ('', '');
    for my $e (@m) {
        my $data = slurp($e->{path});
        my $comp = deflate_raw($data, $level);
        my $crc = crc32_of($data);
        my ($tm, $dt) = $tz ? (0xBC00, 0x2198) : dos_time((stat $e->{path})[9]);
        die "$e->{name}: too big for a plain zip (4 GB)\n" if length($data) >= 0xffffffff;
        my $off = length $zip;
        $zip .= pack('VvvvvvVVVvv', 0x04034b50, 20, $flags, 8, $tm, $dt, $crc, length $comp, length $data, length $e->{name}, 0)
              . $e->{name} . $comp;
        $cd .= pack('VvvvvvvVVVvvvvvVV', 0x02014b50, 0, 20, $flags, 8, $tm, $dt, $crc, length $comp, length $data,
                    length $e->{name}, 0, 0, 0, 0, 0, $off) . $e->{name};
    }
    my $comment = $tz ? sprintf('TORRENTZIPPED-%08X', crc32_of($cd)) : '';
    my $cdoff = length $zip;
    $zip .= $cd . pack('VvvvvVVv', 0x06054b50, 0, 0, scalar @m, scalar @m, length $cd, $cdoff, length $comment) . $comment;
    open my $h, '>:raw', "$out.part" or die "Can't write $out: $!\n";
    print {$h} $zip or die "Can't write $out: $!\n";
    close $h or die "Can't write $out: $!\n";
    rename "$out.part", $out or die "Can't write $out: $!\n";
}

# central directory: list of {name, flags, method, time, date, crc, csize, usize, extra, comment, ext, off}
sub parse_cd {
    my ($cd, $count) = @_;
    my @e; my $p = 0;
    for (1 .. $count) {
        my @f = unpack('VvvvvvvVVVvvvvvVV', substr($cd, $p, 46));
        die "Bad central directory\n" unless defined $f[0] && $f[0] == 0x02014b50;
        my ($nl, $xl, $cl) = @f[10, 11, 12];
        push @e, { made => $f[1], need => $f[2], flags => $f[3], method => $f[4], time => $f[5], date => $f[6], crc => $f[7],
                   csize => $f[8], usize => $f[9], extra => $xl, comment => $cl, disk => $f[13], int => $f[14], ext => $f[15],
                   off => $f[16], name => substr($cd, $p + 46, $nl) };
        $p += 46 + $nl + $xl + $cl;
    }
    return @e;
}

# eocd <tail bytes> - (cd size, cd offset, entries, comment, position in tail)
sub eocd {
    my ($tail) = @_;
    my $i = rindex($tail, pack('V', 0x06054b50));
    die "Not a zip (no end of central directory)\n" if $i < 0;
    my @f = unpack('VvvvvVVv', substr($tail, $i, 22));
    return ($f[5], $f[6], $f[4], substr($tail, $i + 22, $f[7]), $i);
}

sub info {
    my ($f) = @_;
    my $z = slurp($f);
    my ($cdsize, $cdoff, $n, $comment) = eocd(substr($z, -65557 > -length($z) ? -65557 : -length($z)));
    my $cd = substr($z, $cdoff, $cdsize);
    my @e = parse_cd($cd, $n);
    my $tz = $comment =~ /^TORRENTZIPPED-([0-9A-F]{8})$/ && hex($1) == crc32_of($cd);
    my @names = map { $_->{name} } @e;
    for my $e (@e) {
        $tz &&= $e->{method} == 8 && $e->{flags} == 2 && $e->{time} == 0xBC00 && $e->{date} == 0x2198
             && $e->{extra} == 0 && $e->{comment} == 0 && $e->{made} == 0 && $e->{need} == 20 && $e->{ext} == 0;
    }
    $tz &&= join("\0", @names) eq join("\0", sort { lc($a) cmp lc($b) } @names);
    if ($tz) { print "torrentzip\n"; return; }
    my $e = $e[0] or do { print "zip 0\n"; return; };
    if ($e->{method} == 0) { print "zip 0\n"; return; }
    my $cls = ($e->{flags} >> 1) & 3;
    print 'zip ', (6, 9, 2, 1)[$cls], "\n";
}

sub curl_range {
    my ($url, $range) = @_;
    open my $h, '-|', 'curl', '-fsSL', '-m', '300', '--retry', '2', '-r', $range, $url or die "curl: $!\n";
    binmode $h; local $/; my $d = <$h>; close $h;
    die "Couldn't download part of $url\n" if $? != 0 || !defined $d;
    return $d;
}

# remote_size <url> - its size (some servers refuse "the last N bytes" ranges)
sub remote_size {
    my ($url) = @_;
    if ($url =~ m{^file://(.*)}) { my $f = $1; $f =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge; return -s $f; }
    open my $h, '-|', 'curl', '-fsSIL', '-m', '60', '--retry', '2', $url or die "curl: $!\n";
    my $size; while (<$h>) { $size = $1 if /^content-length:\s*(\d+)/i; } close $h;
    die "Couldn't get the size of $url\n" if $? != 0 || !$size;
    return $size;
}

sub remote {
    my ($url, $re, $out) = @_;
    die "Only https:// or file:// addresses\n" unless $url =~ m{^(https|file)://};
    my $size = remote_size($url);
    my $from = $size > 65557 ? $size - 65557 : 0;
    my $tail = curl_range($url, "$from-" . ($size - 1));
    my ($cdsize, $cdoff, $n) = eocd($tail);
    die "The zip is too big for this reader (ZIP64)\n" if $cdoff == 0xffffffff || $n == 0xffff;
    my $cd = curl_range($url, "$cdoff-" . ($cdoff + $cdsize - 1));
    my @hits = grep { $_->{name} =~ /$re/ } parse_cd($cd, $n);
    die "No file matching /$re/ in the zip\n" unless @hits;
    my $e = $hits[0];
    die "$e->{name}: unsupported compression ($e->{method})\n" unless $e->{method} == 8 || $e->{method} == 0;
    my $lh = curl_range($url, "$e->{off}-" . ($e->{off} + 29));
    my ($sig, $nl, $xl) = (unpack('V', $lh), unpack('vv', substr($lh, 26, 4)));
    die "Bad local header\n" unless $sig == 0x04034b50;
    my $start = $e->{off} + 30 + $nl + $xl;
    my $comp = $e->{csize} ? curl_range($url, "$start-" . ($start + $e->{csize} - 1)) : '';
    die "Short download\n" unless length($comp) == $e->{csize};
    my $data = $e->{method} == 8 ? inflate_raw($comp) : $comp;
    die "$e->{name}: CRC32 mismatch\n" unless length($data) == $e->{usize} && crc32_of($data) == $e->{crc};
    open my $h, '>:raw', "$out.part" or die "Can't write $out: $!\n";
    print {$h} $data; close $h or die "Can't write $out\n";
    rename "$out.part", $out or die "Can't write $out\n";
    print "$e->{name}\n";
}

my $cmd = shift // '';
eval {
    if    ($cmd eq 'torrentzip' && @ARGV >= 2) { my $o = shift; write_zip($o, 9, 1, @ARGV); }
    elsif ($cmd eq 'zip' && @ARGV >= 3 && $ARGV[0] =~ /^[1-9]$/) { my $l = shift; my $o = shift; write_zip($o, $l, 0, @ARGV); }
    elsif ($cmd eq 'info' && @ARGV == 1) { info($ARGV[0]); }
    elsif ($cmd eq 'remote' && @ARGV == 3) { remote(@ARGV); }
    else { die "usage: romzip.pl torrentzip <out.zip> <file>... | zip <level> <out.zip> <file>... | info <zip> | remote <url> <regex> <out>\n"; }
    1;
} or do { print STDERR $@; exit 1; };
