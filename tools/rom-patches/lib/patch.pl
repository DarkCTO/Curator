#!/usr/bin/env perl
# lib/patch.pl - IPS, UPS and BPS ROM patches: read, apply, create.
# Perl and its standard modules only (Compress::Raw::Zlib for CRC32).
#
#   patch.pl info <patch>
#       KEY=VALUE lines: FORMAT (ips, ups, bps), and for UPS/BPS
#       SOURCE_SIZE SOURCE_CRC TARGET_SIZE TARGET_CRC PATCH_OK (the patch's
#       own CRC32 checks out: 1/0) and, BPS, METADATA; for IPS RECORDS,
#       TRUNCATE (when it shortens the file), MAX_END (the furthest byte
#       it writes)
#   patch.pl apply <rom> <patch> <out>
#       writes the patched ROM. UPS/BPS: the ROM must be the patch's
#       source (size and CRC32), and the result is checked against the
#       target's; a UPS patch also undoes itself when given its target.
#       Exit 2: the ROM isn't the one the patch is for; 3: a broken patch.
#       Says on stdout what it did: "APPLIED <format> [reverse]".
#   patch.pl create <original> <modified> <out.ips|.ups|.bps>
#       makes a patch turning the original into the modified file.
#
# Formats (all public):
#   IPS  "PATCH", records (3-byte offset, 2-byte size, data; size 0: a
#        run: 2-byte count, 1 byte), "EOF", optionally a 3-byte length to
#        cut the file to. No checksums. Offsets up to 16 MiB.
#   UPS  "UPS1", sizes as varints, hunks of (skip, bytes XORed with the
#        source, 0), then the CRC32s of source, target and patch.
#   BPS  "BPS1", sizes, metadata, actions (source read, target read,
#        source copy, target copy), then the CRC32s.
use strict;
use warnings;
use Compress::Raw::Zlib ();

sub slurp { my ($f) = @_; open(my $h, '<:raw', $f) or die "can't read $f: $!\n"; local $/; my $d = <$h>; close $h; return defined $d ? $d : ''; }
sub spew  { my ($f, $d) = @_; open(my $h, '>:raw', $f) or die "can't write $f: $!\n"; print $h $d or die "can't write $f: $!\n"; close $h or die "can't write $f: $!\n"; }
sub crc   { return Compress::Raw::Zlib::crc32($_[0]) & 0xffffffff; }
sub hex8  { return sprintf('%08x', $_[0]); }
sub broken { print STDERR "broken patch: $_[0]\n"; exit 3; }

sub fmt_of {
    my ($p) = @_;
    return 'ips' if substr($p, 0, 5) eq 'PATCH';
    return 'ups' if substr($p, 0, 4) eq 'UPS1';
    return 'bps' if substr($p, 0, 4) eq 'BPS1';
    return '';
}

# varints (UPS and BPS share them)
sub vdec {   # vdec(\$data, \$pos)
    my ($d, $pos) = @_;
    my ($v, $shift) = (0, 1);
    while (1) {
        broken('ends in the middle of a number') if $$pos >= length $$d;
        my $x = ord substr($$d, $$pos++, 1);
        $v += ($x & 0x7f) * $shift;
        last if $x & 0x80;
        $shift *= 128;
        $v += $shift;
    }
    return $v;
}
sub venc {
    my ($v) = @_;
    my $out = '';
    while (1) {
        my $x = $v & 0x7f;
        $v = int($v / 128);
        if ($v == 0) { $out .= chr(0x80 | $x); last; }
        $out .= chr($x);
        $v--;
    }
    return $out;
}

# the CRC32 footer of a UPS/BPS patch: (source, target, patch, patch ok)
sub footer {
    my ($p) = @_;
    broken('too short') if length($p) < 16;
    my ($s, $t, $c) = unpack('V3', substr($p, -12));
    return ($s, $t, $c, crc(substr($p, 0, -4)) == $c ? 1 : 0);
}

# ---------------------------------------------------------------- IPS

