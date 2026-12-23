#!/usr/bin/perl
# Inspect only the detached partition of the pinned 64 MiB seed. The seed's
# journal inode maps to these three extents (debugfs -R 'stat <8>').
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use Fcntl qw(O_RDONLY O_NOFOLLOW O_NONBLOCK);
@ARGV == 0 || (@ARGV == 1 && $ARGV[0] =~ /\A(?:committed|interrupted)\z/) or die "Invalid mode\n";

sub partition {
    my ($path) = @_;
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or die "Missing fixture\n";
    my @s = stat($fh);
    -f $fh && $s[3] == 1 && $s[4] == $< && $s[7] == 67108864 or die "Unexpected fixture\n";
    read($fh, my $data, 67108865) == 67108864 or die "Short fixture\n";
    return $data;
}

sub journal {
    my ($data) = @_;
    return substr($data, 8*4096, 10*4096) . substr($data, 19*4096, 15*4096)
        . substr($data, 1058*4096, 999*4096);
}

my $after = partition("after.ext4");
my $log = journal($after);
my ($magic, $type, $block, $length, $sequence, $start) = unpack("NNx4NNx4NN", $log);
$magic == 0xc03b3998 && $type == 4 && $block == 4096 && $length == 1024
    or die "Unexpected journal superblock\n";
# These two pinned fixtures use a one-block root and a single file extent.
# Verify the recovered directory on disk even if the mounted view looked right.
if (@ARGV) {
    my $name = $ARGV[0] eq "committed" ? "committed" : "previous";
    my $sb = substr($after, 1024, 1024);
    unpack("v", substr($sb, 56)) == 0xef53 && unpack("v", substr($sb, 58)) == 1
        && !(unpack("V", substr($sb, 96)) & 4) && $start == 0
        or die "Recovery still pending or unclean filesystem\n";
    for my $item ([2, 3, 4096], [12, 2057, 25]) {
        my ($ino, $block, $bytes) = @$item;
        my $inode = substr($after, 34*4096 + ($ino-1)*256, 256);
        unpack("V", substr($inode, 4)) == $bytes && unpack("V", substr($inode, 108)) == 0
            && substr($inode, 40, 4) eq pack("vv", 0xf30a, 1)
            && unpack("v", substr($inode, 46)) == 0
            && substr($inode, 52, 12) eq pack("VvvV", 0, 1, 0, $block)
            or die "Unexpected inode layout\n";
    }
    my $root = substr($after, 3*4096, 4096);
    my $found = 0;
    for (my $i = 0; $i < 4096;) {
        my ($ino, $len, $n, $kind) = unpack("VvCC", substr($root, $i, 8));
        $len && $len >= 8 + $n && $len % 4 == 0 && $i + $len <= 4096 or die "Invalid directory\n";
        my $entry = substr($root, $i+8, $n);
        if ($ino && ($ino == 12 || $entry eq "committed" || $entry eq "previous")) {
            $entry eq $name && $ino == 12 && $kind == 1 or die "Unexpected recovery result\n";
            ++$found;
        }
        $i += $len;
    }
    $found == 1 && substr($after, 2057*4096, 25) eq "porpoise journal fixture\n" or die "Missing payload\n";
    exit 0;
}

my $seed = partition("before.ext4");
sha256_hex($seed) eq "ef96dd97f9e4e2a241c5c2875d7836b0c27937fd9cf3186777c375032c4d0add"
    or die "Unexpected seed\n";
my $original = journal($seed);
my (%desc, %commit);
for my $i (1..1023) {
    my $header = substr($log, $i * 4096, 12);
    next if $header eq substr($original, $i * 4096, 12);
    my ($id, $kind, $seq) = unpack("NNN", $header);
    next unless $id == 0xc03b3998;
    $desc{$seq} = $i if $kind == 1;
    $commit{$seq} = $i if $kind == 2;
}
# A header pair is a diagnostic only. It cannot certify replay or durability.
my @pairs = grep { exists $commit{$_} && $desc{$_} < $commit{$_} } keys %desc;
printf "Partition changed=%d journal changed=%d sequence=%u start=%u descriptor/commit pairs=%d\n",
    $seed ne $after ? 1 : 0, $log ne $original ? 1 : 0, $sequence, $start, scalar @pairs;
exit 4 unless $seed ne $after && @pairs && $sequence > 1 && $start == 0;
