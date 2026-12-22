#!/usr/bin/perl
# Run only from the verified guest image harness. Each writer repeatedly
# reuses its own temporary name, as a document editor might.
use strict;
use warnings;
use Cwd qw(getcwd);
use Fcntl qw(:DEFAULT);
use Errno qw(ENOSPC ENOENT);

@ARGV == 1 && $ARGV[0] =~ /\A(?:save|verify|fill)\z/ or die "Invalid workload\n";
$< != 0 && $< == $> && getcwd() =~ m{\A/private/tmp/porpoise-(?:ext4|extbridge|volisle)-[A-Za-z0-9]{8}/Fixture/replacements\z}
    && qx(/usr/sbin/sysctl -n hw.model) =~ /^VirtualMac/ or die "Guest only\n";

sub absent {
    my ($path) = @_;
    !lstat($path) && $! == ENOENT or die "Cannot confirm removal of $path\n";
}
absent("full") if $ARGV[0] eq "verify";

if ($ARGV[0] eq "fill") {
    my $written = 0;
    sysopen(my $file, "full", O_CREAT | O_EXCL | O_WRONLY, 0600) or die "create: $!";
    my $chunk = "x" x 65536;
    for (1..1100) {
        my $n = syswrite($file, $chunk);
        if (!defined $n) {
            my $error = 0 + $!;
            close $file or die "write errno $error, close: $!";
            $error == ENOSPC or die "write $_ returned errno $error instead of ENOSPC\n";
            $written >= 48*1024*1024 or die "Premature space exhaustion\n";
            exit 0;
        }
        $written += $n;
        $n > 0 or die "Zero-length write\n";
    }
    die "Exceeded bounded fixture capacity\n";
}

sub writer {
    my ($id) = @_;
    srand(217 + $id);
    my $name = "writer-$id";
    my $tmp = "pending-$id";
    for my $step (1..12) {
        my $size = (1, 511, 4096, 8193, 65537)[int rand(5)];
        my $bytes = pack("C*", map { int rand(256) } 1..$size);
        my $label = "$name step $step";
        if ($ARGV[0] eq "save") {
            sysopen(my $file, $tmp, O_WRONLY | O_CREAT | O_EXCL, 0600) or die "$label create: $!";
            print $file $bytes or die "$label write: $!";
            close $file or die "$label close: $!";
            rename($tmp, $name) or die "$label rename: $!";
        } elsif ($step != 12) { next; }
        sysopen(my $in, $name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or die "$label read: $!";
        my $got;
        -f $in && read($in, $got, $size+1) == $size && $got eq $bytes or die "$label mismatch\n";
        absent($tmp);
    }
}

my @children;
for my $id (1..4) {
    my $pid = fork();
    defined $pid or last;
    if (!$pid) { writer($id); exit 0; }
    push @children, $pid;
}
my $ok = @children == 4;
for my $pid (@children) {
    $ok = 0 unless waitpid($pid, 0) == $pid && $? == 0;
}
exit($ok ? 0 : 1);