sub ips_records {   # (records [offset, data or undef, rle count, rle byte], truncate)
    my ($p) = @_;
    my $pos = 5;
    my @r;
    while (1) {
        broken('no EOF marker') if $pos + 3 > length $p;
        my $o = substr($p, $pos, 3);
        last if $o eq 'EOF';
        $pos += 3;
        broken('a record runs past the end') if $pos + 2 > length $p;
        my $off = unpack('N', "\0$o");
        my $n = unpack('n', substr($p, $pos, 2)); $pos += 2;
        if ($n) {
            broken('a record runs past the end') if $pos + $n > length $p;
            push @r, [$off, substr($p, $pos, $n)]; $pos += $n;
        } else {
            broken('a record runs past the end') if $pos + 3 > length $p;
            push @r, [$off, undef, unpack('n', substr($p, $pos, 2)), substr($p, $pos + 2, 1)];
            $pos += 3;
        }
    }
    $pos += 3;
    my $trunc;
    $trunc = unpack('N', "\0" . substr($p, $pos, 3)) if length($p) >= $pos + 3;
    return (\@r, $trunc);
}

sub ips_apply {
    my ($rom, $p) = @_;
    my ($r, $trunc) = ips_records($p);
    for my $x (@$r) {
        my ($off, $data, $cnt, $b) = @$x;
        $data = $b x $cnt unless defined $data;
        $rom .= "\0" x ($off - length $rom) if $off > length $rom;
        substr($rom, $off, length $data) = $data;
    }
    $rom = substr($rom, 0, $trunc) if defined $trunc && $trunc < length $rom;
    return $rom;
}

sub ips_create {
    my ($a, $b) = @_;
    die "IPS can't hold files over 16 MiB: use BPS\n" if length($b) > 0xffffff + 1;
    my $n = length $a < length $b ? length $a : length $b;
    my $x = substr($a, 0, $n) ^ substr($b, 0, $n);
    $x .= "\1" x (length($b) - $n);   # bytes past the original's end always differ
    my @runs;
    while ($x =~ /[^\0]+/g) {
        my ($s, $e) = ($-[0], $+[0]);
        # an unchanged gap shorter than a record's 5 bytes of overhead joins the runs
        if (@runs && $s - $runs[-1][1] <= 5) { $runs[-1][1] = $e } else { push @runs, [$s, $e] }
    }
    my $out = 'PATCH';
    for my $r (@runs) {
        my ($s, $e) = @$r;
        while ($s < $e) {
            # a record can't start at 0x454F46 (it reads as "EOF"): a byte earlier
            my $off = $s == 0x454f46 ? $s - 1 : $s;
            my $len = $e - $off; $len = 0xffff if $len > 0xffff;
            my $data = substr($b, $off, $len);
            if ($len >= 9 && $data =~ /^(.)\1*$/s) {   # one byte repeated: a run record
                $out .= substr(pack('N', $off), 1) . pack('n', 0) . pack('n', $len) . substr($data, 0, 1);
            } else {
                $out .= substr(pack('N', $off), 1) . pack('n', $len) . $data;
            }
            $s = $off + $len;
        }
    }
    $out .= 'EOF';
    $out .= substr(pack('N', length $b), 1) if length($b) < length($a);
    return $out;
}

# ---------------------------------------------------------------- UPS

sub ups_head {
    my ($p) = @_;
    my $pos = 4;
    my $ss = vdec(\$p, \$pos);
    my $ts = vdec(\$p, \$pos);
    return ($ss, $ts, $pos);
}

sub ups_apply {   # (result, reverse)
    my ($rom, $p) = @_;
    my ($ss, $ts, $pos) = ups_head($p);
    my ($sc, $tc, undef, $ok) = footer($p);
    broken("the patch's own checksum is wrong") unless $ok;
    my $c = crc($rom);
    my $rev = 0;
    if (length($rom) == $ss && $c == $sc) { }
    elsif (length($rom) == $ts && $c == $tc) { $rev = 1; ($ss, $ts) = ($ts, $ss); ($sc, $tc) = ($tc, $sc); }
    else { mismatch($ss, $sc, $rom); }
    my $out = $rom;
    $out .= "\0" x ($ts - length $out) if $ts > length $out;
    my $end = length($p) - 12;
    my $o = 0;
    while ($pos < $end) {
        $o += vdec(\$p, \$pos);
        my $z = index($p, "\0", $pos);
        broken('a hunk runs past the end') if $z < 0 || $z >= $end;
        my $len = $z - $pos;
        if ($len) {
            $out .= "\0" x ($o + $len - length $out) if $o + $len > length $out;
            substr($out, $o, $len) = substr($out, $o, $len) ^ substr($p, $pos, $len);
        }
        $o += $len + 1;
        $pos = $z + 1;
    }
    $out = substr($out, 0, $ts);
    check_result($out, $tc);
    return ($out, $rev);
}

