#!/usr/bin/perl
# Use a held directory in the verified guest mount. All I/O below is relative
# to that directory so a path replacement cannot redirect an active workload.
use strict;
use warnings;
use Fcntl qw(:DEFAULT :flock);
use Errno qw(EWOULDBLOCK ENOSPC);
use IO::Handle;
use Cwd qw(getcwd);

sub write_file {
    my ($name, $bytes) = @_;
    sysopen(my $out, $name, O_CREAT | O_EXCL | O_WRONLY, 0600) or die "Create: $!";
    print $out $bytes or die "Write: $!";
    $out->flush && $out->sync && close($out) or die "Flush or close: $!";
}
sub verify_file {
    my ($name, $bytes) = @_;
    sysopen(my $in, $name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or die "Read: $!";
    my $got;
    -f $in && read($in, $got, length($bytes)+1) == length($bytes)
        && $got eq $bytes && close($in) or die "Content mismatch";
}
sub check_lock {
    write_file("lock", "test");
    sysopen(my $held, "lock", O_RDWR | O_NOFOLLOW) or die "Lock file: $!";
    flock($held, LOCK_EX | LOCK_NB) or die "Lock: $!";
    my $pid = fork();
    defined $pid or die "Fork: $!";
    if (!$pid) {
        close($held) or die "Close inherited lock: $!";
        sysopen(my $other, "lock", O_RDWR | O_NOFOLLOW) or die "Reopen: $!";
        !flock($other, LOCK_EX | LOCK_NB) && $! == EWOULDBLOCK or die "Lock conflict missing";
        exit 0;
    }
    waitpid($pid, 0) == $pid && $? == 0 or die "Lock check failed";
    close($held) && unlink("lock") or die "Lock cleanup: $!";
}
sub writer {
    my ($id) = @_;
    my $seed = 71 + $id;
    for my $iteration (1..16) {
        $seed = (1664525 * $seed + 1013904223) % 4294967296;
        my $size = (1, 511, 4096, 8193, 65537)[$seed % 5];
        my $bytes = chr(($seed >> 8) & 255) x $size;
        write_file("new-$id", $bytes);
        rename("new-$id", "document-$id") or die "Replace: $!";
        verify_file("document-$id", $bytes);
    }
}
sub exercise {
    check_lock();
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
    $ok or die "Concurrent writes failed";
    print "Lock exclusion and 64 synchronized replacements passed\n";
}
sub fill {
    sysopen(my $out, "fill", O_CREAT | O_EXCL | O_WRONLY, 0600) or die "Fill: $!";
    my $written = 0;
    for (1..1100) {
        my $n = syswrite($out, "x" x 65536);
        if (!defined $n) {
            $! == ENOSPC && $written >= 48*1024*1024 or die "Unexpected space failure: $!";
            close($out) && unlink("fill") or die "Free space: $!";
            write_file("recovered", "space restored");
            verify_file("recovered", "space restored");
            print "Space exhaustion and subsequent save passed\n";
            return;
        }
        $n > 0 or die "Short fill";
        $written += $n;
    }
    die "Exceeded test disk capacity";
}
sub approved {
    my ($format) = @_;
    open(my $check, "-|", "/Library/PrivilegedHelperTools/app.porpoise.lab.drives/drive-service",
         "check", $format) or die "Cannot query service";
    my $name = <$check>;
    close($check) && defined($name) && $name =~ /\Adisk[0-9]+s1\n\z/ or die "No live mount approval";
    return $name;
}
sub guest {
    $< >= 501 && $< == $> && @ARGV == 1 && $ARGV[0] =~ /\A(?:ntfs|ext4)\z/
        && qx(/usr/sbin/sysctl -n hw.model) =~ /^VirtualMac/ or die "Guest only";
    my $format = $ARGV[0];
    my $root = $format eq "ntfs" ? "/Volumes/PorpoiseWindows" : "/Volumes/PorpoiseExt";
    my $device = approved($format);
    chdir($root) && getcwd() eq $root && approved($format) eq $device or die "Changed mount";
    verify_file("Foundation document.bin", "Porpoise synthetic payload\n");
    mkdir("Workload", 0700) && chdir("Workload") && getcwd() eq "$root/Workload" or die "Workload directory";
    exercise();
    approved($format) eq $device or die "Lost approval";
    fill();
    verify_file("../Foundation document.bin", "Porpoise synthetic payload\n");
    approved($format) eq $device or die "Lost approval";
}
guest() unless caller;
1;