sub ups_create {
    my ($a, $b) = @_;
    my $n = length $a > length $b ? length $a : length $b;
    my $pa = $a . ("\0" x ($n - length $a));
    my $pb = $b . ("\0" x ($n - length $b));
    my $x = $pa ^ $pb;
    my $out = 'UPS1' . venc(length $a) . venc(length $b);
    my $o = 0;
    while ($x =~ /[^\0]+/g) {
        my ($s, $e) = ($-[0], $+[0]);
        next if $s < $o;   # (the 0 ending a hunk stands for one unchanged byte)
        $out .= venc($s - $o) . substr($x, $s, $e - $s) . "\0";
        $o = $e + 1;
    }
    $out .= pack('VV', crc($a), crc($b));
    $out .= pack('V', crc($out));
    return $out;
}

# ---------------------------------------------------------------- BPS

sub bps_head {
    my ($p) = @_;
    my $pos = 4;
    my $ss = vdec(\$p, \$pos);
    my $ts = vdec(\$p, \$pos);
    my $ms = vdec(\$p, \$pos);
    broken('the metadata runs past the end') if $pos + $ms > length($p) - 12;
    my $meta = substr($p, $pos, $ms);
    return ($ss, $ts, $meta, $pos + $ms);
}

sub bps_apply {
    my ($rom, $p) = @_;
    my ($ss, $ts, undef, $pos) = bps_head($p);
    my ($sc, $tc, undef, $ok) = footer($p);
    broken("the patch's own checksum is wrong") unless $ok;
    mismatch($ss, $sc, $rom) unless length($rom) == $ss && crc($rom) == $sc;
    my $out = '';
    my ($srel, $trel) = (0, 0);
    my $end = length($p) - 12;
    while ($pos < $end) {
        my $d = vdec(\$p, \$pos);
        my $cmd = $d & 3;
        my $len = int($d / 4) + 1;
        if ($cmd == 0) {        # source read
            broken('reads past the source') if length($out) + $len > length $rom;
            $out .= substr($rom, length $out, $len);
        } elsif ($cmd == 1) {   # target read
            broken('reads past the patch') if $pos + $len > $end;
            $out .= substr($p, $pos, $len); $pos += $len;
        } else {
            my $v = vdec(\$p, \$pos);
            my $delta = ($v & 1 ? -1 : 1) * int($v / 2);
            if ($cmd == 2) {    # source copy
                $srel += $delta;
                broken('copies from outside the source') if $srel < 0 || $srel + $len > length $rom;
                $out .= substr($rom, $srel, $len); $srel += $len;
            } else {            # target copy: may overlap what it writes
                $trel += $delta;
                broken('copies from outside the target') if $trel < 0 || $trel >= length $out;
                while ($len > 0) {
                    my $chunk = length($out) - $trel; $chunk = $len if $chunk > $len;
                    $out .= substr($out, $trel, $chunk);
                    $trel += $chunk; $len -= $chunk;
                }
            }
        }
        broken('writes past the target') if length($out) > $ts;
    }
    broken('the result is shorter than the target') if length($out) != $ts;
    check_result($out, $tc);
    return $out;
}

# a linear BPS: unchanged stretches are read from the source, the rest
# comes from the patch (as Floating IPS's --bps-linear)
sub bps_create {
    my ($a, $b) = @_;
    my $n = length $a < length $b ? length $a : length $b;
    my $x = substr($a, 0, $n) ^ substr($b, 0, $n);
    my $out = 'BPS1' . venc(length $a) . venc(length $b) . venc(0);
    my $o = 0;
    my $tread = sub { my ($e) = @_; return if $e <= $o; $out .= venc(($e - $o - 1) * 4 + 1) . substr($b, $o, $e - $o); $o = $e; };
    # stretches of 4+ unchanged bytes are worth a source read
    while ($x =~ /\0{4,}/g) {
        my ($s, $e) = ($-[0], $+[0]);
        $tread->($s);
        $out .= venc(($e - $s - 1) * 4);
        $o = $e;
    }
    $tread->(length $b);
    $out .= pack('VV', crc($a), crc($b));
    $out .= pack('V', crc($out));
    return $out;
}

# ---------------------------------------------------------------- checks

sub mismatch {
    my ($ss, $sc, $rom) = @_;
    printf STDERR "not the ROM this patch is for: it wants %d bytes, CRC32 %s; this is %d bytes, CRC32 %s\n",
        $ss, hex8($sc), length $rom, hex8(crc($rom));
    exit 2;
}
sub check_result {
    my ($out, $tc) = @_;
    return if crc($out) == $tc;
    printf STDERR "the patched ROM isn't the one the patch promises (CRC32 %s, wanted %s)\n", hex8(crc($out)), hex8($tc);
    exit 3;
}

# ---------------------------------------------------------------- main

my $cmd = shift @ARGV // '';
if ($cmd eq 'info') {
    my $p = slurp($ARGV[0] // die "usage: patch.pl info <patch>\n");
    my $f = fmt_of($p) or do { print STDERR "not an IPS, UPS or BPS patch\n"; exit 3 };
    print "FORMAT=$f\n";
    if ($f eq 'ips') {
        my ($r, $t) = ips_records($p);
        my $max = 0;
        for (@$r) { my $e = $_->[0] + (defined $_->[1] ? length $_->[1] : $_->[2]); $max = $e if $e > $max; }
        print 'RECORDS=', scalar(@$r), "\nMAX_END=$max\n";
        print "TRUNCATE=$t\n" if defined $t;
    } else {
        my ($ss, $ts, $meta);
        if ($f eq 'ups') { ($ss, $ts) = ups_head($p) } else { ($ss, $ts, $meta) = bps_head($p) }
        my ($sc, $tc, undef, $ok) = footer($p);
        printf "SOURCE_SIZE=%d\nSOURCE_CRC=%s\nTARGET_SIZE=%d\nTARGET_CRC=%s\nPATCH_OK=%d\n", $ss, hex8($sc), $ts, hex8($tc), $ok;
        if (defined $meta && length $meta) { $meta =~ s/[\r\n]+/ /g; $meta =~ s/[^\x20-\x7e]//g; print "METADATA=$meta\n"; }
    }
} elsif ($cmd eq 'apply') {
    @ARGV == 3 or die "usage: patch.pl apply <rom> <patch> <out>\n";
    my ($rom, $p) = (slurp($ARGV[0]), slurp($ARGV[1]));
    my $f = fmt_of($p) or do { print STDERR "not an IPS, UPS or BPS patch\n"; exit 3 };
    my ($out, $rev) = ('', 0);
    if ($f eq 'ips') { $out = ips_apply($rom, $p) }
    elsif ($f eq 'ups') { ($out, $rev) = ups_apply($rom, $p) }
    else { $out = bps_apply($rom, $p) }
    spew($ARGV[2], $out);
    print "APPLIED $f", ($rev ? ' reverse' : ''), "\n";
} elsif ($cmd eq 'create') {
    @ARGV == 3 or die "usage: patch.pl create <original> <modified> <out.ips|.ups|.bps>\n";
    my ($a, $b) = (slurp($ARGV[0]), slurp($ARGV[1]));
    my $p;
    if ($ARGV[2] =~ /\.ips$/i) { $p = ips_create($a, $b) }
    elsif ($ARGV[2] =~ /\.ups$/i) { $p = ups_create($a, $b) }
    elsif ($ARGV[2] =~ /\.bps$/i) { $p = bps_create($a, $b) }
    else { die "the patch's name says its format: .ips, .ups or .bps\n" }
    spew($ARGV[2], $p);
} else {
    die "usage: patch.pl info <patch> | apply <rom> <patch> <out> | create <original> <modified> <out.ips|.ups|.bps>\n";
}
